import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    /// После правки проведения прежний доход холда не должен спорить с правилом
    /// другого банка. Превью, запись и повторная раскладка должны совпадать.
    @Test("Правка возврата в превью убирает из истории зарплату заменяемого холда",
          arguments: [false, true])
    func replacedRefundHoldInPreview(reversed: Bool) async throws {
        let rules = GRDBCategoryRuleRepository(database: database)
        let engine = RuleBasedTransactionCategorizer(
            repository: rules, categories: GRDBCategoryRepository(database: database), builtIn: []
        )
        let salary = FinanceCategory.systemID(for: "salary")
        let groceries = FinanceCategory.systemID(for: "groceries")
        let income = FinanceCategory.systemID(for: "other_income")
        let amount = Money(minorUnits: 500, currency: .byn)
        let hold = ParsedRow(bookedAt: Self.day, amount: amount, description: "REFUND LUNA", isPending: true)
        let first = makeModel(FakeParser(rows: [hold]), categorizer: engine)
        await first.open(try file("Холд.csv", "Холд"))
        let pending = try #require(first.plan?.newTransactions.first)
        first.setCategory(salary, for: pending.id)
        await first.confirm()
        try #require(first.phase == .done(imported: 1))

        let source = FinanceTransaction(accountID: Account.ID(), bookedAt: Self.day, amount: amount,
                                        merchantRaw: "LUNA", source: .imported)
        let rule = try #require(AlwaysRule.make(for: source, categoryID: income, existing: []))
        try await rules.save(rule)
        let posted = ParsedRow(bookedAt: Self.day, amount: amount, description: hold.description)
        let credit = ParsedRow(bookedAt: Self.day.addingTimeInterval(60),
                               amount: Money(minorUnits: 800, currency: .byn), description: "LUNA")
        let parser = FakeParser(rows: reversed ? [credit, posted] : [posted, credit])
        let model = makeModel(parser, categorizer: engine)
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { model.accounts.count == 1 }
        await model.open(try file("Проведение.csv", "Проведение"))
        let before = try #require(model.plan)
        try #require(before.replacedHolds.map(\.id) == [pending.id])
        let refund = try #require(before.newTransactions.first { $0.amount == amount })
        let neighbor = try #require(before.newTransactions.first { $0.amount == credit.amount })
        try #require(refund.categoryID == salary && refund.categoryLocked && neighbor.categoryID == nil)

        model.setCategory(groceries, for: refund.id)
        let preview = try #require(model.plan?.newTransactions)
        let corrected = try #require(preview.first { $0.id == refund.id })
        try #require(corrected.categoryID == groceries && corrected.categoryLocked)
        let suggested = try #require(preview.first { $0.id == neighbor.id })
        #expect(suggested.categoryID == income && suggested.categoryEvidence?.ruleID == rule.id)
        #expect(!suggested.categoryLocked)
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let rows = try await transactions.transactions(TransactionQuery())
        let saved = try #require(rows.first { $0.id == neighbor.id })
        #expect(saved.categoryID == suggested.categoryID && saved.categoryEvidence == suggested.categoryEvidence)
        #expect(rows.first { $0.id == refund.id }?.categoryID == groceries)
        let repeated = try await engine.categorizeHistory(rows)
        let recalculated = try #require(repeated.first { $0.id == neighbor.id })
        #expect(recalculated.categoryID == income && recalculated.categoryEvidence?.ruleID == rule.id)
        #expect(recalculated == saved)
    }
}
