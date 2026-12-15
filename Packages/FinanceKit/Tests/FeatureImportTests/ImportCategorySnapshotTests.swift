import Categorization
import Domain
@testable import FeatureImport
import Foundation
@testable import Persistence
import StatementImport
import Testing

extension ImportModelTests {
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
