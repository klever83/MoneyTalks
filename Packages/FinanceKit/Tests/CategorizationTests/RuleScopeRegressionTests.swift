import Categorization
import Domain
import Foundation
import Testing

extension UncategorizedReviewTests {
    @Test("Старое правило сохраняет исходный ключ, правило со стороной узнаёт возврат", arguments: [
        ("REFUND LUNA", "refund luna"), ("Возврат покупки LUNA", "покупки luna"),
    ])
    func originalMerchantKey(raw: String, key: String) throws {
        let refund = transaction(raw, minor: 500)
        let legacy = CategoryRule(conditions: [.merchantKey(key)], categoryID: cafes, origin: .user)
        let salary = FinanceCategory.systemID(for: "salary")
        let incoming = CategoryRule(conditions: [.merchantKey("luna"), .amountSign(.positive)], categoryID: salary, origin: .user)
        let expense = try #require(AlwaysRule.make(for: transaction("LUNA"), categoryID: cafes, existing: []))
        #expect(CategoryRule.Condition.merchantKey(key).matches(refund))
        #expect(legacy.matches(refund) && !incoming.matches(refund))
        #expect(expense.matches(refund))
        for rules in [[legacy, incoming], [incoming, legacy]] {
            let engine = RuleCategorizer(rules: rules)
            #expect(engine.suggest(for: refund)?.ruleID == legacy.id)
            #expect(engine.suggest(for: transaction("LUNA", minor: 500))?.categoryID == salary)
            #expect(RuleCategorizer(rules: rules + [expense]).suggest(for: refund)?.ruleID == expense.id)
        }
        #expect(!incoming.matches(transaction("Возврат LUNA", minor: 500)))
    }

    @Test("Одно списание не подтверждает лишние возвраты в любом порядке")
    func boundedRefunds() throws {
        let batch = UUID()
        let purchase = transaction("EVROOPT", daysAgo: 2) { $0.importBatchID = batch }
        let full = transaction("EVROOPT", minor: 1000) { $0.importBatchID = batch }
        let partial = transaction("EVROOPT", minor: 500, daysAgo: 1) { $0.importBatchID = batch }
        let expense = try #require(AlwaysRule.make(for: purchase, categoryID: cafes, existing: []))
        let income = try #require(AlwaysRule.make(for: partial, categoryID: FinanceCategory.systemID(for: "salary"), existing: []))
        let engine = RuleCategorizer(rules: [expense, income] + BuiltInRules.all)
        for items in [[purchase, full, partial], [partial, full, purchase], [full, purchase, partial]] {
            let result = engine.apply(to: items)
            #expect(Set(result.filter { $0.categoryID == cafes }.map(\.id)) == [purchase.id, full.id])
            #expect(result.first { $0.id == partial.id }?.categoryID == nil)
            #expect(Set(AlwaysRule.affected(by: expense, in: items)) == [purchase, full])
            #expect(AlwaysRule.affected(by: income, in: items).isEmpty)
            let group = try #require(UncategorizedReview.groups(items).first { $0.transactions.contains(partial) })
            #expect(!group.canCreateRule)
        }
        let confirmed = transaction("Возврат покупки EVROOPT", minor: 1000) { $0.importBatchID = batch }
        #expect(engine.apply(to: [confirmed, partial, purchase]).map(\.categoryID) == [cafes, nil, cafes])
        for name in ["Возврат: EVROOPT", "Refund — evroopt", "EVROOPT: возврат"] {
            let marked = transaction(name, minor: 1000, daysAgo: 1) { $0.importBatchID = batch }
            let credit = transaction("EVROOPT", minor: 500) { $0.importBatchID = batch }
            #expect(MerchantSides([purchase, marked, credit]).side(of: credit) == nil)
        }
        let another = transaction("EVROOPT", minor: 500) { $0.importBatchID = batch }
        for items in [[purchase, partial, another], [another, partial, purchase]] {
            #expect(engine.apply(to: items).compactMap(\.categoryID) == [cafes])
        }
    }

    @Test("Повторный выбор разрешает конфликт, сохраняя оба исходных правила")
    func explicitResolution() throws {
        let purchase = transaction("LUNA")
        let gifts = FinanceCategory.systemID(for: "gifts")
        var first = try #require(AlwaysRule.make(for: purchase, categoryID: cafes, existing: []))
        var second = try #require(AlwaysRule.make(for: purchase, categoryID: gifts, existing: []))
        second.conditions.reverse()
        let group = try #require(UncategorizedReview.groups([purchase]).first)
        for _ in 0..<2 {
            for rules in [[first, second], [second, first]] {
                #expect(RuleCategorizer(rules: rules).suggest(for: purchase) == nil)
                for choice in [cafes, gifts, FinanceCategory.systemID(for: "travel")] {
                    let answer = UncategorizedReview.assign(group, to: choice, always: true, rules: rules)
                    let decision = try #require(answer.rule)
                    #expect(!rules.contains { $0.id == decision.id })
                    #expect(decision.priority > first.priority)
                    let saved = rules + [decision]
                    #expect(RuleCategorizer(rules: saved).suggest(for: purchase)?.categoryID == choice)
                    #expect(AlwaysRule.make(for: purchase, categoryID: choice, existing: saved) == decision)
                }
            }
            swap(&first.id, &second.id)
        }
    }

    @Test("Знак расхода уже, чем покупки вместе с возвратами")
    func negativeIsNarrower() throws {
        let purchase = transaction("LUNA")
        let refund = transaction("Возврат LUNA", minor: 500)
        let general = try #require(AlwaysRule.make(for: purchase, categoryID: cafes, existing: []))
        let negative = CategoryRule(conditions: [.merchantKey("luna"), .amountSign(.negative)],
                                    categoryID: FinanceCategory.systemID(for: "gifts"), origin: .user)
        var resolved = general
        resolved.priority = 1
        for rules in [[general, negative], [negative, general], [resolved, negative], [negative, resolved]] {
            let engine = RuleCategorizer(rules: rules)
            #expect(engine.suggest(for: purchase)?.ruleID == negative.id)
            #expect(engine.suggest(for: refund)?.ruleID == general.id)
            #expect(AlwaysRule.affected(by: general, in: [refund, purchase], existing: rules) == [refund])
        }
    }
}

extension CategoryBackfillTests {
    @Test("Закреплённая покупка остаётся основанием для возврата при повторной раскладке")
    func refundWithLockedPurchase() async throws {
        let cafes = FinanceCategory.systemID(for: "cafes")
        let salary = FinanceCategory.systemID(for: "salary")
        let purchase = transaction("LUNA") {
            $0.importBatchID = UUID()
            $0.categoryID = cafes
            $0.categoryLocked = true
        }
        let refund = transaction("LUNA") {
            $0.accountID = purchase.accountID
            $0.importBatchID = purchase.importBatchID
            $0.bookedAt = purchase.bookedAt.addingTimeInterval(3600)
            $0.amount = Money(minorUnits: 500, currency: .byn)
            $0.kind = .income
        }
        let expense = try #require(AlwaysRule.make(for: purchase, categoryID: cafes, existing: []))
        let income = try #require(AlwaysRule.make(for: refund, categoryID: salary, existing: []))
        let legacy = CategoryRule(conditions: [.merchantKey("luna"), .amountSign(.positive)], categoryID: salary, origin: .user)
        for rules in [[expense, income], [income, legacy]] {
            let store = Store([refund, purchase])
            let categorizer = RuleBasedTransactionCategorizer(repository: TransactionCategorizerTests.StubRules(rules))
            let count = try await CategoryBackfill.run(transactions: store, categorizer: categorizer)
            #expect(count == (rules.contains(expense) ? 1 : 0))
            #expect(store.stored[0].categoryID == (rules.contains(expense) ? cafes : nil))
            #expect(store.stored[1] == purchase)
        }
    }

    @Test("Контекст не попадает в запись, параллельное ручное решение сохраняется")
    func contextIsReadOnly() async throws {
        struct ConcurrentEdit: TransactionCategorizer {
            let store: Store

            func categorize(_ transactions: [FinanceTransaction]) async throws -> [FinanceTransaction] {
                // У прежнего контекста сняли категорию, у ожидающей строки закрепили отсутствие категории.
                store.stored[0].categoryID = nil
                store.stored[1].categoryLocked = true
                return RuleCategorizer(rules: BuiltInRules.all).apply(to: transactions)
            }
        }
        let store = Store([
            transaction("EVROOPT") { $0.categoryID = FinanceCategory.systemID(for: "gifts") },
            transaction("YANDEX GO"),
        ])
        let count = try await CategoryBackfill.run(transactions: store, categorizer: ConcurrentEdit(store: store))
        #expect(count == 0)
        #expect(store.stored.allSatisfy { $0.categoryID == nil })
        #expect(store.stored[1].categoryLocked)
    }
}
