import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    /// Запускаем настоящий пересчёт справочника и ждём публикации нового плана.
    func hideTransferCategory(_ key: String, in model: ImportModel) async throws {
        var category = try #require(model.categories.all.first { $0.systemKey == key && !$0.isHidden })
        category.isHidden = true
        try await GRDBCategoryRepository(database: database).save(category)
        let observer = Task { await model.observePreviewCategories() }
        defer { observer.cancel() }
        try await waitUntil {
            model.phase != .preview || model.categories.all.contains { $0.id == category.id && $0.isHidden }
        }
        try #require(model.phase == .preview && model.canConfirm)
    }

    /// Проверяем итог аналитики за все дни, включая операции на соседних счетах.
    func checkTransferTotals(_ minorUnits: Int64) async throws {
        let period = DateInterval(start: Self.day, duration: 6 * 86_400)
        let analytics = GRDBAnalyticsRepository(database: database)
        var summaries = analytics.observeSummaries([period], convertingTo: nil).makeAsyncIterator()
        let summary = try #require(try await summaries.next()?.first)
        let totals = try #require(summary.incomeExpense(in: .byn))
        #expect(totals.expense.minorUnits == minorUnits)
        #expect(totals.income.minorUnits == minorUnits)
    }

    @Test("Скрытие первой категории не отдаёт другой паре ни одну сторону снятой связи",
          arguments: [false, true], [2, 3])
    func transferExclusionHiddenCategory(incoming: Bool, count: Int) async throws {
        let amount = Money(minorUnits: incoming ? 10_000 : -10_000, currency: .byn)
        let rows = (0..<count).map {
            ParsedRow(bookedAt: Self.day.addingTimeInterval(TimeInterval($0 * 900)),
                      amount: amount, description: "Перевод P2P")
        }
        let model = makeModel(FakeParser(rows: rows))
        await model.open(try file())
        let plan = try #require(model.plan)
        let first = try #require(plan.newTransactions.first)
        let key = incoming ? "salary" : "gifts"
        model.setCategory(FinanceCategory.systemID(for: key), for: first.id)
        let card = Account(name: "Банк Б", kind: .card, currency: .byn)
        try await accounts.save(card)
        let partners = (0..<count).map {
            FinanceTransaction(accountID: card.id, bookedAt: Self.day.addingTimeInterval(TimeInterval($0 * 3_600)),
                               amount: amount.negated, merchantRaw: "Перевод P2P", source: .manual)
        }
        try await transactions.save(partners)
        let before = Set(try await transactions.transactions(TransactionQuery()))
        try await hideTransferCategory("taxi", in: model)
        let links = try #require(model.plan?.links)
        try #require(links.count == count - 1)
        if count == 2 {
            let second = plan.newTransactions[1]
            #expect(links[0].outgoing.id == (incoming ? partners[0].id : second.id))
            #expect(links[0].incoming.id == (incoming ? second.id : partners[0].id))
        }
        for link in links { await model.setIncluded(false, link: link) }
        try #require(model.plan?.links.allSatisfy(\.isExcluded) == true)

        try await hideTransferCategory(key, in: model)
        let refreshed = try #require(model.plan)
        #expect(Set(refreshed.links.map(\.id)) == Set(links.map(\.id)))
        #expect(refreshed.links.allSatisfy(\.isExcluded) && refreshed.transferLinks.isEmpty)
        #expect(refreshed.newTransactions.allSatisfy { $0.kind == first.kind && !$0.categoryLocked })
        #expect(refreshed.newTransactions.first?.categoryID != FinanceCategory.systemID(for: key))
        await model.confirm()
        try #require(model.phase == .done(imported: count))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 2 * count && saved.allSatisfy { $0.transferPairID == nil })
        #expect(before.isSubset(of: saved))
        try await checkTransferTotals(Int64(count) * 10_000)
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        #expect(Set(try await transactions.transactions(TransactionQuery())) == before)
    }

    /// Пара 4–5 ближе, чем обе возможности для операции 3-го числа. Отказ от неё
    /// не должен менять состав доступных сторон между превью и транзакцией записи.
    private func overlappingTransferPreview(incoming: Bool) async throws -> (ImportModel, ImportLink, ImportLink) {
        let first = Money(minorUnits: incoming ? 10_000 : -10_000, currency: .byn)
        let second = Account(name: "Банк Б", kind: .card, currency: .byn)
        let third = Account(name: "Банк В", kind: .card, currency: .byn)
        try await accounts.save(second)
        try await accounts.save(third)
        let partner = FinanceTransaction(accountID: second.id, bookedAt: Self.day.addingTimeInterval(2 * 86_400),
                                         amount: first.negated, merchantRaw: "Перевод P2P", source: .manual)
        let rival = FinanceTransaction(accountID: third.id, bookedAt: Self.day.addingTimeInterval(4 * 86_400),
                                       amount: first, merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([partner, rival])
        let model = makeModel(FakeParser(rows: [
            ParsedRow(bookedAt: Self.day, amount: first, description: "Перевод P2P"),
            ParsedRow(bookedAt: Self.day.addingTimeInterval(3 * 86_400), amount: first.negated, description: "Перевод P2P")
        ]))
        await model.open(try file())
        let plan = try #require(model.plan)
        let accepted = try #require(plan.links.first { $0.outgoing.id == partner.id || $0.incoming.id == partner.id })
        let excluded = try #require(plan.links.first { $0.outgoing.id == rival.id || $0.incoming.id == rival.id })
        await model.setIncluded(false, link: excluded)
        try #require(model.plan?.transferLinks.map(\.pairID) == [accepted.id])
        return (model, accepted, excluded)
    }

    enum ExcludedCategoryChoice: CaseIterable { case category, cleared, refreshed, hidden }

    @Test("Снятая пара и выбор категории одинаково учитываются при пересчёте и записи",
          arguments: [false, true], ExcludedCategoryChoice.allCases)
    func transferExclusionConsistentCommit(incoming: Bool, choice: ExcludedCategoryChoice) async throws {
        let (model, accepted, excluded) = try await overlappingTransferPreview(incoming: incoming)
        let plan = try #require(model.plan)
        let edited = incoming ? excluded.outgoing : excluded.incoming
        let key = incoming ? "gifts" : "salary"
        let category = choice == .cleared ? nil : FinanceCategory.systemID(for: key)
        model.setCategory(category, for: edited.id)
        if choice == .refreshed { try await hideTransferCategory("taxi", in: model) }
        if choice == .hidden { try await hideTransferCategory(key, in: model) }
        let refreshed = try #require(model.plan)
        try #require(refreshed.links.filter(\.isExcluded).map(\.id) == [excluded.id])
        try #require(refreshed.transferLinks.map(\.pairID) == [accepted.id])
        let expected = try #require(refreshed.newTransactions.first { $0.id == edited.id })
        #expect(expected.categoryLocked == (choice != .hidden))
        if choice != .hidden { #expect(expected.categoryID == category) }
        let before = try await transactions.transactions(TransactionQuery())
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 4 && saved.filter { $0.transferPairID == accepted.id }.count == 2)
        let actual = try #require(saved.first { $0.id == edited.id })
        #expect(actual.kind == expected.kind && actual.transferPairID == nil)
        #expect(actual.categoryLocked == expected.categoryLocked && actual.categoryID == expected.categoryID)
        #expect(!saved.contains { $0.transferPairID == excluded.id })
        try await checkTransferTotals(10_000)
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        let remaining = try await transactions.transactions(TransactionQuery())
        #expect(Set(remaining.map(\.id)) == Set(before.map(\.id)))
        #expect(remaining.allSatisfy { $0.transferPairID == nil })
    }

    enum HistoryAfterExclusion: CaseIterable { case unrelated, competitor, editedSide }

    @Test("Исключение относится только к исходной операции и не скрывает реального конкурента",
          arguments: [false, true], HistoryAfterExclusion.allCases)
    func transferExclusionHistory(incoming: Bool, change: HistoryAfterExclusion) async throws {
        let (model, accepted, excluded) = try await overlappingTransferPreview(incoming: incoming)
        let plan = try #require(model.plan)
        let edited = incoming ? excluded.outgoing : excluded.incoming
        model.setCategory(nil, for: edited.id)
        let original = incoming ? excluded.incoming : excluded.outgoing
        if change == .editedSide {
            // Тот же ID, но время теперь ближе к сохранённой стороне принятой пары.
            var changed = original
            changed.bookedAt.addTimeInterval(-120)
            try await transactions.save([changed])
        } else {
            let other = Account(name: "Банк Г", kind: .card, currency: .byn)
            try await accounts.save(other)
            var extra = FinanceTransaction(accountID: other.id, bookedAt: Self.day, amount: original.amount,
                                           merchantRaw: "Перевод P2P", source: .manual)
            if change == .unrelated { extra.amount.minorUnits += 1 }
            try await transactions.save([extra])
        }
        let before = try await transactions.transactions(TransactionQuery())
        await model.confirm()
        let saved = try await transactions.transactions(TransactionQuery())
        if change == .unrelated {
            try #require(model.phase == .done(imported: 2))
            #expect(saved.filter { $0.transferPairID == accepted.id }.count == 2)
            #expect(saved.first { $0.id == original.id } == original)
        } else {
            #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
            #expect(saved == before)
            var balances = accounts.observeBalances().makeAsyncIterator()
            #expect(try await balances.next()?[plan.account.id] == nil)
        }
    }

    @Test("Явный возврат снятой связи не разрешает подмену её стороны более близкой",
          arguments: [false, true])
    func transferExclusionRestore(incoming: Bool) async throws {
        let amount = Money(minorUnits: incoming ? 10_000 : -10_000, currency: .byn)
        let other = Account(name: "Банк Б", kind: .card, currency: .byn)
        try await accounts.save(other)
        let partner = FinanceTransaction(accountID: other.id, bookedAt: Self.day.addingTimeInterval(900),
                                         amount: amount.negated, merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([partner])
        let row = ParsedRow(bookedAt: Self.day, amount: amount, description: "Перевод P2P")
        let model = makeModel(FakeParser(rows: [row]))
        await model.open(try file())
        let link = try #require(model.plan?.links.first)
        await model.setIncluded(false, link: link)
        let replacement = FinanceTransaction(accountID: other.id, bookedAt: Self.day,
                                             amount: amount.negated, merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([replacement])
        let before = try await transactions.transactions(TransactionQuery())
        await model.setIncluded(true, link: link)
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(!model.canConfirm)
        await model.confirm()
        #expect(try await transactions.transactions(TransactionQuery()) == before)
    }

    @Test("Снятие нескольких внутренних пар сохраняет ручные ответы при возврате только одной связи")
    func transferExclusionMultipleSides() async throws {
        let rows = [0, 900, 1_800].flatMap { time in
            [Int64(-10_000), 10_000].map {
                ParsedRow(bookedAt: Self.day.addingTimeInterval(TimeInterval(time)),
                          amount: Money(minorUnits: $0, currency: .byn), description: "Перевод 123456")
            }
        }
        let model = makeModel(FakeParser(rows: rows))
        await model.open(try file())
        let plan = try #require(model.plan)
        try #require(plan.links.count == 3)
        let salary = FinanceCategory.systemID(for: "salary")
        for link in plan.links {
            await model.setIncluded(false, link: link)
            model.setCategory(nil, for: link.outgoing.id)
            model.setCategory(salary, for: link.incoming.id)
        }
        try await hideTransferCategory("salary", in: model)
        await model.setIncluded(true, link: plan.links[1])
        let refreshed = try #require(model.plan)
        #expect(refreshed.links.filter { !$0.isExcluded }.map(\.id) == [plan.links[1].id])
        #expect(refreshed.links.filter(\.isExcluded).count == 2)
        await model.confirm()
        try #require(model.phase == .done(imported: 6))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.filter { $0.transferPairID == plan.links[1].id && !$0.categoryLocked }.count == 2)
        #expect(saved.filter { $0.kind == .expense && $0.categoryLocked && $0.categoryID == nil }.count == 2)
        #expect(saved.filter { $0.kind == .income && !$0.categoryLocked && $0.categoryID != salary }.count == 2)
        try await checkTransferTotals(20_000)
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }

    @Test("Новую сторону снятой пары уже записала другая партия. Её нельзя отдать третьей строке",
          arguments: [false, true], [false, true])
    func transferDecisionOtherBatch(incoming: Bool, refresh: Bool) async throws {
        let target = Account(name: "Карта", kind: .card, currency: .byn, bankID: "test.bank", maskedNumber: "1234")
        try await accounts.save(target)
        let amount = Money(minorUnits: incoming ? 10_000 : -10_000, currency: .byn)
        let first = ParsedRow(bookedAt: Self.day, amount: amount, description: "Перевод 123456")
        let second = ParsedRow(bookedAt: Self.day, amount: amount.negated, description: "Перевод 123456")
        let third = ParsedRow(bookedAt: Self.day.addingTimeInterval(3_600), amount: amount, description: "Перевод 123456")
        let model = makeModel(FakeParser(rows: [first, second, third]))
        let url = try file("all.csv", "first;second;third")
        await model.open(url)
        let plan = try #require(model.plan)
        let link = try #require(plan.links.first)
        try #require(plan.account.id == target.id && plan.newTransactions[1].transferPairID == link.id)
        await model.setIncluded(false, link: link)
        try #require(model.plan?.links.first?.isExcluded == true)

        let other = makeModel(FakeParser(rows: [second]))
        await other.open(try file("side.csv", "second"))
        await other.confirm()
        try #require(other.phase == .done(imported: 1))
        let before = try await transactions.transactions(TransactionQuery())
        let occupied = try #require(before.first)
        try #require(occupied.id == plan.newTransactions[1].id && occupied.importBatchID != plan.batchID)
        if refresh {
            var hidden = try #require(model.categories.all.first { $0.systemKey == "taxi" })
            hidden.isHidden = true
            try await GRDBCategoryRepository(database: database).save(hidden)
            let observer = Task { await model.observePreviewCategories() }
            defer { observer.cancel() }
            try await waitUntil {
                model.phase != .preview || model.categories.all.contains { $0.id == hidden.id && $0.isHidden }
            }
            #expect(!model.canConfirm)
        }
        await model.confirm()
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        let hash = ImportModel.fileHash(try Data(contentsOf: url))
        let imports = GRDBImportRepository(database: database)
        #expect(try await imports.batches(fileHash: hash).isEmpty)

        try await imports.rollback(#require(occupied.importBatchID))
        await model.open(url)
        let fresh = try #require(model.plan)
        let freshLink = try #require(fresh.links.first)
        try #require(freshLink.id == link.id)
        await model.setIncluded(false, link: freshLink)
        await model.confirm()
        try #require(model.phase == .done(imported: 3))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 3 && saved.allSatisfy { $0.transferPairID == nil && $0.importBatchID == fresh.batchID })
        try await imports.rollback(fresh.batchID)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }

    /// В момент операции есть два равных кандидата с разных счетов. Свободная
    /// строка влияет на выбор, хотя сама не входит в показанную пару.
    private func ambiguousTransferPreview(
        incoming: Bool
    ) async throws -> (ImportModel, ImportLink, FinanceTransaction, [FinanceTransaction]) {
        let other = Account(name: "Банк Б", kind: .card, currency: .byn)
        try await accounts.save(other)
        let amount = Money(minorUnits: incoming ? 10_000 : -10_000, currency: .byn)
        let partners = [0, 3_600].map {
            FinanceTransaction(accountID: other.id, bookedAt: Self.day.addingTimeInterval(TimeInterval($0)),
                               amount: amount.negated, merchantRaw: "Перевод P2P", source: .manual)
        }
        try await transactions.save(partners)
        let model = makeModel(FakeParser(rows: [amount, amount.negated].map {
            ParsedRow(bookedAt: Self.day, amount: $0, description: "Перевод 123456")
        }))
        await model.open(try file())
        let plan = try #require(model.plan)
        let link = try #require(plan.links.first)
        try #require(plan.transferLinks.map(\.transactionID) == [partners[1].id])
        let free = try #require(plan.newTransactions.first { $0.transferPairID == nil })
        return (model, link, free, partners)
    }

    @Test("Ручной выбор на свободной строке не мешает снять показанную связь с другим счётом",
          arguments: [false, true], [false, true])
    func transferDecisionDisableAfterEdit(incoming: Bool, clear: Bool) async throws {
        let (model, link, free, _) = try await ambiguousTransferPreview(incoming: incoming)
        let plan = try #require(model.plan)
        let before = try await transactions.transactions(TransactionQuery())
        let category = clear ? nil : FinanceCategory.systemID(for: incoming ? "gifts" : "salary")
        model.setCategory(category, for: free.id)
        await model.setIncluded(false, link: link)
        try #require(model.phase == .preview && model.canConfirm)
        try #require(model.plan?.links.filter(\.isExcluded).map(\.id) == [link.id])
        #expect(model.plan?.transferLinks.isEmpty == true)
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        let edited = try #require(saved.first { $0.id == free.id })
        #expect(edited.categoryLocked && edited.categoryID == category)
        #expect(saved.count == 4 && saved.allSatisfy { $0.transferPairID == nil })
        #expect(Set(before).isSubset(of: saved))
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
    }

    enum OccupiedRow: CaseIterable { case independent, excluded, accepted, wallet }

    @Test("При записи чужую строку с тем же ID нельзя перезаписать, даже если у неё нет отпечатка",
          arguments: OccupiedRow.allCases)
    func transferDecisionOccupiedID(_ kind: OccupiedRow) async throws {
        let other = Account(name: "Другой счёт", kind: .card, currency: .byn)
        try await accounts.save(other)
        let amount = Money(minorUnits: -10_000, currency: .byn)
        let debit = ParsedRow(bookedAt: Self.day, amount: amount,
                              description: kind == .wallet ? "ATM BLR" : "Перевод 123456")
        let credit = ParsedRow(bookedAt: Self.day, amount: amount.negated, description: "Перевод 123456")
        let rows = kind == .independent || kind == .wallet ? [debit] : [debit, credit]
        let model = makeModel(FakeParser(rows: rows))
        let url = try file()
        await model.open(url)
        let plan = try #require(model.plan)
        if kind == .excluded {
            let link = try #require(plan.links.first)
            await model.setIncluded(false, link: link)
        }
        let id = try #require(kind == .wallet ? plan.walletTransactions.first?.id : plan.newTransactions.first?.id)
        if kind == .independent { model.setCategory(nil, for: id) }
        let occupied = FinanceTransaction(
            id: id, accountID: other.id, bookedAt: Self.day.addingTimeInterval(-30 * 86_400),
            amount: Money(minorUnits: -700, currency: .byn), merchantRaw: "Покупка", source: .manual
        )
        try await transactions.save([occupied])
        let before = try await transactions.transactions(TransactionQuery())
        try #require(model.canConfirm)
        await model.confirm()
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        let hash = ImportModel.fileHash(try Data(contentsOf: url))
        #expect(try await GRDBImportRepository(database: database).batches(fileHash: hash).isEmpty)
        var cards = accounts.observeAccounts().makeAsyncIterator()
        #expect(try await cards.next()?.map(\.id) == [other.id])
    }

    @Test("Сразу после правки изменившуюся пару нужно показать заново, сохранив ручной выбор",
          arguments: [false, true], [false, true])
    func transferDecisionDirectReview(incoming: Bool, unrelated: Bool) async throws {
        try await checkTransferReview(incoming: incoming, unrelated: unrelated, restore: false)
    }

    @Test("После выключения и возврата пары ручная правка меняет встречную операцию только через новое превью",
          arguments: [false, true], [false, true])
    func transferDecisionRestoredReview(incoming: Bool, unrelated: Bool) async throws {
        try await checkTransferReview(incoming: incoming, unrelated: unrelated, restore: true)
    }

    private func checkTransferReview(incoming: Bool, unrelated: Bool, restore: Bool) async throws {
        let (model, original, free, partners) = try await ambiguousTransferPreview(incoming: incoming)
        let initial = try #require(model.plan)
        if restore {
            try await restoreTransfer(original, in: model)
            try #require(model.plan?.transferLinks.map(\.transactionID) == [partners[1].id])
        }
        let category = FinanceCategory.systemID(for: incoming ? "gifts" : "salary")
        model.setCategory(category, for: free.id)
        if unrelated {
            let neighbor = FinanceTransaction(accountID: partners[0].accountID, bookedAt: Self.day,
                                              amount: Money(minorUnits: 9_000, currency: .byn),
                                              merchantRaw: "Перевод P2P", source: .manual)
            try await transactions.save([neighbor])
        }
        let before = try await transactions.transactions(TransactionQuery())
        await model.confirm()
        try #require(model.phase == .preview && model.canConfirm)
        #expect(model.errorMessage == ImportModel.message(for: ImportCommitError.transferReviewRequired))
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        let refreshed = try #require(model.plan)
        #expect(refreshed.batchID == initial.batchID && refreshed.account.id == initial.account.id)
        let replacement = try #require(refreshed.links.first)
        #expect(!replacement.isExcluded && replacement.id != original.id)
        #expect(refreshed.transferLinks.map(\.transactionID) == [partners[0].id])
        let edited = try #require(refreshed.newTransactions.first { $0.id == free.id })
        #expect(edited.categoryLocked && edited.categoryID == category)
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.first { $0.id == partners[1].id }?.transferPairID == nil)
        #expect(saved.first { $0.id == partners[0].id }?.transferPairID == replacement.id)
        #expect(saved.filter { $0.transferPairID == replacement.id }.count == 2)
        let manual = try #require(saved.first { $0.id == free.id })
        #expect(manual.categoryLocked && manual.categoryID == category && manual.transferPairID == nil)
    }

    /// Возвращаем именно снятую пару через актуальный переключатель превью.
    private func restoreTransfer(_ link: ImportLink, in model: ImportModel) async throws {
        await model.setIncluded(false, link: link)
        let excluded = try #require(model.plan?.links.first { $0.id == link.id })
        try #require(excluded.isExcluded)
        await model.setIncluded(true, link: excluded)
        try #require(model.plan?.links.contains { $0.id == link.id && !$0.isExcluded } == true)
    }

    @Test("При смене пары на пересчёте отложенная категория остаётся у строки, снятие и возврат новой пары обратимы",
          arguments: [false, true], [ExcludedCategoryChoice.category, .cleared, .hidden])
    func transferDecisionReplacementToggle(incoming: Bool, choice: ExcludedCategoryChoice) async throws {
        let (model, original, free, partners) = try await ambiguousTransferPreview(incoming: incoming)
        let paired = incoming ? original.incoming : original.outgoing
        let deferred = FinanceCategory.systemID(for: incoming ? "salary" : "gifts")
        await model.setIncluded(false, link: original)
        model.setCategory(deferred, for: paired.id)
        await model.setIncluded(true, link: original)
        try #require(model.plan?.transferLinks.map(\.transactionID) == [partners[1].id])

        let key = incoming ? "gifts" : "salary"
        let category = choice == .cleared ? nil : FinanceCategory.systemID(for: key)
        model.setCategory(category, for: free.id)
        try await hideTransferCategory(choice == .hidden ? key : "taxi", in: model)
        let replacement = try #require(model.plan?.links.first)
        try #require(replacement.id != original.id && !replacement.isExcluded)
        try #require(model.plan?.transferLinks.map(\.transactionID) == [partners[0].id])
        try await hideTransferCategory("travel", in: model)
        try #require(model.plan?.links.first?.id == replacement.id)
        try await restoreTransfer(replacement, in: model)
        await model.setIncluded(false, link: replacement)
        let plan = try #require(model.plan)
        #expect(plan.links.count == 1 && plan.links.first?.isExcluded == true)
        let released = try #require(plan.newTransactions.first { $0.id == paired.id })
        #expect(released.categoryLocked && released.categoryID == deferred)
        let edited = try #require(plan.newTransactions.first { $0.id == free.id })
        #expect(edited.categoryLocked == (choice != .hidden))
        if choice != .hidden { #expect(edited.categoryID == category) }
        let before = try await transactions.transactions(TransactionQuery())
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 4 && saved.allSatisfy { $0.transferPairID == nil })
        #expect(saved.first { $0.id == paired.id }?.categoryID == deferred)
        #expect(saved.first { $0.id == free.id }?.categoryID == edited.categoryID)
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
    }

    @Test("Если после ручной правки у строки больше нет пары, возвращаем её отложенную категорию",
          arguments: [false, true], [false, true])
    func transferDecisionRestoredWithoutPartner(incoming: Bool, own: Bool) async throws {
        let amount = Money(minorUnits: incoming ? 10_000 : -10_000, currency: .byn)
        let first = Account(name: "Банк Б", kind: .card, currency: .byn)
        let second = Account(name: "Банк В", kind: .card, currency: .byn)
        try await accounts.save(first)
        try await accounts.save(second)
        let partner = FinanceTransaction(accountID: first.id, bookedAt: Self.day, amount: amount.negated,
                                         merchantRaw: "Перевод P2P из кошелька", source: .manual)
        let rival = FinanceTransaction(accountID: second.id, bookedAt: Self.day, amount: amount,
                                       merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([partner, rival])
        let before = try await transactions.transactions(TransactionQuery())
        // Изначально у операции банка В два равноудалённых кандидата. После
        // выбора категории остаётся только банк Б. Обе сохранённые строки
        // участвуют в поиске, но связывать их между собой этот импорт не может.
        let model = makeModel(FakeParser(rows: [
            ParsedRow(bookedAt: Self.day, amount: amount.negated, description: "Перевод P2P"),
            ParsedRow(bookedAt: Self.day.addingTimeInterval(900), amount: amount,
                      description: own ? "Перевод на свою карту из кошелька" : "Перевод P2P")
        ]))
        await model.open(try file())
        let plan = try #require(model.plan)
        let original = try #require(plan.links.first)
        let free = try #require(plan.newTransactions.first { $0.transferPairID == nil })
        let paired = try #require(plan.newTransactions.first { $0.transferPairID == original.id })
        let deferred = FinanceCategory.systemID(for: incoming ? "salary" : "gifts")
        await model.setIncluded(false, link: original)
        model.setCategory(deferred, for: paired.id)
        await model.setIncluded(true, link: original)
        try #require(model.plan?.transferLinks.map(\.transactionID) == [partner.id])
        model.setCategory(FinanceCategory.systemID(for: incoming ? "gifts" : "salary"), for: free.id)
        await model.confirm()
        try #require(model.phase == .preview && model.plan?.links.isEmpty == true)
        #expect(model.errorMessage == ImportModel.message(for: ImportCommitError.transferReviewRequired))
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        #expect(model.plan?.newTransactions.first { $0.id == paired.id }?.categoryID == deferred)
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(Set(before).isSubset(of: saved))
        #expect(saved.filter(\.categoryLocked).count == 2 && saved.allSatisfy { $0.transferPairID == nil })
        try await checkTransferTotals(20_000)
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
    }

    @Test("Изменение исходной стороны или конкурент новой пары отменяют запись и после явного возврата",
          arguments: [false, true], [false, true])
    func transferDecisionRestoredHistory(incoming: Bool, afterReview: Bool) async throws {
        let (model, original, free, partners) = try await ambiguousTransferPreview(incoming: incoming)
        try await restoreTransfer(original, in: model)
        model.setCategory(nil, for: free.id)
        if afterReview {
            await model.confirm()
            try #require(model.phase == .preview && model.plan?.transferLinks.map(\.transactionID) == [partners[0].id])
            let third = Account(name: "Банк В", kind: .card, currency: .byn)
            try await accounts.save(third)
            let rival = FinanceTransaction(accountID: third.id, bookedAt: partners[0].bookedAt,
                                           amount: partners[0].amount, merchantRaw: "Перевод P2P", source: .manual)
            try await transactions.save([rival])
        } else {
            var changed = partners[1]
            changed.amount.minorUnits += 1
            try await transactions.save([changed])
        }
        let before = try await transactions.transactions(TransactionQuery())
        await model.confirm()
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(model.plan == nil && !model.canConfirm)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
    }

    @Test("Повтор после отката допускает новый кошелёк вместо удалённого")
    func transferDecisionWalletRollback() async throws {
        let target = Account(name: "Карта", kind: .card, currency: .byn, bankID: "test.bank", maskedNumber: "1234")
        try await accounts.save(target)
        let cash = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: -10_000, currency: .byn), description: "ATM BLR")
        let model = makeModel(FakeParser(rows: [cash]))
        let url = try file()
        await model.open(url)
        let plan = try #require(model.plan)
        let oldSide = try #require(plan.walletTransactions.first)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let imports = GRDBImportRepository(database: database)
        try await imports.rollback(plan.batchID)
        try await accounts.delete(oldSide.accountID)
        await model.open(url)
        let fresh = try #require(model.plan)
        let newSide = try #require(fresh.walletTransactions.first)
        try #require(newSide.id == oldSide.id && newSide.accountID != oldSide.accountID)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 2 && saved.allSatisfy { $0.transferPairID == newSide.transferPairID })
        #expect(try await accounts.deletedAccountIDs().contains(oldSide.accountID))
        try await imports.rollback(fresh.batchID)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }
}
