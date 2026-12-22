import Categorization
import Domain
@testable import FeatureImport
import Foundation
@testable import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    @Test("Ручной доход вместо возврата в превью ограничивает соседнюю покупку только по MCC",
          arguments: [5411, 5812], [false, true])
    func previewIncomeKeepsRefundMCC(code: Int, reversed: Bool) async throws {
        let rules = GRDBCategoryRuleRepository(database: database)
        let catalog = GRDBCategoryRepository(database: database)
        let groceries = FinanceCategory.systemID(for: "groceries")
        let salary = FinanceCategory.systemID(for: "salary")
        let rule = CategoryRule(conditions: [.merchantKey("luna"), .merchantSide(.expense)],
                                categoryID: groceries, origin: .user)
        try await rules.save(rule)
        let credit = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: 500, currency: .byn),
                               description: "REFUND LUNA", mcc: code)
        let debit = ParsedRow(bookedAt: Self.day.addingTimeInterval(60),
                              amount: Money(minorUnits: -700, currency: .byn), description: "LUNA")
        let parser = FakeParser(rows: reversed ? [debit, credit] : [credit, debit])
        let engine = RuleBasedTransactionCategorizer(repository: rules, categories: catalog, builtIn: [])
        let model = makeModel(parser, categorizer: engine)
        await model.open(try file())
        let before = try #require(model.plan)
        let receipt = try #require(before.newTransactions.first { !$0.amount.isNegative })
        let purchase = try #require(before.newTransactions.first { $0.amount.isNegative })
        try #require(purchase.categoryID == groceries)

        model.setCategory(salary, for: receipt.id)
        let expected = code == 5411 ? groceries : nil
        let preview = try #require(model.plan?.newTransactions.first { $0.id == purchase.id })
        #expect(preview.categoryID == expected && !preview.categoryLocked)
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let rows = try await transactions.transactions(TransactionQuery())
        let manual = try #require(rows.first { $0.id == receipt.id })
        let saved = try #require(rows.first { $0.id == purchase.id })
        #expect(manual.amount == credit.amount && manual.categoryID == salary && manual.categoryLocked)
        #expect(saved.categoryID == expected && saved.categoryEvidence == preview.categoryEvidence)
        #expect(try await rules.rules() == [rule])
        let history = try await rules.merchantHistory(for: ["luna"])
        #expect(history.categories(for: "luna", side: .income) == [salary])
        #expect(history.codes(for: "luna", side: .expense, onlyConfirmed: true) == [code])
        #expect(try await engine.categorizeHistory(rows) == rows)
    }

    @Test("Правка в превью ограничивает старое правило в обе стороны, отказ от категории отменяет ограничение",
          arguments: [false, true], [false, true])
    func conflictingEditInPreview(reversed: Bool, clear: Bool) async throws {
        let rules = GRDBCategoryRuleRepository(database: database)
        let gifts = FinanceCategory.systemID(for: "gifts")
        let cafes = FinanceCategory.systemID(for: "cafes")
        let rule = CategoryRule(conditions: [.merchantKey("luna")], categoryID: gifts, origin: .user)
        try await rules.save(rule)
        let amount = Money(minorUnits: -700, currency: .byn)
        let one = ParsedRow(bookedAt: Self.day, amount: amount, description: "LUNA", mcc: 5812)
        let two = ParsedRow(bookedAt: Self.day.addingTimeInterval(60), amount: amount, description: "LUNA")
        let rows: [ParsedRow] = reversed ? [two, one] : [one, two]
        let model = makeModel(FakeParser(rows: rows))
        await model.open(try file())
        let before = try #require(model.plan)
        let first = try #require(before.newTransactions.first { $0.mcc != nil })
        let second = try #require(before.newTransactions.first { $0.mcc == nil })
        try #require(second.categoryID == gifts)
        model.setCategory(cafes, for: first.id)
        let updated = try #require(model.plan?.newTransactions.first { $0.id == second.id })
        #expect(updated.categoryID == nil && updated.categoryEvidence == nil && !updated.categoryLocked)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
        if clear { model.setCategory(nil, for: first.id) }
        let current = try #require(model.plan?.newTransactions.first { $0.id == second.id })
        let expected = clear ? gifts : nil
        #expect(current.categoryID == expected)
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        let manual = try #require(saved.first { $0.id == first.id })
        #expect(manual.categoryLocked && manual.categoryID == (clear ? nil : cafes))
        #expect(saved.first { $0.id == second.id }?.categoryID == expected)
        #expect(try await rules.rules() == [rule])
    }

    @Test("Пересчёт связи кошелька сохраняет конфликт, а явное снятие категории возвращает подсказку")
    func replanAfterCategoryEdit() async throws {
        let rules = GRDBCategoryRuleRepository(database: database)
        let gifts = FinanceCategory.systemID(for: "gifts")
        let cafes = FinanceCategory.systemID(for: "cafes")
        try await rules.save(CategoryRule(conditions: [.merchantKey("luna")], categoryID: gifts, origin: .user))
        let amount = Money(minorUnits: -700, currency: .byn)
        let one = ParsedRow(bookedAt: Self.day, amount: amount, description: "LUNA", mcc: 5812)
        let two = ParsedRow(bookedAt: Self.day.addingTimeInterval(60), amount: amount, description: "LUNA")
        let cash = ParsedRow(bookedAt: Self.day, amount: amount, description: "ATM BLR")
        let model = makeModel(FakeParser(rows: [one, two, cash]))
        await model.open(try file())
        let before = try #require(model.plan)
        let link = try #require(before.links.first)
        let first = before.newTransactions[0].id
        try #require(before.newTransactions[1].categoryID == gifts)
        model.setCategory(cafes, for: first)
        await model.setIncluded(false, link: link)
        let edited = try #require(model.plan)
        #expect(edited.newTransactions[0].categoryID == cafes && edited.newTransactions[0].categoryLocked)
        #expect(edited.newTransactions[1].categoryID == nil)
        model.setCategory(nil, for: first)
        #expect(model.plan?.newTransactions[1].categoryID == gifts)
        await model.setIncluded(true, link: link)
        #expect(model.plan?.newTransactions[1].categoryID == gifts)
        model.setCategory(cafes, for: first)
        #expect(model.plan?.newTransactions[1].categoryID == nil)
        await model.confirm()
        try #require(model.phase == .done(imported: 3))
        let saved = try await transactions.transactions(TransactionQuery())
        let manual = try #require(saved.first { $0.id == first })
        let other = try #require(saved.first { $0.id == before.newTransactions[1].id })
        #expect(manual.categoryLocked && manual.categoryID == cafes)
        #expect(!other.categoryLocked && other.categoryID == nil && other.categoryEvidence == nil)
    }

    @Test("Хранилище отвергает показанное до правки автоназначение и при неизменных правилах")
    func staleCategoryInsideBatch() async throws {
        let rules = GRDBCategoryRuleRepository(database: database)
        let gifts = FinanceCategory.systemID(for: "gifts")
        let cafes = FinanceCategory.systemID(for: "cafes")
        let rule = CategoryRule(conditions: [.merchantKey("luna")], categoryID: gifts, origin: .user)
        try await rules.save(rule)
        let amount = Money(minorUnits: -230, currency: .byn)
        let one = ParsedRow(bookedAt: Self.day, amount: amount, description: "LUNA", mcc: 5812)
        let two = ParsedRow(bookedAt: Self.day.addingTimeInterval(60), amount: amount, description: "LUNA")
        let model = makeModel(FakeParser(rows: [one, two]))
        await model.open(try file())
        var plan = try #require(model.plan)
        try #require(plan.newTransactions[1].categoryID == gifts)
        plan.newTransactions[0].categoryID = cafes
        plan.newTransactions[0].categoryLocked = true
        let batch = ImportBatch(id: plan.batchID, accountID: plan.account.id, bankName: plan.bank.name,
                                fileName: "Синтетика", fileHash: nil, transactionCount: 2,
                                createdAccount: plan.isNewAccount)
        let repo = GRDBImportRepository(database: database)
        await #expect(throws: ImportCommitError.categoriesChanged) {
            try await repo.commitImport(batch: batch, accounts: plan.accountsToSave, transactions: plan.transactionsToSave,
                                        links: [], supersededHolds: [], snapshot: plan.snapshot)
        }
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }

    @Test("Пока превью открыто, подтверждение в другом банке отменяет старую подсказку",
          arguments: [false, true])
    func staleMerchantPreview(alterRule: Bool) async throws {
        let first = Account(name: "Первый", kind: .card, currency: .byn, bankID: "test.other")
        try await accounts.save(first)
        let rules = GRDBCategoryRuleRepository(database: database)
        let gifts = FinanceCategory.systemID(for: "gifts")
        let cafes = FinanceCategory.systemID(for: "cafes")
        let rule = CategoryRule(conditions: [.merchantKey("luna")], categoryID: gifts, origin: .user)
        try await rules.save(rule)
        let amount = Money(minorUnits: -700, currency: .byn)
        var source = FinanceTransaction(accountID: first.id, bookedAt: Self.day, amount: amount,
                                        merchantRaw: "LUNA", mcc: 5812, source: .imported)
        try await transactions.save([source])
        let target = ParsedRow(bookedAt: Self.day, amount: amount, description: "LUNA")
        let side = ParsedRow(bookedAt: Self.day, amount: amount, description: "NOVA")
        let model = makeModel(FakeParser(rows: [target, side]))
        await model.open(try file())
        let before = try #require(model.plan)
        try #require(before.newTransactions.first?.categoryID == gifts)
        let second = try #require(before.newTransactions.last)
        model.setCategory(cafes, for: second.id)
        if alterRule {
            try await rules.delete(rule.id)
        } else {
            source.categoryID = gifts
            source.categoryLocked = true
            try await transactions.save([source])
        }
        await model.confirm()
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.map(\.id) == [source.id])
        try #require(model.phase == .preview && model.canConfirm)
        #expect(model.errorMessage != nil)
        let after = try #require(model.plan)
        #expect(after.newTransactions.first?.categoryID == nil)
        #expect(after.newTransactions.last?.categoryID == cafes)
        #expect(after.newTransactions.last?.categoryLocked == true)
        #expect(before.batchID == after.batchID)
        await model.confirm()
        #expect(model.phase == .done(imported: 2))
        let rows = try await transactions.transactions(TransactionQuery(accountID: after.account.id))
        #expect(rows.first { $0.merchantRaw == "LUNA" }?.categoryID == nil)
        #expect(rows.first { $0.merchantRaw == "NOVA" }?.categoryID == cafes)
    }

    @Test("В транзакции проверяем и новые правила, и ручной отказ, и отменённую правку",
          arguments: ["новое", "отменено", "вручную", "другой продавец"])
    func ruleDuringCommit(change: String) async throws {
        let (release, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        let imports = PausedImport(base: GRDBImportRepository(database: database), release: release)
        let rules = GRDBCategoryRuleRepository(database: database)
        let gifts = FinanceCategory.systemID(for: "gifts")
        let name = change == "другой продавец" ? "nova" : "luna"
        let rule = CategoryRule(conditions: [.merchantKey(name)], categoryID: gifts, origin: .user)
        let amount = Money(minorUnits: -700, currency: .byn)
        let target = ParsedRow(bookedAt: Self.day, amount: amount, description: "LUNA")
        let engine = RuleBasedTransactionCategorizer(
            repository: rules, categories: GRDBCategoryRepository(database: database)
        )
        let model = makeModel(FakeParser(rows: [target]), categorizer: engine, imports: imports)
        await model.open(try file())
        let before = try #require(model.plan?.newTransactions.first)
        try #require(before.categoryID == nil)
        if change == "вручную" { model.setCategory(nil, for: before.id) }
        let confirmation = Task { await model.confirm() }
        try await waitUntil { model.phase == .working }
        try await rules.save(rule)
        if change == "отменено" { try await rules.delete(rule.id) }
        resume.finish()
        await confirmation.value
        if change == "новое" {
            try #require(model.phase == .preview && model.canConfirm)
            #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
            var iterator = accounts.observeAccounts().makeAsyncIterator()
            let savedAccounts = try await iterator.next()
            #expect(savedAccounts?.isEmpty == true)
            #expect(model.plan?.newTransactions.first?.categoryID == gifts)
            await model.confirm()
        }
        #expect(model.phase == .done(imported: 1))
        let items = try await transactions.transactions(TransactionQuery())
        let saved = try #require(items.first)
        #expect(items.count == 1)
        #expect(saved.categoryID == (change == "новое" ? gifts : nil))
        #expect(saved.categoryLocked == (change == "вручную"))
    }
}
