import Categorization
import Domain
import Foundation
import Testing

extension BuiltInRulesTests {
    @Test("При конфликте общих слов уточняем по коду или оставляем выбор человеку")
    func ambiguousWord() {
        let payment = transaction("GREEN CAFE", mcc: 5812)
        let suggestion = categorizer.suggest(for: payment)
        #expect(suggestion?.categoryID == FinanceCategory.systemID(for: "cafes"))
        #expect(suggestion?.reason == .mcc)
        #expect(suggestion?.rulesVersion == BuiltInRules.version)
        #expect(key("GREEN CAFE", minor: 500, mcc: 5812) == suggestion?.categoryID)
        #expect(key("GREEN CAFE") == nil)
        #expect(key("KAFE MILA") == nil)
        #expect(key("FLASH BAR", mcc: 5812) == FinanceCategory.systemID(for: "cafes"))
        #expect(key("SNAIL BAR", mcc: 5812) == FinanceCategory.systemID(for: "cafes"))
        #expect(key("GYM TEST", mcc: 7997) == FinanceCategory.systemID(for: "sport"))
        #expect(key("CLUB TEST", mcc: 7997) == FinanceCategory.systemID(for: "entertainment"))
        #expect(key("NAIL BAR") == FinanceCategory.systemID(for: "beauty"))
        #expect(key("SHOP GREEN") == FinanceCategory.systemID(for: "groceries"))
    }

    @Test("Комиссия отделена от покупок, включая распространение ручного решения",
          arguments: ["Комиссия: WILDBERRIES", "Комиссия за WILDBERRIES", "Оплата комиссии за WILDBERRIES"])
    func feeAndPurchase(_ description: String) throws {
        let payment = transaction("WILDBERRIES")
        let fee = transaction(description)
        let manual = FinanceCategory.ID()
        let rule = try #require(AlwaysRule.make(for: payment, categoryID: manual, existing: []))
        let custom = RuleCategorizer(rules: [rule] + BuiltInRules.all)
        #expect(categorizer.suggest(for: payment)?.categoryID == FinanceCategory.systemID(for: "marketplaces"))
        #expect(custom.suggest(for: payment)?.categoryID == manual)
        #expect(custom.suggest(for: payment)?.reason == .user)
        #expect(custom.suggest(for: fee)?.categoryID == FinanceCategory.systemID(for: "fees"))
        #expect(custom.suggest(for: fee)?.reason == .bankFee)
        #expect(AlwaysRule.make(for: fee, categoryID: manual, existing: []) == nil)
        #expect(!rule.matches(fee))
        #expect(AlwaysRule.affected(by: rule, in: [fee, payment]) == [payment])
        #expect(RuleCategorizer(rules: [rule]).suggest(for: fee) == nil)
        var locked = fee
        locked.categoryLocked = true
        locked.categoryID = manual
        #expect(custom.apply(to: [locked]) == [locked])
    }

    @Test("Уточнение по MCC сильнее общего правила, конфликт не передаётся словарю")
    func scopedConflict() throws {
        let shop = transaction("EVROOPT")
        let cafe = transaction("EVROOPT", mcc: 5812)
        let gifts = FinanceCategory.systemID(for: "gifts")
        let cafes = FinanceCategory.systemID(for: "cafes")
        let general = try #require(AlwaysRule.make(for: shop, categoryID: gifts, existing: []))
        let narrow = CategoryRule(conditions: general.conditions + [.mccRange(5812...5812)], categoryID: cafes, origin: .user)
        let conflict = CategoryRule(conditions: narrow.conditions.reversed(), categoryID: gifts, origin: .user)
        for rules in [[general, narrow], [narrow, general]] {
            let engine = RuleCategorizer(rules: rules + BuiltInRules.all)
            #expect(engine.suggest(for: shop)?.categoryID == gifts)
            #expect(engine.suggest(for: cafe)?.categoryID == cafes)
            #expect(AlwaysRule.affected(by: general, in: [shop, cafe], existing: rules) == [shop])
        }
        for rules in [[general, narrow, conflict], [conflict, narrow, general], [narrow, conflict], [conflict, narrow]] {
            let engine = RuleCategorizer(rules: rules + BuiltInRules.all)
            #expect(engine.suggest(for: cafe) == nil)
            #expect(engine.apply(to: [cafe]) == [cafe])
            #expect(AlwaysRule.affected(by: general, in: [cafe], existing: rules).isEmpty)
        }
    }

    @Test("Явное уточнение по коду и названию подтверждает ответ для спортзала")
    func compatibleGym() throws {
        let sport = FinanceCategory.systemID(for: "sport")
        let gym = try #require(AlwaysRule.make(for: transaction("GYM TOPAZ"), categoryID: sport, existing: []))
        let result = RuleCategorizer(rules: [gym] + BuiltInRules.all).suggest(for: transaction("GYM TOPAZ", mcc: 7997))
        #expect(result?.ruleID == gym.id)
        #expect(result?.categoryID == sport)
    }

    @Test("Спорный MCC требует ответа, уточнение действует только для этого кода")
    func differentCodes() throws {
        let shop = transaction("BRAVO")
        let same = transaction("BRAVO", mcc: 5411)
        let cafe = transaction("BRAVO", mcc: 5812)
        let unknown = transaction("BRAVO", mcc: 9999)
        let groceries = FinanceCategory.systemID(for: "groceries")
        let gifts = FinanceCategory.systemID(for: "gifts")
        let general = try #require(AlwaysRule.make(for: shop, categoryID: groceries, existing: []))
        let exact = try #require(AlwaysRule.make(for: cafe, categoryID: gifts, existing: [general]))
        #expect(exact.id != general.id)
        #expect(AlwaysRule.affected(by: general, in: [shop, same, cafe, unknown]) == [shop, same, unknown])
        #expect(RuleCategorizer(rules: [exact]).suggest(for: shop) == nil)
        for rules in [[general, exact], [exact, general]] {
            let engine = RuleCategorizer(rules: rules + BuiltInRules.all)
            #expect(engine.suggest(for: cafe)?.categoryID == gifts)
            #expect(engine.suggest(for: transaction("Возврат BRAVO", minor: 500, mcc: 5812))?.categoryID == gifts)
            #expect(engine.suggest(for: transaction("BRAVO", mcc: 5814)) == nil)
            #expect(engine.suggest(for: same)?.categoryID == groceries)
            #expect(engine.suggest(for: shop)?.categoryID == groceries)
            #expect(AlwaysRule.make(for: cafe, categoryID: groceries, existing: rules)?.id == exact.id)
        }
    }

    @Test("Пропуск одного кода не скрывает одноимённый магазин")
    func snoozeOneCode() throws {
        let cafe = transaction("BRAVO", mcc: 5812)
        let shop = transaction("BRAVO", mcc: 5411)
        let groups = UncategorizedReview.groups([shop, cafe])
        let questions = QuickReview.monthlyQuestions(merchants: groups, channels: [])
        #expect(Set(questions.map(\.id)).count == 2)
        let key = try #require(groups.first { $0.mcc == 5812 }?.reviewKey)
        let rest = QuickReview.queue(groups, snoozedUntil: [key: .distantFuture])
        #expect(rest.flatMap(\.transactions) == [shop])
    }

    @Test("Названия банковских услуг и переводов не становятся мерчантами", arguments: [
        "Оплата услуг банка", "Оплата единого вознаграждения за октябрь", "Плата за обслуживание",
        "FEE LUNA", "PERSON TO PERSON", "Списание Р2Р", "Между счетами физических лиц",
    ])
    func bankServices(_ raw: String) {
        #expect(AlwaysRule.merchantKey(for: transaction(raw)) == nil)
    }

    @Test("Банкоматы, переводы и банковские каналы не учат общему правилу")
    func noMerchantLearning() {
        var transfer = transaction("SHOP GREEN")
        transfer.kind = .transfer
        for item in [transaction("ATMALF GM08 ALMI"), transaction("SHOP GREEN", mcc: 6011),
                     transaction("MOBILE BANK BLR, MINSK"), transfer] {
            #expect(AlwaysRule.merchantKey(for: item) == nil)
            #expect(categorizer.suggest(for: item) == nil)
        }
    }
}

extension QuickReviewTests {
    @Test("Отдельная комиссия без категории не становится переводом при разборе канала")
    func channelExcludesFee() throws {
        let payment = transaction("MOBILE BANK")
        let fee = transaction("Комиссия: MOBILE BANK")
        let groups = QuickReview.channelGroups([fee, payment])
        #expect(groups.count == 1 && groups.first?.transactions == [payment])
    }

    @Test("В анкете поиск по MCC изолирован от совпадений по бренду")
    func codeOnly() throws {
        let payment = transaction("YANDEX GO", mcc: 5411)
        let fee = transaction("Комиссия: YANDEX GO") { $0.categoryID = self.taxi }
        let group = try #require(UncategorizedReview.groups([payment]).first)
        let suggestions = QuickReview.suggestions(
            for: group, index: .init([payment, fee]), categories: [category("taxi"), category("groceries")]
        )
        #expect(suggestions.first == groceries)
    }
}
