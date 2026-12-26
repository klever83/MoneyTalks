import Categorization
import Domain
import Foundation
import Testing

extension BuiltInRulesTests {
    @Test("Вид покупки и явный возврат без MCC", arguments: [
        ("Retail BLR MINSK TRANSPORT PAYBYCARD.BY", "transport"),
        ("Retail BLR TRANSPORT PAYBYCARD.BY", "transport"),
        ("TRANSPORT PAYBYCARD.BY >g PINSK BY", "transport"),
        ("Оплата товаров и услуг Transport PayByCard", "transport"),
        ("Автомойка Север", "transport"), ("AVTOMOIKA NORD", "transport"),
        ("RBO -BISTRO SVET-", "cafes"), ("Бистро №1", "cafes"),
        ("Строймаркет Домик", "home"), ("STROIMARKET NOVA", "home"),
        ("Строительный магазин", "home")
    ])
    func specificMerchantTypes(_ raw: String, _ expected: String) {
        let category = FinanceCategory.systemID(for: expected)
        #expect(key(raw) == category)
        #expect(key("Возврат \(raw)", minor: 500) == category)
        #expect(key("Поступление от \(raw)", minor: 500) == nil)
    }

    @Test("Ложные совпадения и недостаточные признаки", arguments: [
        "TRANSPORT", "PAYBYCARD.BY", "PAYBYCARD.BY NOVA", "TRANSPORT NOVA PAYBYCARD.BY",
        "RETRANSPORT PAYBYCARD.BY", "TRANSPORT PAYBYCARDINAL", "TRANSPORT PAYBYCARD2",
        "TRANSPORT 123 PAYBYCARD", "TRANSPORT 123 PAYBYCARD.BY >g PINSK BY",
        "MOYKA", "Мойка для кухни", "АВТОМОЙКАМИ", "BISTROLOGY", "STROYMARKETPLACE",
        "Магазин", "СТРОЙ", "MOBILE BANK", "NIMBUS", "BISTRO BANK", "BISTRO.BANK", "БАНК «СТРОЙМАРКЕТ»",
        "ATMALF AVTOMOYKA", "Перевод в Бистро", "FEE AVTOMOYKA", "GREEN BISTRO", "TRANSPORT PAYBYCARD.BY BANK"
    ])
    func insufficientMerchantTypes(_ raw: String) {
        var item = transaction(raw)
        item.merchantNormalized = MerchantNormalizer.normalize(raw)
        #expect(categorizer.suggest(for: item) == nil)
    }

    @Test("MCC и комиссия важнее типа места, скрытые категории не заменяются")
    func priorityOfMerchantTypes() {
        let groceries = FinanceCategory.systemID(for: "groceries")
        let cafes = FinanceCategory.systemID(for: "cafes")
        let bistro = transaction("BISTRO", mcc: 5411)
        #expect(categorizer.suggest(for: bistro)?.categoryID == groceries)
        #expect(key("BISTRO", mcc: 9999) == cafes)
        #expect(key("TRANSPORT PAYBYCARD.BY", mcc: 5411) == groceries)
        #expect(key("PAYBYCARD.BY", mcc: 7542) == FinanceCategory.systemID(for: "transport"))
        #expect(categorizer.suggest(for: transaction("AVTOMOYKA NO FEE", mcc: 7542))?.reason == .mcc)
        #expect(key("AVTOMOYKA", mcc: 6011) == nil)
        #expect(key("Зачисление на счет AVTOMOYKA", minor: 200, mcc: 7542) == nil)
        #expect(key("Возврат AVTOMOYKA", minor: 200, mcc: 7542) == FinanceCategory.systemID(for: "transport"))
        #expect(key("Комиссия: AVTOMOYKA", mcc: 7542) == FinanceCategory.systemID(for: "fees"))
        #expect(categorizer.apply(to: [bistro], visible: [cafes]) == [bistro])
        let trip = transaction("TRANSPORT PAYBYCARD.BY")
        #expect(categorizer.apply(to: [trip], visible: [cafes]) == [trip])
    }

    @Test("Точный выбор по MCC важнее словаря, конфликт с общим выбором требует уточнения")
    func customMerchantTypes() throws {
        let gifts = FinanceCategory.systemID(for: "gifts")
        let meal = transaction("BISTRO")
        let bank = transaction("Retail BLR MINSK BISTRO BANK")
        let customMeal = try #require(AlwaysRule.make(for: meal, categoryID: gifts, existing: []))
        #expect(AlwaysRule.merchantKey(for: bank) == nil)
        #expect(RuleCategorizer(rules: [customMeal] + BuiltInRules.all).suggest(for: bank) == nil)
        let wash = transaction("AVTOMOYKA NORD")
        let coded = transaction("AVTOMOYKA NORD", mcc: 7542)
        let rule = try #require(AlwaysRule.make(for: wash, categoryID: gifts, existing: []))
        let general = RuleCategorizer(rules: [rule] + BuiltInRules.all)
        #expect(general.suggest(for: wash)?.ruleID == rule.id)
        #expect(general.suggest(for: coded) == nil)
        let exact = try #require(AlwaysRule.make(for: coded, categoryID: gifts, existing: [rule]))
        let custom = RuleCategorizer(rules: [rule, exact] + BuiltInRules.all)
        #expect(custom.suggest(for: coded)?.ruleID == exact.id)
        #expect(custom.suggest(for: transaction("Комиссия: AVTOMOYKA NORD", mcc: 7542))?.reason == .bankFee)
    }

    @Test("Канал без получателя не объединяет платежи и возвраты в «всегда так»")
    func channelWithoutMerchantType() {
        let old = CategoryRule(conditions: [.merchantKey("paybycard"), .merchantSide(.expense)],
                               categoryID: FinanceCategory.systemID(for: "travel"), origin: .user)
        let engine = RuleCategorizer(rules: [old] + BuiltInRules.all)
        for item in [transaction("PAYBYCARD.BY g MINSK"), transaction("PAY BYCARD.BY"),
                     transaction("REFUND: PAYBYCARD.BY", minor: 100)] {
            #expect(AlwaysRule.merchantKey(for: item) == nil)
            #expect(engine.suggest(for: item) == nil)
        }
        #expect(AlwaysRule.merchantKey(for: transaction("LUNA PAYBYCARD.BY")) == "luna paybycard")
        #expect(AlwaysRule.merchantKey(for: transaction("Retail BLR TRANSPORT PAYBYCARD.BY")) == "transport paybycard")
    }

    @Test("Старый ответ сохраняет сторону и область действия, уточнение MCC важнее")
    func legacyMerchantType() throws {
        let raw = "Retail BLR TRANSPORT PAYBYCARD.BY"
        let legacy = MerchantNormalizer.key(raw)
        #expect(legacy == "paybycard")
        let gifts = FinanceCategory.systemID(for: "gifts")
        let old = CategoryRule(conditions: [.merchantKey(legacy), .merchantSide(.expense)],
                               categoryID: gifts, origin: .user)
        let engine = RuleCategorizer(rules: [old] + BuiltInRules.all)
        let trip = transaction(raw)
        let refund = transaction("REFUND: \(raw)", minor: 100)
        let coded = transaction(raw, mcc: 4111)
        #expect(engine.suggest(for: refund)?.ruleID == old.id)
        #expect(engine.suggest(for: coded) == nil)
        #expect(engine.suggest(for: transaction(raw, minor: 100)) == nil)
        let unknown = transaction("Retail BLR NOVA PAYBYCARD.BY")
        #expect(MerchantNormalizer.key(unknown.merchantRaw) == legacy)
        #expect(AlwaysRule.affected(by: old, in: [trip, refund, coded, unknown]) == [trip, refund])
        let exact = try #require(AlwaysRule.make(for: coded, categoryID: gifts, existing: [old]))
        #expect(RuleCategorizer(rules: [old, exact] + BuiltInRules.all).suggest(for: coded)?.ruleID == exact.id)
    }

    @Test("Банк и город не становятся получателем даже у правила без стороны", arguments: [
        "TRANSPORT PAYBYCARD.BY BANK", "Retail BLR TRANSPORT PAYBYCARD.BY BANK",
        "PAYBYCARD.BY >g PINSK BY", "PAYBYCARD.BY г. ПИНСК BY", "Retail BLR PAYBYCARD.BY >g PINSK BY",
        "PAYBYCARD.BY >g.PINSK BY", "PAYBYCARD.BY г.ПИНСК BY",
        "PAY \nBYCARD.BY >g PINSK BY", "PAY  BYCARD.BY"
    ])
    func unsafeMerchantTypeKeys(_ raw: String) {
        let item = transaction(raw)
        let legacy = CategoryRule(conditions: [.merchantKey(MerchantNormalizer.key(raw))],
                                  categoryID: FinanceCategory.systemID(for: "travel"), origin: .user)
        #expect(AlwaysRule.merchantKey(for: item) == nil)
        #expect(!legacy.matches(item))
        #expect(RuleCategorizer(rules: [legacy] + BuiltInRules.all).suggest(for: item) == nil)
    }

    @Test("Город после канала не меняет ключ явно названного получателя")
    func namedMerchantTypeWithPlace() {
        for raw in ["LUNA PAYBYCARD.BY >g PINSK BY", "Retail BLR TRANSPORT PAYBYCARD.BY >g PINSK BY"] {
            #expect(AlwaysRule.merchantKey(for: transaction(raw)) == MerchantNormalizer.key(raw))
        }
    }
}

extension CategoryBackfillTests {
    @Test("Повторная раскладка сохраняет ручную категорию, снятие категории и переводы")
    func backfillMerchantTypes() async throws {
        let trip = transaction("TRANSPORT PAYBYCARD.BY")
        let protected = [
            transaction("TRANSPORT PAYBYCARD.BY") {
                $0.categoryID = FinanceCategory.systemID(for: "travel")
                $0.categoryLocked = true
            },
            transaction("Бистро") { $0.categoryLocked = true },
            transaction("AVTOMOYKA") { $0.kind = .transfer },
            transaction("STROYMARKET") { $0.categoryID = FinanceCategory.systemID(for: "gifts") },
            transaction("PAYBYCARD.BY")
        ]
        let store = Store([trip] + protected)
        let engine = RuleBasedTransactionCategorizer(repository: NoRules())
        #expect(try await CategoryBackfill.run(transactions: store, categorizer: engine) == 1)
        #expect(try await CategoryBackfill.run(transactions: store, categorizer: engine) == 0)
        #expect(store.stored[0].categoryID == FinanceCategory.systemID(for: "transport"))
        #expect(store.stored[0].categoryEvidence?.rulesVersion == BuiltInRules.version)
        #expect(Array(store.stored.dropFirst()) == protected)
    }
}
