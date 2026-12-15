import Domain
import Foundation
@testable import FeatureImport
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    @Test("Скрытие посторонней категории не позволяет отменить изменённый холд")
    func replanAfterCancelledHoldEdit() async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn, bankID: "test.bank", maskedNumber: "1234")
        try await accounts.save(card)
        var hold = FinanceTransaction(
            accountID: card.id, bookedAt: Self.day, amount: Money(minorUnits: -300, currency: .byn),
            merchantRaw: "SHOP", source: .imported, isPending: true
        )
        try await transactions.save([hold])
        let period = DateInterval(start: Self.day, duration: 40 * 86_400)
        let model = makeModel(FakeParser(rows: [Self.rows[0]], period: period))
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { model.accounts.count == 1 }
        await model.open(try file())
        try #require(model.plan?.cancelledHolds.map(\.id) == [hold.id])
        hold.amount = Money(minorUnits: -3000, currency: .byn)
        try await transactions.save([hold])
        let observer = Task { await model.observePreviewCategories() }
        defer { observer.cancel() }
        var other = try #require(model.categories.all.first { $0.systemKey == "taxi" })
        other.isHidden = true
        try await GRDBCategoryRepository(database: database).save(other)
        try await waitUntil {
            model.phase != .preview || model.categories.all.contains { $0.id == other.id && $0.isHidden }
        }
        await model.confirm()
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(model.plan == nil && !model.isPlanning)
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.map(\.id) == [hold.id])
        #expect(saved.first?.amount.minorUnits == -3000 && saved.first?.isPending == true)
    }

    @Test("Пересчёт категорий сохраняет ручную правку только для неизменённого холда", arguments: [true, false])
    func replanAfterHoldCategoryEdit(holdChanged: Bool) async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn, bankID: "test.bank", maskedNumber: "1234")
        try await accounts.save(card)
        let purchase = Self.rows[0]
        var hold = FinanceTransaction(
            accountID: card.id, bookedAt: purchase.bookedAt, amount: purchase.amount,
            merchantRaw: purchase.description, source: .imported, isPending: true
        )
        try await transactions.save([hold])
        let model = makeModel(FakeParser(rows: [purchase]))
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { model.accounts.count == 1 }
        let url = try file()
        await model.open(url)
        #expect(model.plan?.supersededHolds == [hold.id])
        let row = try #require(model.plan?.newTransactions.first)
        let cafes = FinanceCategory.systemID(for: "cafes")
        model.setCategory(cafes, for: row.id)
        #expect(model.plan?.newTransactions.first?.categoryID == cafes)

        if holdChanged {
            hold.categoryID = FinanceCategory.systemID(for: "travel")
            hold.categoryLocked = true
            try await transactions.save([hold])
        }
        // Скрытие посторонней категории запускает автоматический пересчёт превью.
        let observer = Task { await model.observePreviewCategories() }
        defer { observer.cancel() }
        var other = try #require(model.categories.all.first { $0.systemKey == "taxi" })
        other.isHidden = true
        try await GRDBCategoryRepository(database: database).save(other)
        try await waitUntil {
            model.phase != .preview || model.categories.all.contains { $0.id == other.id && $0.isHidden }
        }
        await model.confirm()

        if holdChanged {
            try #require(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
            #expect(model.plan == nil && !model.isPlanning)
            let saved = try await transactions.transactions(TransactionQuery())
            #expect(saved.map(\.id) == [hold.id])
            #expect(saved.first?.categoryID == hold.categoryID)

            // Повторный выбор того же файла начинает превью с актуальной категорией холда.
            await model.open(url)
            #expect(model.plan?.newTransactions.first?.categoryID == hold.categoryID)
            await model.confirm()
        }
        #expect(model.phase == .done(imported: 1))
        let posted = try await transactions.transactions(TransactionQuery())
        #expect(posted.map(\.id) == [row.id])
        #expect(posted.first?.categoryID == (holdChanged ? hold.categoryID : cafes))
        #expect(posted.first?.categoryLocked == true)
    }

    @Test("Возврат с MCC 5411 можно перенести в другую расходную категорию, сохранив положительную сумму")
    func editRefundCategory() async throws {
        let refund = ParsedRow(
            bookedAt: Self.day, amount: Money(minorUnits: 1_000, currency: .byn), description: "Возврат", mcc: 5411
        )
        let model = makeModel(FakeParser(rows: [refund]))
        await model.open(try file())
        let row = try #require(model.plan?.newTransactions.first)
        #expect(row.kind == .income && !row.categoryLocked)
        #expect(row.categoryID == FinanceCategory.systemID(for: "groceries"))
        let cafes = FinanceCategory.systemID(for: "cafes")
        let options = model.categories.options(for: row.kind).map(\.category.id)
        #expect(options.contains(cafes))
        #expect(options.contains(FinanceCategory.systemID(for: "salary")))

        model.setCategory(cafes, for: row.id)
        await model.confirm()
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.amount == refund.amount && saved.kind == .income)
        #expect(saved.categoryID == cafes && saved.categoryLocked)
    }

    enum CategoryRecovery: CaseIterable { case direct, restartObservation, leaveAndReturn }

    @Test("Удаление категории до обновления превью отменяет всю запись и позволяет повторить импорт",
          arguments: CategoryRecovery.allCases)
    func deletedCategoryBeforeConfirm(_ recovery: CategoryRecovery) async throws {
        let repository = GRDBCategoryRepository(database: database)
        let custom = FinanceCategory(name: "Быт", systemImage: "house", colorHex: "#003344", kind: .expense)
        try await repository.save(custom)
        let gate = PausedCategorizer()
        let model = makeModel(categorizer: recovery == .direct ? nil : gate)
        await model.open(try file())
        let plan = try #require(model.plan)
        try #require(plan.newTransactions.count == 2)
        let first = plan.newTransactions[0]
        let second = plan.newTransactions[1]
        let travel = FinanceCategory.systemID(for: "travel")
        model.setCategory(custom.id, for: first.id)
        model.setCategory(travel, for: second.id)

        // Наблюдатель ещё не доставил изменение, подтверждаем старый план.
        try await repository.delete(custom.id)
        #expect(model.plan?.newTransactions.first?.categoryID == custom.id)
        if recovery == .direct {
            await model.confirm()
        } else {
            gate.pause = true
            let confirming = Task { await model.confirm() }
            try await waitUntil { gate.waiting.count == 1 }
            // Возврат в превью после отката запускает наблюдателя до окончания пересчёта.
            let observing = Task { await model.observePreviewCategories() }
            defer { observing.cancel() }
            try await waitUntil { gate.waiting.count == 2 }
            gate.pause = false
            gate.resume()
            await confirming.value
            #expect(model.isPlanning && model.errorMessage == nil)
            if recovery == .leaveAndReturn {
                // Уходим с вкладки, пока наблюдатель ещё пересчитывает отклонённый план.
                observing.cancel()
                gate.resume()
                await observing.value
                #expect(gate.cancellations == [true, true])
                try #require(model.phase == .preview && model.plan?.batchID == plan.batchID)
                #expect(!model.isPlanning && !model.canConfirm && model.errorMessage == nil)
                #expect(model.plan?.newTransactions.last?.categoryID == travel)

                // До первого обновления после возврата нельзя повторять отклонённую запись.
                await model.confirm()
                #expect(model.errorMessage == nil)
                let returned = Task { await model.observePreviewCategories() }
                defer { returned.cancel() }
                try await waitUntil { model.errorMessage != nil }
            } else {
                gate.resume()
                try await waitUntil { !model.isPlanning }
                #expect(gate.cancellations == [true, false])
            }
        }

        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
        for try await list in accounts.observeAccounts() {
            #expect(list.isEmpty)
            break
        }
        for try await batches in GRDBImportRepository(database: database).observeBatches() {
            #expect(batches.isEmpty)
            break
        }
        try #require(model.phase == .preview && model.plan?.batchID == plan.batchID)
        #expect(model.canConfirm)
        #expect(model.errorMessage == String(localized: "Одну из категорий удалили. Проверьте операции и повторите импорт."))
        #expect(!model.categories.all.contains { $0.id == custom.id })
        let refreshed = try #require(model.plan?.newTransactions)
        #expect(refreshed.map(\.categoryID) == [first.categoryID, travel])
        #expect(refreshed.map(\.categoryLocked) == [false, true])

        model.errorMessage = nil
        model.setCategory(travel, for: first.id)
        await model.confirm()
        #expect(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 2)
        #expect(saved.allSatisfy { $0.categoryID == travel && $0.categoryLocked })
    }

    @Test("Смена файла во время пересчёта после отката не переносит предупреждение на новую партию")
    func replaceFileAfterCategoryDeletion() async throws {
        let repository = GRDBCategoryRepository(database: database)
        let custom = FinanceCategory(name: "Быт", systemImage: "house", colorHex: "#003344", kind: .expense)
        try await repository.save(custom)
        let gate = PausedCategorizer()
        let model = makeModel(categorizer: gate)
        await model.open(try file())
        let plan = try #require(model.plan)
        let first = try #require(plan.newTransactions.first)
        model.setCategory(custom.id, for: first.id)
        try await repository.delete(custom.id)

        gate.pause = true
        let confirming = Task { await model.confirm() }
        try await waitUntil { gate.waiting.count == 1 }
        gate.pause = false
        await model.open(try file("Другая.csv", "Другая выписка"))
        gate.resume()
        await confirming.value

        #expect(gate.cancellations == [true])
        #expect(model.phase == .preview && model.plan?.batchID != plan.batchID)
        #expect(model.errorMessage == nil && !model.isPlanning)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }

    @Test("Правка и снятие категории у одинаковых строк сохраняются только после подтверждения")
    func editPreviewCategories() async throws {
        let purchase = Self.rows[0]
        let cash = ParsedRow(bookedAt: Self.day, amount: purchase.amount, description: "ATM BLR")
        let model = makeModel(FakeParser(rows: [purchase, purchase, cash]))
        await model.open(try file())
        let plan = try #require(model.plan)
        let link = try #require(plan.links.first)
        let purchases = plan.newTransactions.filter { $0.kind == .expense }
        try #require(purchases.count == 2)
        #expect(purchases.allSatisfy { $0.categoryID == FinanceCategory.systemID(for: "groceries") && !$0.categoryLocked })
        let cafes = FinanceCategory.systemID(for: "cafes")
        model.setCategory(cafes, for: purchases[0].id)
        model.setCategory(nil, for: purchases[1].id)
        #expect(model.plan?.newTransactions.map(\.categoryID) == [cafes, nil, nil])
        #expect(model.plan?.newTransactions.map(\.categoryLocked) == [true, true, false])

        await model.setIncluded(false, link: link)
        model.setCategory(cafes, for: link.outgoing.id)
        #expect(model.plan?.newTransactions.last?.categoryID == cafes)
        await model.setIncluded(true, link: link)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)

        await model.confirm()
        #expect(model.phase == .done(imported: 3))
        let saved = try await transactions.transactions(TransactionQuery())
        let first = try #require(saved.first { $0.id == purchases[0].id })
        let second = try #require(saved.first { $0.id == purchases[1].id })
        #expect(first.categoryID == cafes && first.categoryLocked)
        #expect(second.categoryID == nil && second.categoryLocked)
        let transfers = saved.filter { $0.kind == .transfer }
        #expect(transfers.count == 2)
        #expect(transfers.allSatisfy { $0.categoryID == nil && !$0.categoryLocked })
    }

    @Test("Правки обеих сторон возвращаются при снятии связи, но не попадают в перевод")
    func togglePreviewTransfer() async throws {
        let rows = [-500, 500].map {
            ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: Int64($0), currency: .byn), description: "Перевод 123456")
        }
        let model = makeModel(FakeParser(rows: rows))
        await model.open(try file())
        let link = try #require(model.plan?.links.first)
        let expense = FinanceCategory.systemID(for: "taxi")
        let income = FinanceCategory.systemID(for: "salary")

        await model.setIncluded(false, link: link)
        model.setCategory(expense, for: link.outgoing.id)
        model.setCategory(income, for: link.incoming.id)
        await model.setIncluded(true, link: link)
        model.setCategory(nil, for: link.outgoing.id)
        model.setCategory(income, for: link.incoming.id)
        model.setCategory(expense, for: link.incoming.id)
        let transfers = try #require(model.plan?.transactionsToSave)
        #expect(transfers.count == 2)
        #expect(transfers.allSatisfy { $0.kind == .transfer && $0.categoryID == nil && !$0.categoryLocked })

        await model.setIncluded(false, link: link)
        let unlinked = try #require(model.plan?.newTransactions)
        #expect(unlinked.map(\.categoryID) == [expense, income])
        #expect(unlinked.allSatisfy { $0.categoryLocked })
    }

    @Test("Снятие связи позволяет изменить только новую сторону перевода")
    func savedTransferSideIsNotEditable() async throws {
        let card = Account(name: "Другая карта", kind: .card, currency: .byn)
        try await accounts.save(card)
        let saved = FinanceTransaction(
            accountID: card.id, bookedAt: Self.day, amount: Money(minorUnits: 500, currency: .byn),
            merchantRaw: "Перевод", categoryID: FinanceCategory.systemID(for: "other_income"), source: .imported
        )
        try await transactions.save([saved])
        let row = ParsedRow(bookedAt: Self.day, amount: saved.amount.negated, description: "Перевод")
        let model = makeModel(FakeParser(rows: [row]))
        await model.open(try file())
        let link = try #require(model.plan?.links.first)
        #expect(link.incoming.id == saved.id)
        await model.setIncluded(false, link: link)
        let category = FinanceCategory.systemID(for: "gifts")
        model.setCategory(category, for: link.outgoing.id)
        model.setCategory(FinanceCategory.systemID(for: "salary"), for: saved.id)
        await model.confirm()

        let result = try await transactions.transactions(TransactionQuery())
        let old = try #require(result.first { $0.id == saved.id })
        let new = try #require(result.first { $0.id == link.outgoing.id })
        #expect(old.categoryID == saved.categoryID && !old.categoryLocked)
        #expect(new.categoryID == category && new.categoryLocked)
    }

    @Test("Для расхода доступны только видимые расходы из репозитория, включая подкатегории")
    func previewCategoryOptions() async throws {
        let repository = GRDBCategoryRepository(database: database)
        let parent = FinanceCategory(name: "Быт", systemImage: "house", colorHex: "#003344", kind: .expense)
        let child = FinanceCategory(
            name: "Ремонт", systemImage: "hammer", colorHex: "#003344", parentID: parent.id, kind: .expense
        )
        try await repository.save(parent)
        try await repository.save(child)
        let model = makeModel()
        let url = try file()
        await model.open(url)
        let purchase = try #require(model.plan?.newTransactions.first)
        let options = model.categories.options(for: .expense)
        #expect(options.allSatisfy { $0.category.kind == .expense })
        #expect(options.first { $0.category.id == child.id }?.depth == 1)
        #expect(model.categories.options(for: .transfer).isEmpty)
        model.setCategory(child.id, for: purchase.id)
        let edited = try #require(model.plan?.newTransactions.first)
        #expect(model.categories.category(for: edited)?.name == child.name)
        #expect(edited.categoryLocked)

        let observing = Task { await model.observePreviewCategories() }
        defer { observing.cancel() }
        var hidden = parent
        hidden.isHidden = true
        try await repository.save(hidden)
        try await waitUntil { model.categories.all.contains { $0.id == parent.id && $0.isHidden } }
        let row = try #require(model.plan?.newTransactions.first)
        #expect(row.categoryID == purchase.categoryID && !row.categoryLocked)
        let ids = model.categories.options(for: .expense).map(\.category.id)
        #expect(!ids.contains(parent.id) && !ids.contains(child.id))
        for invalid in [child.id, FinanceCategory.systemID(for: "salary"), FinanceCategory.ID()] {
            model.setCategory(invalid, for: row.id)
            #expect(model.plan?.newTransactions.first == row)
        }
    }

    @Test("Смена счёта не переносит правку на другую операцию, новый импорт сбрасывает правки")
    func previewEditScope() async throws {
        let account = Account(name: "Карта", kind: .card, currency: .byn, bankID: "test.bank", maskedNumber: "1234")
        try await accounts.save(account)
        let model = makeModel()
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { model.accounts.count == 1 }

        let url = try file()
        await model.open(url)
        let row = try #require(model.plan?.newTransactions.first)
        let category = FinanceCategory.systemID(for: "travel")
        model.setCategory(category, for: row.id)
        await model.setTarget(.new)
        #expect(model.plan?.newTransactions.first?.categoryLocked == false)
        await model.setTarget(.existing(account.id))
        #expect(model.plan?.newTransactions.first?.categoryID == category)
        await model.open(url)
        #expect(model.plan?.newTransactions.first?.id == row.id)
        #expect(model.plan?.newTransactions.first?.categoryID == row.categoryID)
        #expect(model.plan?.newTransactions.first?.categoryLocked == false)
    }
}
