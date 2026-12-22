import Categorization
import Domain
@testable import FeatureImport
import Foundation
@testable import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    @Test("Пересчёт связи с кошельком сохраняет проверку видимости ручного выбора до уведомления",
          arguments: [false, true])
    func hiddenEditAfterWallet(reconnect: Bool) async throws {
        let amount = Money(minorUnits: -700, currency: .byn)
        let purchase = ParsedRow(bookedAt: Self.day, amount: amount, description: "LUNA")
        let cash = ParsedRow(bookedAt: Self.day, amount: amount, description: "ATM BLR")
        let model = makeModel(FakeParser(rows: [purchase, cash]))
        await model.open(try file())
        let plan = try #require(model.plan)
        let link = try #require(plan.links.first)
        let item = try #require(plan.newTransactions.first { $0.merchantRaw == "LUNA" })
        let cafes = FinanceCategory.systemID(for: "cafes")
        var hidden = try #require(model.categories.all.first { $0.id == cafes })
        model.setCategory(cafes, for: item.id)
        try #require(model.plan?.snapshot.previewSelections[item.id] == cafes)
        await model.setIncluded(false, link: link)
        if reconnect { await model.setIncluded(true, link: link) }
        let rebuilt = try #require(model.plan)
        let edited = try #require(rebuilt.newTransactions.first { $0.id == item.id })
        try #require(edited.categoryLocked && edited.categoryID == cafes)
        #expect(rebuilt.snapshot.previewSelections == [item.id: cafes])

        hidden.isHidden = true
        try await GRDBCategoryRepository(database: database).save(hidden)
        await model.confirm()
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.isEmpty)
        #expect(model.errorMessage == ImportModel.message(for: ImportCommitError.categoriesChanged))
        try #require(model.phase == .preview)
        let current = try #require(model.plan?.newTransactions.first { $0.id == item.id })
        #expect(!current.categoryLocked && current.categoryID != cafes)
        #expect(model.plan?.snapshot.previewSelections.isEmpty == true)
        await model.confirm()
        #expect(model.phase == .done(imported: 2))
        let confirmed = try await transactions.transactions(TransactionQuery())
        #expect(confirmed.allSatisfy { $0.categoryID != cafes })
    }

    @Test("Скрытие категории в открытом превью даёт один итог до и после уведомления",
          arguments: [false, true], [false, true])
    func hiddenPreviewEdit(notified: Bool, parent: Bool) async throws {
        let catalog = GRDBCategoryRepository(database: database)
        let rules = GRDBCategoryRuleRepository(database: database)
        let gifts = FinanceCategory.systemID(for: "gifts")
        let cafes = FinanceCategory.systemID(for: "cafes")
        let child = FinanceCategory(name: "Булочная", systemImage: "bag", colorHex: "442211",
                                    parentID: cafes, kind: .expense)
        if parent { try await catalog.save(child) }
        let choice = parent ? child.id : cafes
        try await rules.save(CategoryRule(conditions: [.merchantKey("luna")], categoryID: gifts, origin: .user))
        let amount = Money(minorUnits: -700, currency: .byn)
        let one = ParsedRow(bookedAt: Self.day, amount: amount, description: "LUNA", mcc: 5812)
        let two = ParsedRow(bookedAt: Self.day.addingTimeInterval(60), amount: amount, description: "LUNA")
        let engine = RuleBasedTransactionCategorizer(repository: rules, categories: parent ? catalog : nil)
        let model = makeModel(FakeParser(rows: [one, two]), categorizer: engine)
        await model.open(try file())
        let before = try #require(model.plan)
        let first = try #require(before.newTransactions.first { $0.mcc != nil })
        let second = try #require(before.newTransactions.first { $0.mcc == nil })
        try #require(second.categoryID == gifts)
        model.setCategory(choice, for: first.id)
        try #require(model.plan?.newTransactions.first { $0.id == first.id }?.categoryID == choice)
        try #require(model.plan?.newTransactions.allSatisfy { $0.categoryID != gifts } == true)
        var hidden = try #require(model.categories.all.first { $0.id == cafes })
        hidden.isHidden = true
        try await catalog.save(hidden)
        if notified {
            let observer = Task { await model.observePreviewCategories() }
            defer { observer.cancel() }
            try await waitUntil { model.categories.all.contains { $0.id == cafes && $0.isHidden } }
        } else {
            // До первого уведомления форма ещё показывает недоступный выбор.
            await model.confirm()
            #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
            #expect(model.errorMessage == ImportModel.message(for: ImportCommitError.categoriesChanged))
        }
        try #require(model.phase == .preview && model.plan?.batchID == before.batchID)
        let updated = try #require(model.plan?.newTransactions)
        let current = try #require(updated.first { $0.id == first.id })
        #expect(!current.categoryLocked && current.categoryID != choice)
        #expect(updated.first { $0.id == second.id }?.categoryID == gifts)
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.first { $0.id == first.id }?.categoryID == current.categoryID)
        #expect(saved.first { $0.id == second.id }?.categoryID == gifts)
    }

    @Test("Без автоподбора новый выбор проверяется отдельно от скрытой категории самого холда",
          arguments: [false, true])
    func hiddenHoldAndChoice(cleared: Bool) async throws {
        let hold = try await savedHoldForPreview(name: "LUNA", amount: -500, category: "gifts")
        let repository = GRDBCategoryRepository(database: database)
        let catalog = try await repository.categories()
        var gifts = try #require(catalog.first { $0.id == hold.categoryID })
        gifts.isHidden = true
        try await repository.save(gifts)
        let model = try await previewReplacing(hold, neighbor: nil, reversed: false)
        let first = try #require(model.plan?.newTransactions.first)
        try #require(first.categoryID == gifts.id && first.categoryLocked)
        var cafes = try #require(catalog.first { $0.id == FinanceCategory.systemID(for: "cafes") })
        model.setCategory(cafes.id, for: first.id)
        try #require(model.plan?.newTransactions.first?.categoryID == cafes.id)
        if cleared { model.setCategory(nil, for: first.id) }
        cafes.isHidden = true
        try await repository.save(cafes)
        await model.confirm()
        if !cleared {
            try #require(model.phase == .preview)
            #expect(try await transactions.transactions(TransactionQuery()) == [hold])
            #expect(model.errorMessage == ImportModel.message(for: ImportCommitError.categoriesChanged))
            #expect(model.plan?.newTransactions.first?.categoryID == gifts.id)
            await model.confirm()
        }
        try #require(model.phase == .done(imported: 1))
        let saved = try await transactions.transactions(TransactionQuery())
        let result = try #require(saved.first)
        #expect(saved.count == 1 && result.id == first.id && result.categoryLocked)
        #expect(result.categoryID == (cleared ? nil : gifts.id))
    }

    @Test("После снятия решения холда в переносе участвует только выбор по проведению",
          arguments: [false, true], [false, true])
    func clearedHoldInPreview(otherHold: Bool, reversed: Bool) async throws {
        let old = try await savedHoldForPreview(name: "LUNA", amount: -500, category: "gifts")
        let cafes = FinanceCategory.systemID(for: "cafes")
        let rules = GRDBCategoryRuleRepository(database: database)
        try await rules.save(CategoryRule(conditions: [.merchantKey("luna")], categoryID: cafes, origin: .user))
        if otherHold {
            // Полностью совпадает с заменяемым по полям свёртки истории.
            // Категория другого счёта должна продолжить ограничивать перенос.
            let card = Account(name: "Другой", kind: .card, currency: .byn, bankID: "test.other")
            try await accounts.save(card)
            var retained = FinanceTransaction(accountID: card.id, bookedAt: Self.day, amount: old.amount,
                                              merchantRaw: "LUNA", source: .imported, isPending: true)
            retained.categoryID = old.categoryID
            retained.categoryLocked = true
            try await transactions.save([retained])
        }
        let model = try await previewReplacing(old, neighbor: -800, reversed: reversed)
        let plan = try #require(model.plan)
        let first = try #require(plan.newTransactions.first { $0.amount == old.amount })
        let second = try #require(plan.newTransactions.first { $0.id != first.id })
        try #require(first.categoryID == old.categoryID && first.categoryLocked && second.categoryID == nil)
        model.setCategory(nil, for: first.id)
        let expected = otherHold ? nil : cafes
        #expect(model.plan?.newTransactions.first { $0.id == second.id }?.categoryID == expected)
        #expect(try await transactions.transactions(TransactionQuery(accountID: old.accountID)) == [old])
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        let posted = try #require(saved.first { $0.id == first.id })
        #expect(posted.categoryLocked && posted.categoryID == nil && posted.holdDecisionSource == nil)
        #expect(saved.first { $0.id == second.id }?.categoryID == expected)
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        #expect(try await engine.categorizeHistory(saved) == saved)
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        let restored = try await transactions.transactions(TransactionQuery(accountID: old.accountID))
        #expect(restored.first?.id == old.id && restored.first?.categoryID == old.categoryID)
        let again = try await previewReplacing(old, neighbor: -800, reversed: !reversed)
        #expect(again.plan?.newTransactions.first { $0.amount != old.amount }?.categoryID == nil)
    }

    @Test("Замена зарплаты на продукты у возврата +5 не блокирует доход +8 того же продавца",
          arguments: ["REFUND LUNA", "LUNA"], [false, true])
    func explicitRefundAndIncome(name: String, reversed: Bool) async throws {
        let hold = try await savedHoldForPreview(name: name, amount: 500, category: "salary")
        let groceries = FinanceCategory.systemID(for: "groceries")
        let income = FinanceCategory.systemID(for: "other_income")
        let rules = GRDBCategoryRuleRepository(database: database)
        let rule = CategoryRule(conditions: [.merchantKey("luna"), .merchantSide(.income)],
                                categoryID: income, origin: .user)
        try await rules.save(rule)
        let model = try await previewReplacing(hold, neighbor: 800, reversed: reversed)
        let plan = try #require(model.plan)
        let refund = try #require(plan.newTransactions.first { $0.amount == hold.amount })
        let credit = try #require(plan.newTransactions.first { $0.id != refund.id })
        try #require(refund.categoryID == hold.categoryID && refund.categoryLocked)
        model.setCategory(groceries, for: refund.id)
        #expect(model.plan?.newTransactions.first { $0.id == credit.id }?.categoryID == income)
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        let posted = try #require(saved.first { $0.id == refund.id })
        #expect(posted.categoryID == groceries && posted.categoryLocked)
        #expect(saved.first { $0.id == credit.id }?.categoryID == income)
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        #expect(try await engine.categorizeHistory(saved) == saved)
    }

    @Test("Повторный выбор после снятия категории возвращает исходные имя и MCC подтверждённого холда",
          arguments: ["LUNA", "LU NA"], [false, true])
    func reselectHoldCategory(postedName: String, refresh: Bool) async throws {
        let hold = try await savedHoldForPreview(name: "LUNA", amount: -500, category: "gifts", code: 5812)
        let gifts = try #require(hold.categoryID)
        let rules = GRDBCategoryRuleRepository(database: database)
        let old = CategoryRule(conditions: [.merchantKey("luna")], categoryID: gifts, origin: .user)
        try await rules.save(old)
        let model = try await previewReplacing(hold, neighbor: -800, reversed: refresh, postedName: postedName)
        let plan = try #require(model.plan)
        let posted = try #require(plan.newTransactions.first { $0.amount == hold.amount })
        let neighbor = try #require(plan.newTransactions.first { $0.id != posted.id })
        try #require(posted.confirmedHoldMCC == 5812 && posted.mcc == nil)
        try #require(neighbor.categoryID == nil)
        model.setCategory(nil, for: posted.id)
        let cleared = try #require(model.plan?.newTransactions.first { $0.id == posted.id })
        #expect(cleared.holdDecisionSource == nil && cleared.categoryID == nil)
        #expect(model.plan?.newTransactions.first { $0.id == neighbor.id }?.categoryID == gifts)
        model.setCategory(gifts, for: posted.id)
        let edited = try #require(model.plan?.newTransactions)
        #expect(edited.first { $0.id == posted.id }?.confirmedHoldMCC == 5812)
        #expect(edited.first { $0.id == neighbor.id }?.categoryID == nil)
        if refresh {
            let observing = Task { await model.observePreviewCategories() }
            defer { observing.cancel() }
            var other = try #require(model.categories.all.first { $0.id == FinanceCategory.systemID(for: "taxi") })
            other.isHidden = true
            try await GRDBCategoryRepository(database: database).save(other)
            try await waitUntil { model.categories.all.contains { $0.id == other.id && $0.isHidden } }
            let refreshed = try #require(model.plan?.newTransactions)
            #expect(refreshed.map(\.categoryID) == edited.map(\.categoryID))
            #expect(refreshed.map(\.historyMCC) == edited.map(\.historyMCC))
        }
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        let item = try #require(saved.first { $0.id == posted.id })
        #expect(item.categoryID == gifts && item.categoryLocked)
        #expect(item.mcc == nil && item.merchantRaw == postedName && item.fingerprint == posted.fingerprint)
        #expect(item.confirmedHoldMCC == 5812 && item.holdDecisionSource?.merchantRaw == hold.merchantRaw)
        #expect(saved.first { $0.id == neighbor.id }?.categoryID == nil)
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        #expect(try await engine.categorizeHistory(saved) == saved)
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        let restored = try await transactions.transactions(TransactionQuery())
        #expect(restored.first?.id == hold.id && restored.first?.mcc == 5812)
    }

    @Test("Выбор по проведению не подтверждает прежнее автоматическое назначение холда",
          arguments: [false, true])
    func reselectWithoutHoldAnswer(automatic: Bool) async throws {
        var hold = try await savedHoldForPreview(name: "LUNA", amount: -500, category: "gifts", code: 5812)
        let gifts = try #require(hold.categoryID)
        hold.categoryLocked = false
        if !automatic { hold.categoryID = nil }
        try await transactions.save([hold])
        let model = try await previewReplacing(hold, neighbor: nil, reversed: false, postedName: "LU NA")
        let posted = try #require(model.plan?.newTransactions.first)
        model.setCategory(nil, for: posted.id)
        model.setCategory(gifts, for: posted.id)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let item = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(item.categoryID == gifts && item.categoryLocked)
        #expect(item.mcc == nil && item.holdDecisionSource == nil)
    }

    private func savedHoldForPreview(
        name: String, amount: Int64, category: String, code: Int? = nil
    ) async throws -> FinanceTransaction {
        let card = Account(name: "Карта", kind: .card, currency: .byn, bankID: "test.bank", maskedNumber: "1234")
        try await accounts.save(card)
        let row = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: amount, currency: .byn),
                            description: name, mcc: code, isPending: true)
        let key = ImportDeduplicator.fingerprint(for: row, accountID: card.id, occurrence: 0)
        var hold = FinanceTransaction(accountID: card.id, bookedAt: Self.day, amount: row.amount,
                                      merchantRaw: name, mcc: code, source: .imported, fingerprint: key, isPending: true)
        hold.categoryID = FinanceCategory.systemID(for: category)
        hold.categoryLocked = true
        try await transactions.save([hold])
        return try #require(try await transactions.transactions(TransactionQuery(accountID: card.id)).first)
    }

    private func previewReplacing(
        _ hold: FinanceTransaction, neighbor: Int64?, reversed: Bool, postedName: String? = nil
    ) async throws -> ImportModel {
        var input = [ParsedRow(bookedAt: Self.day, amount: hold.amount, description: postedName ?? hold.merchantRaw)]
        if let neighbor {
            input.append(ParsedRow(bookedAt: Self.day.addingTimeInterval(60),
                                   amount: Money(minorUnits: neighbor, currency: .byn), description: "LUNA"))
        }
        if reversed { input.reverse() }
        let model = makeModel(FakeParser(rows: input))
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { model.accounts.contains { $0.id == hold.accountID } }
        await model.open(try file())
        try #require(model.plan?.replacedHolds.map(\.id) == [hold.id])
        return model
    }
}
