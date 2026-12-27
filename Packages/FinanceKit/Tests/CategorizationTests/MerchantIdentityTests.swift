import Categorization
import Domain
import Testing

extension BuiltInRulesTests {
    @Test("Слово BANK в названии банка и в заголовке карточной покупки", arguments: [
        ("BISTRO LIME BANK", false), ("BANK BISTRO LIME", false),
        ("Retail BLR MINSK BISTRO LIME.BANK", false), ("BISTRO LIME BANK BLR, MINSK", false),
        ("Bank-card payment: BISTRO LIME BANK", false), ("BISTRO LIME BANK CARD PAYMENT", false),
        ("Retail BLR MINSK BANK CARD PAYMENT BISTRO LIME", true),
        ("PAYMENT BY BANK CARD BISTRO LIME", true), ("Bank-card payment: BISTRO LIME", true),
        ("Retail BLR BANK CARD PAYMENT BISTRO LIME", true),
        ("Retail RUS BANK CARD PAYMENT BISTRO LIME", true),
        ("Retail GEO PAYMENT BY BANK CARD BISTRO LIME", true),
        ("Retail NLD BANK CARD PAYMENT BISTRO LIME", true),
        ("Retail GEO TBILISI PAYMENT BY BANK CARD BISTRO LIME", true),
        ("BANK CARD PAYMENT LUNA", true)
    ])
    func merchantIdentityBank(_ raw: String, _ shop: Bool) throws {
        let payment = transaction(raw)
        let key = raw.hasSuffix("LUNA") ? "luna" : "bistro lime"
        if key == "bistro lime" {
            #expect(categorizer.suggest(for: payment)?.categoryID == (shop ? FinanceCategory.systemID(for: "cafes") : nil))
        }
        let gifts = FinanceCategory.systemID(for: "gifts")
        let current = try #require(AlwaysRule.make(for: transaction(key), categoryID: gifts, existing: []))
        let legacy = CategoryRule(conditions: [.merchantKey(key)], categoryID: gifts, origin: .user)
        #expect(AlwaysRule.merchantKey(for: payment) == (shop ? key : nil))
        for rule in [legacy, current] {
            #expect(rule.matches(payment) == shop)
            let result = RuleCategorizer(rules: [rule] + BuiltInRules.all).suggest(for: payment)
            #expect(result?.ruleID == (shop ? rule.id : nil))
            #expect(AlwaysRule.affected(by: rule, in: [payment]).count == (shop ? 1 : 0))
        }
    }

    @Test("Заголовок не отменяет проверку комиссии, перевода и признака возврата")
    func merchantIdentityPaymentPurpose() throws {
        let gifts = FinanceCategory.systemID(for: "gifts")
        let current = try #require(AlwaysRule.make(for: transaction("BISTRO LIME"), categoryID: gifts, existing: []))
        let legacy = CategoryRule(conditions: [.merchantKey("bistro lime")], categoryID: gifts, origin: .user)
        for raw in ["BANK CARD PAYMENT FEE BISTRO LIME", "BANK CARD PAYMENT P2P BISTRO LIME"] {
            let item = transaction(raw)
            for rule in [legacy, current] {
                #expect(!rule.matches(item))
                #expect(AlwaysRule.affected(by: rule, in: [item]).isEmpty)
                #expect(RuleCategorizer(rules: [rule]).suggest(for: item) == nil)
            }
        }
        for raw in ["REFUND: BANK CARD PAYMENT BISTRO LIME", "Возврат покупки PAYMENT BY BANK CARD BISTRO LIME"] {
            let refund = transaction(raw, minor: 500)
            #expect(current.matches(refund))
            #expect(!legacy.matches(refund))
        }
    }

    @Test("Два написания одного сервиса не отменяют MCC, разные ответы и ручную фиксацию")
    func merchantIdentityChoice() throws {
        let gifts = FinanceCategory.systemID(for: "gifts")
        let cafes = FinanceCategory.systemID(for: "cafes")
        let en = transaction("YANDEX.EDA")
        let ru = transaction("Яндекс Еда")
        let english = try #require(AlwaysRule.make(for: en, categoryID: gifts, existing: []))
        let russian = CategoryRule(conditions: [.merchantKey("яндекс еда"), .merchantSide(.expense)],
                                   categoryID: cafes, origin: .user)
        #expect(english.matches(ru) && russian.matches(en))
        #expect(english.matches(transaction("YANDEXEDA")))
        #expect(english.matches(transaction("Возврат Яндекс Еда", minor: 100)))
        let revised = try #require(AlwaysRule.make(for: en, categoryID: gifts, existing: [russian]))
        #expect(revised.id == russian.id && revised.conditions == russian.conditions)
        let legacy = CategoryRule(conditions: [.merchantKey("яндекс еда")], categoryID: gifts, origin: .user)
        #expect(legacy.matches(ru) && !legacy.matches(en))
        #expect(!english.matches(transaction("YANDEX.EDA PLUS")))
        #expect(!english.matches(transaction("Яндекс Еда", minor: 100)))
        #expect(!english.matches(transaction("Яндекс Еда BANK")))
        let otherMCC = transaction("Яндекс Еда", mcc: 5812)
        #expect(RuleCategorizer(rules: [english] + BuiltInRules.all).suggest(for: otherMCC) == nil)
        let specific = try #require(AlwaysRule.make(for: otherMCC, categoryID: gifts, existing: []))
        #expect(!specific.matches(en))
        #expect(!specific.matches(transaction("YANDEX.EDA", mcc: 5411)))
        #expect(specific.matches(transaction("YANDEX.EDA", mcc: 5812)))
        var locked = ru
        locked.categoryLocked = true
        for rules in [[english, russian], [russian, english]] {
            let engine = RuleCategorizer(rules: rules + BuiltInRules.all)
            #expect(engine.suggest(for: en) == nil && engine.suggest(for: ru) == nil)
            let choice = try #require(AlwaysRule.make(for: ru, categoryID: gifts, existing: rules))
            #expect(!rules.contains { $0.id == choice.id })
            let updated = RuleCategorizer(rules: rules + [choice]).apply(to: [en, ru, locked])
            #expect(updated.map(\.categoryID) == [gifts, gifts, nil])
        }
    }
}
