import Categorization
import Domain
import Foundation
import Testing

extension QuickReviewTests {
    @Test("Страна и город после заголовка не превращают два платежа через INTERNET в одного продавца",
          arguments: [false, true])
    func channelAfterPlace(reverse: Bool) throws {
        let one = transaction("BANK CARD PAYMENT KAZ ALMATY INTERNET 123", account: reverse ? otherBank : card)
        let two = transaction("BANK CARD PAYMENT KAZ ALMATY INTERNET 456", account: reverse ? card : otherBank)
        let rows = [one, two]
        let old = CategoryRule(conditions: [.merchantKey("kaz almaty internet")], categoryID: groceries, origin: .user)
        #expect(rows.allSatisfy { AlwaysRule.merchantKey(for: $0) == nil })
        #expect(AlwaysRule.make(for: one, categoryID: groceries, existing: []) == nil)
        #expect(!old.matches(two))
        #expect(RuleCategorizer(rules: [old]).apply(to: rows) == rows)
        #expect(AlwaysRule.affected(by: old, in: rows).isEmpty)
        let groups = UncategorizedReview.groups(rows, rules: [old])
        #expect(groups.count == 2 && groups.allSatisfy { !$0.canCreateRule && $0.conflict == nil })
        let channel = try #require(QuickReview.channelGroups(rows).first)
        #expect(channel.id == "internet" && Set(channel.transactions) == Set(rows))
        let selected = try #require(channel.selecting([one.id]))
        let answer = QuickReview.assign(selected, to: groceries)
        #expect(answer.count == 1 && answer.first?.categoryLocked == true)
        #expect(QuickReview.channelGroups(answer + [two]).first?.transactions == [two])
    }

    @Test("Служебное описание БСБ не усиливает исчезнувшее имя, канал или слабый остаток", arguments: [
        "BLR MINSK MOBILE BANK 123", "BLR MINSK LUNA BANK", "BLR, MINSK БАНК LUNA",
        "BLR MINSK INTERNET BANK 456", "MOBILE BANK 123", "Оплата через МОБИЛЬНЫЙ БАНК",
        "SMS BANK 321", "SHOP BANK", "LUN BANK",
    ])
    func bsbChannelSuffix(suffix: String) {
        let prefix = MerchantNormalizer.bsbDescription
        let first = transaction("\(prefix) \(suffix)")
        let second = transaction("\(prefix) BLR MINSK MOBILE BANK 456", account: otherBank)
        let items = [first, second]
        #expect(items.allSatisfy { AlwaysRule.merchantKey(for: $0) == nil })
        #expect(AlwaysRule.make(for: first, categoryID: groceries, existing: []) == nil)
        let badKey = MerchantNormalizer.key(prefix) + " bank"
        let old = CategoryRule(conditions: [.merchantKey(badKey)], categoryID: groceries, origin: .user)
        #expect(RuleCategorizer(rules: [old]).apply(to: items) == items)
        #expect(AlwaysRule.affected(by: old, in: items).isEmpty)
        let groups = UncategorizedReview.groups(items, rules: [old])
        #expect(groups.count == 2 && groups.allSatisfy { !$0.canCreateRule })
        #expect(QuickReview.queue(groups).isEmpty)
    }

    @Test("За заголовком БСБ сохраняется самостоятельное имя магазина или банковского сервиса")
    func bsbExplicitMerchant() throws {
        let prefix = MerchantNormalizer.bsbDescription
        let store = transaction("\(prefix) МАГАЗИН РОМАШКА")
        let bank = transaction("\(prefix) РОМАШКА BANK", account: otherBank)
        let rule = try #require(AlwaysRule.make(for: store, categoryID: groceries, existing: []))
        #expect(AlwaysRule.merchantKey(for: bank) != nil)
        #expect(!rule.matches(bank))
        #expect(QuickReview.channelGroups([store, bank]).isEmpty)
    }

    @Test("Пометка возврата и место не превращают карточный платёж в банковский сервис", arguments: [
        "Retail BLR MINSK REFUND BANK CARD PAYMENT", "REFUND Retail BLR MINSK BANK CARD PAYMENT",
        "Retail BLR MINSK Возврат покупки BANK CARD PAYMENT", "Возврат товара Retail BLR MINSK BANK CARD PAYMENT",
        "Retail BLR MINSK REFUND: PAYMENT BY BANK CARD", "Retail BLR MINSK Возврат покупки Оплата банковской картой",
        "Retail KAZ ALMATY REFUND BANK CARD PAYMENT", "Retail GEO TBILISI REFUND BANK CARD PAYMENT",
        "Возврат покупки Retail KAZ ALMATY BANK CARD PAYMENT", "Retail POL,WARSZAWA Возврат товара Оплата картой",
        "Retail GEO TBILISI REFUND BANK CARDPAYMENT", "Возврат покупки Оплатакартой KAZ ALMATY",
    ])
    func refundAfterPlace(prefix: String) throws {
        for (one, two) in [(card, otherBank), (otherBank, card)] {
            let store = transaction("LUNA", account: one)
            let bank = transaction("LUNA BANK", account: one)
            let refund = transaction("\(prefix) LUNA", minor: 500, account: two)
            let service = transaction("\(prefix) LUNA BANK", minor: 500, account: two)
            let bankRule = try #require(AlwaysRule.make(for: bank, categoryID: taxi, existing: []))
            let shopRule = try #require(AlwaysRule.make(for: store, categoryID: groceries, existing: []))
            #expect(AlwaysRule.merchantKey(for: refund) == "luna")
            #expect(AlwaysRule.merchantKey(for: service) == "luna bank")
            #expect(!bankRule.matches(refund) && !shopRule.matches(service))
            #expect(RuleCategorizer(rules: [bankRule]).apply(to: [refund]) == [refund])
            #expect(AlwaysRule.affected(by: bankRule, in: [refund]).isEmpty)
            let result = RuleCategorizer(rules: [bankRule, shopRule]).apply(to: [refund, service])
            #expect(result.map(\.categoryID) == [groceries, taxi])
            #expect(result[0].merchantRaw == refund.merchantRaw)
            #expect(UncategorizedReview.groups([store, bank, refund, service]).map(\.transactions.count) == [2, 2])
        }
    }

    @Test("Служебное описание карты не превращает покупку LUNA в банковскую услугу", arguments: [
        "BANK CARD PAYMENT LUNA", "Bank-card payment: LUNA 15", "PAYMENT BY BANK CARD LUNA",
        "Оплата банковской картой LUNA", "ОПЛАТА КАРТОЙ: LUNA", "Оплата по банковской карте LUNA",
        "Безналичная оплата банковской картой LUNA", "Retail BLR MINSK BANK CARD PAYMENT LUNA",
        "Retail KAZ ALMATY BANK CARD PAYMENT LUNA", "Retail GEO TBILISI BANK CARD PAYMENT LUNA",
        "Retail GBR Hornchurch PAYMENT BY BANK CARD LUNA", "Retail POL,WARSZAWA Bank-card payment: LUNA",
        "BANK CARDPAYMENT LUNA", "Оплатакартой KAZ ALMATY LUNA", "Retail GEO TBILISI CARDPAYMENT LUNA",
    ])
    func cardPaymentPrefix(raw: String) throws {
        for (first, second) in [(card, otherBank), (otherBank, card)] {
            let shop = transaction(raw, account: first) { $0.fingerprint = "stable" }
            let plain = transaction("LUNA", account: second)
            let bank = transaction("LUNA BANK", account: second)
            let bankRule = try #require(AlwaysRule.make(for: bank, categoryID: taxi, existing: []))
            let shopRule = try #require(AlwaysRule.make(for: shop, categoryID: cafes, existing: [bankRule]))
            #expect(AlwaysRule.merchantKey(for: shop) == "luna")
            #expect(!bankRule.matches(shop) && !shopRule.matches(bank))
            #expect(AlwaysRule.affected(by: bankRule, in: [shop, plain]).isEmpty)
            #expect(RuleCategorizer(rules: [bankRule]).apply(to: [shop]) == [shop])
            #expect(UncategorizedReview.groups([shop, plain, bank]).count == 2)
            for rules in [[bankRule, shopRule], [shopRule, bankRule]] {
                let engine = RuleCategorizer(rules: rules + BuiltInRules.all)
                let result = engine.apply(to: [bank, shop, plain])
                #expect(result.map(\.categoryID) == [taxi, cafes, cafes])
                #expect(result[1].merchantRaw == raw && result[1].fingerprint == "stable")
            }
            let old = CategoryRule(conditions: [.merchantKey("luna")], categoryID: groceries, origin: .user)
            #expect(old.matches(shop) && !old.matches(bank))
            #expect(RuleCategorizer(rules: [old]).suggest(for: shop)?.ruleID == old.id)
        }
    }

    @Test("Ключ строится по имени за заголовком при любом разбиении слов", arguments: [
        "Оплатакартой KAZ ALMATY", "BANK CARDPAYMENT", "BANKCARD PAYMENT",
        "Retail GEO TBILISI CARDPAYMENT", "Оп лата кар той POL WARSZAWA", "PaymentByBankCard",
    ])
    func joinedHeaderMerchants(_ prefix: String) throws {
        for (one, two) in [(card, otherBank), (otherBank, card)] {
            let shop = transaction(prefix + " LUNA", account: one)
            let other = transaction(prefix + " NOVA", account: two)
            let bank = transaction(prefix + " LUNA BANK", account: two)
            let rule = try #require(AlwaysRule.make(for: shop, categoryID: groceries, existing: []))
            let service = try #require(AlwaysRule.make(for: bank, categoryID: taxi, existing: []))
            #expect(AlwaysRule.merchantKey(for: shop) == "luna")
            #expect(AlwaysRule.merchantKey(for: other) == "nova")
            #expect(AlwaysRule.merchantKey(for: bank) == "luna bank")
            #expect(!rule.matches(other) && !rule.matches(bank) && !service.matches(shop))
            let result = RuleCategorizer(rules: [rule, service]).apply(to: [shop, other, bank])
            #expect(result.map(\.categoryID) == [groceries, nil, taxi])
            #expect(UncategorizedReview.groups([shop, other, bank]).count == 3)
        }
    }

    @Test("Без границы между заголовком и именем спорный ключ не даёт общего правила", arguments: [
        ("BANK CARDPAYMENTLUNA", "BANK CARDPAYMENTLUNA BANK"),
        ("BANK CARDPAYMENT1 LUNA", "BANK CARDPAYMENT1 LUNA BANK"),
        ("BANKCARDPAYMENT1 KAZ ALMATY LUNA", "BANKCARDPAYMENT1 KAZ ALMATY NOVA"),
        ("Оплатакартой123 GEO TBILISI NOVA", "Оплатакартой123 GEO TBILISI LUNA"),
    ])
    func joinedHeaderCollision(left: String, right: String) {
        let first = transaction(left)
        let second = transaction(right, account: otherBank)
        let key = AlwaysRule.merchantKey(for: first)
        #expect(key == nil || key != AlwaysRule.merchantKey(for: second))
        if let rule = AlwaysRule.make(for: first, categoryID: groceries, existing: []) {
            #expect(!rule.matches(second))
            #expect(RuleCategorizer(rules: [rule]).suggest(for: second) == nil)
        }
    }

    @Test("Часть самостоятельного слова и заголовок внутри имени не отрезаются",
          arguments: ["CARDPAYMENTS LUNA", "CARDPAYMENTS PAYBYCARD.BY", "LUNA BANKCARDPAYMENT NOVA"])
    func paymentInsideName(_ raw: String) {
        let item = transaction(raw)
        let key = AlwaysRule.merchantKey(for: item)
        #expect(key == MerchantNormalizer.key(raw))
    }

    @Test("Слабое правило продавца требует выбора независимо от заголовка", arguments: [
        "CAFE", "CARD PAYMENT CAFE", "CARDPAYMENT CAFE", "Оплатакартой KAZ ALMATY CAFE",
    ])
    func weakRuleAfterHeader(_ raw: String) throws {
        let item = transaction(raw)
        let gifts = FinanceCategory.systemID(for: "gifts")
        let old = CategoryRule(conditions: [.merchantKey("cafe")], categoryID: gifts, origin: .user)
        let engine = RuleCategorizer(rules: [old] + BuiltInRules.all)
        #expect(engine.suggest(for: item) == nil)
        #expect(!old.matches(item) && AlwaysRule.merchantKey(for: item) == nil)
        let group = try #require(UncategorizedReview.groups([item], rules: [old]).first)
        #expect(group.conflict?.reason == .weakKey && !group.canCreateRule)
    }

    @Test("Значимый BANK в имени сохраняется независимо от положения и языка", arguments: [
        "BANK NOVA", "NOVA BANK", "БАНК NOVA", "NOVA БАНК", "BANK CARD PAYMENT NOVA BANK",
        "BANK CARD PAYMENT BANK NOVA", "Оплата картой БАНК NOVA", "NOVA BANK CARD PAYMENT",
        "BANK PAYMENT NOVA", "PAYMENT BY BANK CARD NOVA BANK", "CARD PAYMENT BANK NOVA",
        "Retail KAZ ALMATY NOVA BANK CARD PAYMENT", "Retail GEO TBILISI BANK CARD PAYMENT NOVA BANK",
    ])
    func preserveBankInMerchant(raw: String) throws {
        let shop = transaction("NOVA")
        let bank = transaction(raw, account: otherBank)
        let rule = try #require(AlwaysRule.make(for: shop, categoryID: cafes, existing: []))
        let service = try #require(AlwaysRule.make(for: bank, categoryID: taxi, existing: [rule]))
        #expect(!rule.matches(bank) && !service.matches(shop))
        #expect(!CategoryRule.Condition.merchantWord("NOVA").matches(bank))
        #expect(RuleCategorizer(rules: [rule]).suggest(for: bank) == nil)
    }

    @Test("Префикс покупки не маскирует канал и сам не даёт правила",
          arguments: ["MOBILE BANK", "INTERNET BANK", "МОБИЛЬНЫЙ БАНК", "SMS BANK", "INTERNET"])
    func paymentPrefixChannel(channel: String) {
        let old = CategoryRule(conditions: [.merchantContains(channel)], categoryID: groceries, origin: .user)
        for prefix in ["BANK CARD PAYMENT", "Оплата банковской картой"] {
            let item = transaction("\(prefix) \(channel) 123")
            #expect(AlwaysRule.make(for: item, categoryID: cafes, existing: []) == nil)
            #expect(RuleCategorizer(rules: [old]).suggest(for: item) == nil)
            #expect(QuickReview.channelGroups([item]).first?.transactions == [item])
            #expect(UncategorizedReview.groups([item], rules: [old]).first?.conflict == nil)
        }
    }

    @Test("Заголовок не входит в имя и не скрывает признаки обрезанного названия")
    func incompleteCardPayment() {
        let old = CategoryRule(conditions: [.merchantContains("BANK")], categoryID: groceries, origin: .user)
        #expect(!old.matches(transaction("BANK CARD PAYMENT LUNA")))
        let rule = CategoryRule(conditions: [.merchantKey("luna")], categoryID: groceries, origin: .user)
        for raw in ["BANK CARD PAYMENT 123", "BANK CARD PAYMENT …LUNA", "Оплата картой: ...LUNA", "CARD PAYMENT LUNA…"] {
            let item = transaction(raw)
            #expect(AlwaysRule.merchantKey(for: item) == nil)
            #expect(RuleCategorizer(rules: [rule]).suggest(for: item) == nil)
        }
    }

    @Test("Без продавца после заголовка город остается местом операции", arguments: [
        "Retail KAZ ALMATY BANK CARD PAYMENT 123", "Retail GEO TBILISI BANK CARD PAYMENT",
        "Retail KAZ,ALMATY BANK CARD PAYMENT SHOP", "Retail POL WARSZAWA BANK CARD PAYMENT MOBILE BANK 123",
    ])
    func placeIsNotMerchant(raw: String) {
        let item = transaction(raw)
        #expect(AlwaysRule.merchantKey(for: item) == nil)
        #expect(UncategorizedReview.groups([item]).first?.canCreateRule == false)
    }

    @Test("Слабый ключ возврата не выбирает категорию даже при совпадении нескольких правил и MCC",
          arguments: [("Возврат покупки", "покупки"), ("REFUND", "refund")])
    func ambiguousRefundRules(marker: String, key: String) throws {
        let item = transaction("\(marker) Retail KAZ ALMATY LUNA", minor: 500, mcc: 5812)
        let condition = CategoryRule.Condition.merchantKey(key)
        let rules = [groceries, taxi].map { CategoryRule(conditions: [condition], categoryID: $0, origin: .user) }
        #expect(!condition.matches(item) && rules.allSatisfy { !$0.matches(item) })
        let scoped = CategoryRule(conditions: [condition, .mccRange(5812...5812)], categoryID: taxi, origin: .user)
        for candidates in [rules, Array(rules.reversed()), [scoped]] {
            let engine = RuleCategorizer(rules: candidates + BuiltInRules.all)
            #expect(engine.suggest(for: item) == nil)
            let group = try #require(UncategorizedReview.groups([item], rules: candidates).first)
            #expect(group.conflict?.reason == .weakKey && group.conflict?.categories.isEmpty == true)
            #expect(group.merchantKey == "luna")
        }
    }

    @Test("Проведённое зачисление с подтверждённым MCC не теряется среди кандидатов на возврат",
          arguments: [500, 1500] as [Int64])
    func confirmedCredit(amount: Int64) throws {
        let batch = UUID()
        let salary = FinanceCategory.systemID(for: "salary")
        let debit = transaction("LUNA") {
            $0.importBatchID = batch
            $0.bookedAt.addTimeInterval(-60)
        }
        let credit = transaction("LUNA", minor: amount) {
            $0.importBatchID = batch
            $0.categoryID = salary
            $0.categoryLocked = true
            $0.retainHoldMCC(5812)
        }
        let target = transaction("LUNA", minor: amount, account: otherBank)
        let rule = CategoryRule(conditions: [.merchantKey("luna"), .merchantSide(.income)],
                                categoryID: salary, origin: .user)
        for items in [[debit, credit, target], [target, credit, debit]] {
            let group = try #require(UncategorizedReview.groups(items, rules: [rule]).first { !$0.isExpense })
            #expect(group.conflict?.reason == .mcc && group.conflict?.conflictingMCC == 5812)
            #expect(RuleCategorizer(rules: [rule]).apply(to: items) == items)
            #expect(AlwaysRule.affected(by: rule, in: items).isEmpty)
        }
    }

    @Test("Отдельная комиссия определяется по пометке до названия банка", arguments: [
        "Комиссия: БАНК NOVA", "комиссия : BANK NOVA", "Комиссия: NOVA BANK",
        "Комиссия за БАНК NOVA", "Оплата комиссии за BANK NOVA", "Комиссия: MOBILE BANK",
        "Комиссия: BANK CARD PAYMENT WILDBERRIES", "Fee: BANK NOVA", "Commission: NOVA BANK",
        "Commission: INTERNET BANK", "Fee: МОБИЛЬНЫЙ БАНК", "Оплата   комиссии за SMS BANK",
        "BANK CARD PAYMENT Комиссия: MOBILE BANK", "Оплата картой Fee: INTERNET BANK",
        "Retail KAZ ALMATY Commission: SMS BANK", "Комиссия: BANK CARD PAYMENT KAZ ALMATY INTERNET 123",
        "Оплата комиссии: KAZ ALMATY INTERNET 123", "Оплата комиссии за — GEO TBILISI SMS 123",
        "BANKCARDPAYMENT Commission: SMS 123", "BANK CARDPAYMENT Fee: INTERNET 123 BLR MINSK",
        "Оплатакартой KAZ ALMATY Комиссия: SMS 123", "Retail GEO TBILISI CARDPAYMENT Commission: SMS 123",
    ])
    func feeBeforeBank(raw: String) throws {
        let fee = transaction(raw, mcc: 5812)
        let fees = FinanceCategory.systemID(for: "fees")
        let old = CategoryRule(conditions: [.merchantContains("NOVA")], categoryID: taxi, origin: .user)
        let bank = try #require(AlwaysRule.make(for: transaction("БАНК NOVA"), categoryID: groceries, existing: []))
        let engine = RuleCategorizer(rules: [old, bank] + BuiltInRules.all)
        let decision = engine.suggest(for: fee)
        #expect(decision?.categoryID == fees && decision?.reason == .bankFee)
        #expect(AlwaysRule.merchantKey(for: fee) == nil && QuickReview.channelGroups([fee]).isEmpty)
        #expect(UncategorizedReview.groups([fee], rules: [old, bank]).first?.conflict == nil)
        #expect(RuleCategorizer(rules: [old, bank]).suggest(for: fee) == nil)
        #expect(engine.apply(to: [fee], visible: [groceries, taxi, cafes]) == [fee])
        #expect(engine.suggest(for: transaction(raw, minor: 100))?.categoryID != fees)
        #expect(engine.suggest(for: transaction("NO FEE BANK NOVA"))?.categoryID != fees)
    }

    @Test("Банковская услуга и магазин различаются для любого продавца и обоих направлений", arguments: [
        ("I.-SHOP -WILDBERRIES.BY-", "WILDBERRIES BANK", "WILDBERRIES"),
        ("ЕВРООПТ", "EVROOPT-BANK", "EVROOPT"),
        ("LUNA", "Retail BLR MINSK LUNA BANK 12", "LUNA"),
        ("NOVA", "БАНК NOVA", "NOVA"),
    ])
    func bankAndMerchant(shopName: String, bankName: String, brand: String) throws {
        let shop = transaction(shopName)
        let bank = transaction(bankName, account: otherBank)
        let retail = try #require(AlwaysRule.make(for: shop, categoryID: groceries, existing: []))
        let service = try #require(AlwaysRule.make(for: bank, categoryID: taxi, existing: [retail]))
        #expect(!retail.matches(bank) && !service.matches(shop))
        #expect(!CategoryRule.Condition.merchantContains(brand).matches(bank))
        #expect(!CategoryRule.Condition.merchantWord(brand).matches(bank))
        var renamed = bank
        renamed.merchantNormalized = brand
        #expect(!CategoryRule.Condition.merchantEquals(brand).matches(renamed))
        #expect(!retail.matches(renamed))
        #expect(RuleCategorizer(rules: [retail] + BuiltInRules.all).suggest(for: bank) == nil)
        #expect(UncategorizedReview.groups([shop, bank]).count == 2)
        let engine = RuleCategorizer(rules: [retail, service] + BuiltInRules.all)
        #expect(engine.suggest(for: transaction(bankName))?.ruleID == service.id)
        #expect(engine.suggest(for: transaction(brand, account: otherBank))?.ruleID == retail.id)
        #expect(AlwaysRule.affected(by: retail, in: [bank]).isEmpty)
        // История банка ограничивает старый общий ключ, но не новое правило магазина.
        let historical = transaction(bankName) { $0.categoryID = taxi }
        let next = transaction(brand, account: otherBank)
        #expect(engine.apply(to: [historical, next]).last?.categoryEvidence?.ruleID == retail.id)
    }

    @Test("Канал внутри описания не учит правилу по вводным словам", arguments: [
        "INTERNET BANK", "МОБИЛЬНЫЙ БАНК", "ИНТЕРНЕТ-БАНКИНГ", "InternetBanking", "SMS_BANK",
    ])
    func paymentChannelWithPrefix(channel: String) throws {
        let first = transaction("Оплата через \(channel) 123")
        let next = transaction("Оплата через \(channel) 456", account: otherBank)
        let oldKey = MerchantNormalizer.key(first.merchantRaw)
        #expect(AlwaysRule.make(for: first, categoryID: cafes, existing: []) == nil)
        let items = [first, next]
        for condition in [CategoryRule.Condition.merchantKey(oldKey), .merchantContains("через")] {
            let old = CategoryRule(conditions: [condition], categoryID: cafes, origin: .user)
            #expect(RuleCategorizer(rules: [old] + BuiltInRules.all).apply(to: items) == items)
            #expect(AlwaysRule.affected(by: old, in: items).isEmpty)
            let groups = UncategorizedReview.groups(items, rules: [old])
            #expect(groups.count == 2 && groups.allSatisfy { !$0.canCreateRule })
            #expect(QuickReview.queue(groups).isEmpty)
        }
        let group = try #require(QuickReview.channelGroups(items).first)
        #expect(Set(group.transactions) == Set(items))
        let selected = try #require(group.selecting([first.id]))
        let saved = QuickReview.assign(selected, to: groceries)
        #expect(saved.count == 1 && saved.first?.categoryLocked == true)
        #expect(QuickReview.channelGroups(saved + [next]).first?.transactions == [next])
    }

    @Test("Признак банка и вводные слова сами по себе не усиливают слабый ключ",
          arguments: ["AB BANK", "SHOP BANK", "Оплата через BANK", "ИНТЕРНЕТ МАГАЗИН БАНК"])
    func weakService(raw: String) {
        #expect(AlwaysRule.merchantKey(for: transaction(raw)) == nil)
    }

    @Test("Правило v4 для неизменившегося продавца сохраняет варианты имени и контекст")
    func previousConfirmedMerchant() throws {
        let source = transaction("ЕВРООПТ", mcc: 5411)
        let target = transaction("EVROOPT", account: otherBank)
        var old = try #require(AlwaysRule.make(for: source, categoryID: groceries, existing: []))
        old.confirmation = .init(keyVersion: 4, contexts: [.init(source)])
        let result = RuleCategorizer(rules: [old]).apply(to: [source, target])
        #expect(result.allSatisfy { $0.categoryID == groceries && $0.categoryEvidence?.merchantKeyVersion == 4 })
        #expect(result.allSatisfy { $0.categoryEvidence?.ruleID == old.id })
    }

    @Test("Правило магазина OZON и банковский сервис не пересекаются в обе стороны",
          arguments: ["OZON BANK", "Retail BLR MINSK Ozon-Bank 15", "ОЗОН БАНК", "OZON_BANK"])
    func separateOzonServices(bankName: String) throws {
        let shop = transaction("OMBSHOP OZON")
        let bank = transaction(bankName, account: otherBank)
        let shopRule = try #require(AlwaysRule.make(for: shop, categoryID: groceries, existing: []))
        let old = CategoryRule(conditions: [.merchantKey("ozon")], categoryID: groceries, origin: .user)
        let engine = RuleCategorizer(rules: [old, shopRule] + BuiltInRules.all)
        #expect(engine.suggest(for: transaction("OZON", account: otherBank))?.categoryID == groceries)
        #expect(!shopRule.matches(bank) && !old.matches(bank))
        for condition in [CategoryRule.Condition.merchantWord("OZON"), .merchantContains("ozon"), .merchantWord("ОЗОН")] {
            #expect(!condition.matches(bank))
        }
        #expect(engine.suggest(for: bank) == nil)
        #expect(AlwaysRule.affected(by: shopRule, in: [bank]).isEmpty)
        #expect(UncategorizedReview.groups([shop, bank]).count == 2)
        let bankRule = try #require(AlwaysRule.make(for: bank, categoryID: taxi, existing: [shopRule]))
        let both = RuleCategorizer(rules: [shopRule, bankRule])
        #expect(both.suggest(for: transaction(bankName))?.ruleID == bankRule.id)
        #expect(both.suggest(for: transaction("OZON", account: otherBank))?.ruleID == shopRule.id)
    }

    @Test("Вводные слова и номера платежей не превращают MOBILE BANK в продавца",
          arguments: ["Оплата через MOBILE BANK", "Платеж через mobile-bank", "Оплата через MobileBank", "Оплата_через_MOBILE_BANK"])
    func embeddedChannel(prefix: String) throws {
        let first = transaction("\(prefix) 123")
        let second = transaction("\(prefix) 456", account: otherBank)
        #expect(AlwaysRule.make(for: first, categoryID: cafes, existing: []) == nil)
        let key = MerchantNormalizer.key(first.merchantRaw)
        for condition in [CategoryRule.Condition.merchantKey(key), .merchantContains("MOBILE")] {
            let old = CategoryRule(conditions: [condition], categoryID: cafes, origin: .user)
            #expect(RuleCategorizer(rules: [old] + BuiltInRules.all).suggest(for: second) == nil)
            #expect(AlwaysRule.affected(by: old, in: [first, second]).isEmpty)
        }
        let groups = UncategorizedReview.groups([first, second])
        #expect(groups.count == 2 && groups.allSatisfy { !$0.canCreateRule })
        #expect(QuickReview.queue(groups).isEmpty)
        let channel = try #require(QuickReview.channelGroups([first, second]).first)
        #expect(channel.transactions.count == 2)
        let selected = try #require(channel.selecting([first.id]))
        let answer = QuickReview.assign(selected, to: groceries)
        #expect(answer.count == 1 && answer.first?.id == first.id && answer.first?.categoryLocked == true)
        #expect(QuickReview.channelGroups(answer + [second]).first?.transactions == [second])
    }

    @Test("Ответ для счёта и MCC разрешает спор даже с длинным старым ключом", arguments: [0, 1])
    func resolveLegacyAlias(priority: Int) throws {
        let gifts = FinanceCategory.systemID(for: "gifts")
        let old = CategoryRule(conditions: [.merchantKey("ombshop ozon"), .merchantSide(.expense)],
                               categoryID: gifts, priority: priority, origin: .user)
        let item = transaction("OMBSHOP OZON", account: otherBank, mcc: 5812)
        let group = try #require(UncategorizedReview.groups([item], rules: [old]).first)
        #expect(group.conflict?.reason == .mcc)
        let answer = UncategorizedReview.assign(group, to: cafes, always: true, rules: [old])
        let new = try #require(answer.rule)
        #expect(new.id != old.id && new.conditions.contains(.merchantKey("ozon")))
        for rules in [[old, new], [new, old]] {
            let engine = RuleCategorizer(rules: rules + BuiltInRules.all)
            for name in ["OMBSHOP OZON", "OZON"] {
                let next = transaction(name, account: otherBank, mcc: 5812)
                #expect(engine.suggest(for: next)?.ruleID == new.id)
                #expect(engine.apply(to: answer.updated + [next]).last?.categoryID == cafes)
            }
            #expect(engine.suggest(for: transaction("OMBSHOP OZON", mcc: 5812)) == nil)
        }
    }

    @Test("Пропуск MCC у возврата не разбивает другие доходы, даже если на возврате вручную выбрали зарплату",
          arguments: [nil, 5812, 9998] as [Int?], [false, true])
    func refundWithoutIncomeCode(code: Int?, fromHold: Bool) throws {
        let salary = FinanceCategory.systemID(for: "salary")
        let kinds: [FinanceCategory.ID: FinanceCategory.Kind] = [salary: .income]
        var refund = transaction("REFUND LUNA", minor: 500, mcc: code) {
            $0.categoryID = salary
            $0.categoryLocked = true
        }
        if fromHold {
            refund.merchantRaw = "LUNA"
            refund.retainHoldMCC(code, merchantRaw: "REFUND LUNA")
        }
        let first = transaction("LUNA", minor: 800, mcc: 9999)
        let second = transaction("LUNA", minor: 900, account: otherBank, mcc: 9999)
        for items in [[refund, first, second], [second, first, refund]] {
            let index = QuickReview.SuggestionIndex(items, categoryKinds: kinds)
            let groups = UncategorizedReview.groups(items, index: index)
            try #require(groups.count == 1)
            #expect(groups[0].conflict == nil && !groups[0].isExpense)
            #expect(Set(groups[0].transactions.map(\.id)) == [first.id, second.id])
        }
    }

    @Test("Разные неизвестные MCC требуют отдельных ответов, одинаковые совместимы")
    func separateUnknownCodes() throws {
        let first = transaction("LUNA", mcc: 9999)
        for code in [9998, nil, 5812] as [Int?] {
            let second = transaction("LUNA", mcc: code)
            let groups = UncategorizedReview.groups([first, second])
            #expect(groups.count == 2 && groups.allSatisfy { $0.conflict?.reason == .mcc })
            let single = try #require(groups.first { $0.transactions == [first] })
            let answer = UncategorizedReview.assign(single, to: cafes, always: true, rules: [])
            let rule = try #require(answer.rule)
            #expect(rule.confirmation?.contexts == [CategoryRule.Context(first)])
            #expect(RuleCategorizer(rules: [rule]).suggest(for: second) == nil)
        }
        let same = transaction("LUNA", account: otherBank, mcc: 9999)
        #expect(UncategorizedReview.groups([first, same]).count == 1)
        let known = [5812, 5814, nil].map { transaction("LUNA", mcc: $0) }
        #expect(UncategorizedReview.groups(known).count == 1)
    }

    @Test("Подтверждённое правило узнаёт только проверенные варианты в обоих направлениях", arguments: [
        ("ЕВРООПТ 17 МИНСК", "Retail BLR MINSK EVROOPT 23"),
        ("ДОДО ПИЦЦА", "DODOPIZZA"), ("ЯНДЕКС ЕДА", "YANDEX.EDA"),
        ("YANDEXPLUS", "ЯНДЕКС ПЛЮС"), ("I.-SHOP -WILDBERRIES.BY-", "WILDBERRIES"),
    ])
    func verifiedNames(left: String, right: String) throws {
        for (first, next) in [(left, right), (right, left)] {
            let source = transaction(first)
            let target = transaction(next, account: otherBank) { $0.fingerprint = "stable" }
            let choice = try #require(AlwaysRule.make(for: source, categoryID: cafes, existing: []))
            let result = try #require(RuleCategorizer(rules: [choice] + BuiltInRules.all).apply(to: [target]).first)
            #expect(result.categoryID == cafes && !result.categoryLocked)
            #expect(result.categoryEvidence?.ruleID == choice.id && result.categoryEvidence?.reason == .user)
            #expect(result.categoryEvidence?.merchantKeyVersion == RuleMerchantKey.version)
            #expect(result.categoryEvidence?.userConfirmed == false)
            #expect(result.merchantRaw == next && result.kind == target.kind && result.fingerprint == "stable")
            #expect(AlwaysRule.affected(by: choice, in: [target]) == [target])
        }
    }

    @Test("Разные сервисы, части и продолжения названия не склеиваются", arguments: [
        ("YANDEX GO", "ЯНДЕКС ЕДА"), ("YANDEX GO", "YANDEX.PLUS"), ("YANDEX.EDA", "YANDEX ED"),
        ("EVROOPT", "EVROOP"), ("LUNA", "KAFE LUNA"), ("LUNA", "LUNAR"), ("LUNA", "LUNA…"),
    ])
    func differentNames(left: String, right: String) throws {
        let source = transaction(left)
        let target = transaction(right, account: otherBank)
        let rule = try #require(AlwaysRule.make(for: source, categoryID: groceries, existing: []))
        #expect(RuleCategorizer(rules: [rule]).apply(to: [target]) == [target])
        #expect(AlwaysRule.affected(by: rule, in: [target]).isEmpty)
        #expect(UncategorizedReview.groups([source, target]).count == 2)
    }

    @Test("Слабый ключ, обрезанное имя и канал не разрешают обучение даже старым правилам", arguments: [
        "MOBILE BANK", "MOBILE BANK BLR, MINSK", "MOBILE BANK 4321", "INTERNET BANK",
        "AB", "SHOP 123", "ООО МАГАЗИН", "INTERNET SHOP", "ИНТЕРНЕТ МАГАЗИН", "PAYMENT SERVICE",
        "CAFE", "ЯНДЕКС", "YANDEX ED", "EVROOP", "LUNA…", "LUNA...",
    ])
    func noGeneralLearning(raw: String) throws {
        let source = transaction(raw)
        let target = transaction(raw, account: otherBank)
        #expect(AlwaysRule.make(for: source, categoryID: groceries, existing: []) == nil)
        let old = CategoryRule(conditions: [.merchantKey(MerchantNormalizer.key(raw))], categoryID: groceries, origin: .user)
        #expect(RuleCategorizer(rules: [old] + BuiltInRules.all).apply(to: [target]) == [target])
        let groups = UncategorizedReview.groups([source, target], rules: [old])
        #expect(groups.count == 2 && groups.allSatisfy { !$0.canCreateRule })
        let answer = UncategorizedReview.assign(try #require(groups.first), to: cafes, always: true, rules: [old])
        #expect(answer.rule == nil && answer.updated.count == 1 && answer.updated.first?.categoryLocked == true)
    }

    @Test("MOBILE BANK остаётся каналом даже при старом правиле по подстроке")
    func blockedChannel() throws {
        let first = transaction("MOBILE BANK")
        let second = transaction("MOBILE BANK MINSK", account: otherBank)
        let old = CategoryRule(conditions: [.merchantContains("MOBILE")], categoryID: cafes, origin: .user)
        let channel = try #require(QuickReview.channelGroups([first, second]).first)
        let paid = QuickReview.assign(try #require(channel.selecting([first.id])), to: groceries)
        #expect(RuleCategorizer(rules: [old] + BuiltInRules.all).apply(to: paid + [second]) == paid + [second])
        #expect(QuickReview.queue(UncategorizedReview.groups(paid + [second], rules: [old])).isEmpty)
    }

    @Test("Одна автоматическая категория другого банка только подсказывает ответ", arguments: [false, true])
    func hintOnly(reverse: Bool) throws {
        let source = transaction("LUNA 123", account: reverse ? otherBank : card, mcc: 5812)
        let target = transaction("LUNA 45", account: reverse ? card : otherBank)
        let engine = RuleCategorizer(rules: BuiltInRules.all)
        let assigned = try #require(engine.apply(to: [source]).first)
        #expect(assigned.categoryEvidence?.reason == .mcc && assigned.categoryEvidence?.userConfirmed == false)
        let items = [assigned, target]
        #expect(engine.apply(to: items) == items)
        let group = try #require(QuickReview.queue(UncategorizedReview.groups(items)).first)
        #expect(group.transactions == [target] && group.conflict == nil)
        let hints = QuickReview.suggestions(for: group, transactions: items, categories: [category("groceries"), category("cafes")])
        #expect(hints.first == cafes)
        let once = UncategorizedReview.assign(group, to: cafes, always: false, rules: [])
        #expect(once.rule == nil && once.updated.first?.categoryLocked == true)
    }

    @Test("Подтверждение совместимо с тем же MCC, соседним кодом категории и отсутствием кода")
    func compatibleCodes() throws {
        for (left, right) in [(5812, 5814), (5811, 5811), (5814, nil), (nil, 5812), (nil, nil)] as [(Int?, Int?)] {
            let source = transaction("LUNA", mcc: left)
            let target = transaction("LUNA", account: otherBank, mcc: right)
            let rule = try #require(AlwaysRule.make(for: source, categoryID: cafes, existing: []))
            let engine = RuleCategorizer(rules: [rule] + BuiltInRules.all)
            #expect(engine.suggest(for: target)?.ruleID == rule.id)
            #expect(engine.suggest(for: transaction("Возврат LUNA", minor: 500, account: otherBank, mcc: right))?.ruleID == rule.id)
            #expect(engine.suggest(for: transaction("LUNA", minor: 500, account: otherBank)) == nil)
        }
    }

    @Test("Неизвестный MCC требует совпадения исходного кода или нового выбора")
    func unknownCodes() throws {
        let source = transaction("LUNA", mcc: 9999)
        let rule = try #require(AlwaysRule.make(for: source, categoryID: cafes, existing: []))
        let engine = RuleCategorizer(rules: [rule] + BuiltInRules.all)
        #expect(engine.suggest(for: transaction("LUNA", account: otherBank, mcc: 9999))?.ruleID == rule.id)
        for code in [nil, 9998, 5812] as [Int?] {
            #expect(engine.suggest(for: transaction("LUNA", account: otherBank, mcc: code)) == nil)
        }
        let unmarked = try #require(AlwaysRule.make(for: transaction("LUNA"), categoryID: cafes, existing: []))
        #expect(RuleCategorizer(rules: [unmarked]).suggest(for: source) == nil)
    }

    @Test("Для подсказок возврат с расходной категорией относится к покупкам даже без пометки")
    func refundHint() throws {
        let refund = transaction("LUNA", minor: 500) {
            $0.categoryID = cafes
            $0.categoryLocked = true
        }
        let target = transaction("LUNA", account: otherBank)
        let items = [refund, target]
        let group = try #require(UncategorizedReview.groups(items).first)
        let options = [category("groceries"), category("cafes")]
        let hints = QuickReview.suggestions(for: group, transactions: items, categories: options)
        #expect(hints.first == cafes)
        #expect(QuickReview.suggestions(for: group, transactions: [target], categories: options).first == groceries)
    }

    @Test("При совпадении старого ключа с чужим именем новый ответ действует в обоих направлениях",
          arguments: [false, true], [false, true])
    func legacyRefundKeyDirections(reverse: Bool, pending: Bool) throws {
        let salary = FinanceCategory.systemID(for: "salary")
        let kinds: [FinanceCategory.ID: FinanceCategory.Kind] = [salary: .income, cafes: .expense, groceries: .expense]
        let shop = "ПОКУПКИ LUNA: возврат"
        let refund = "Возврат покупки LUNA"
        let receipt = transaction(reverse ? "LUNA" : "ПОКУПКИ LUNA", minor: 500)
        let answer = try #require(AlwaysRule.make(for: receipt, categoryID: salary, existing: []))
        // Уточнение описания банком не отменяет прямой ответ анкеты.
        var saved = receipt.applying(answer.evidence(userConfirmed: true))
        saved.merchantRaw = reverse ? refund : shop
        saved.isPending = pending
        let target = transaction(reverse ? shop : refund, minor: 500, account: otherBank)
        // В смешанной истории одна форма встречается в обеих ролях.
        let sameMerchant = transaction(target.merchantRaw, minor: 400) {
            $0.categoryID = salary
            $0.categoryLocked = true
        }
        let old = CategoryRule(conditions: [.merchantKey("покупки luna")], categoryID: cafes, origin: .user)
        let current = try #require(AlwaysRule.make(for: target, categoryID: groceries, existing: [old]))
        for rows in [[saved, target], [target, saved], [saved, sameMerchant, target], [target, sameMerchant, saved]] {
            let index = QuickReview.SuggestionIndex(rows, categoryKinds: kinds)
            let group = try #require(UncategorizedReview.groups(rows, rules: [old], index: index).first)
            #expect(group.conflict?.reason == .keyVersion && group.conflict?.categories == [cafes])
            #expect(RuleCategorizer(rules: [old]).apply(to: rows, categoryKinds: kinds) == rows)
            for rules in [[old, current], [current, old]] {
                let result = RuleCategorizer(rules: rules).apply(to: rows, categoryKinds: kinds)
                #expect(result.first { $0.id == saved.id } == saved)
                #expect(result.first { $0.id == target.id }?.categoryEvidence?.ruleID == current.id)
            }
        }
    }

    @Test("Старое и новое правила учитывают только категории своей стороны", arguments: [
        ("ПОКУПКИ LUNA: возврат", "ПОКУПКИ LUNA", -800, true),
        ("Возврат покупки LUNA", "Возврат покупки LUNA", 800, true),
        ("ПОКУПКИ LUNA", "Возврат покупки LUNA", 800, true),
        ("Возврат покупки LUNA", "LUNA", 800, false),
        ("ПОКУПКИ LUNA", "ПОКУПКИ LUNA", 800, false),
    ])
    func refundKeySideIsolation(name: String, raw: String, minor: Int, manualIncome: Bool) throws {
        let salary = FinanceCategory.systemID(for: "salary")
        let otherIncome = FinanceCategory.systemID(for: "other_income")
        let catalog = [category("salary", kind: .income), category("other_income", kind: .income),
                       category("groceries"), category("cafes")]
        let kinds = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0.kind) })
        let saved = transaction(name, minor: 500) {
            $0.categoryID = manualIncome ? salary : groceries
            $0.categoryLocked = true
        }
        let target = transaction(raw, minor: Int64(minor), account: otherBank)
        let expected = manualIncome ? cafes : otherIncome
        let old = CategoryRule(conditions: [.merchantKey(MerchantNormalizer.key(raw))], categoryID: expected, origin: .user)
        let source = transaction(raw, minor: Int64(minor))
        let current = try #require(AlwaysRule.make(for: source, categoryID: expected, existing: []))
        for rows in [[saved, target], [target, saved]] {
            let index = QuickReview.SuggestionIndex(rows, categoryKinds: kinds)
            for rule in [old, current] {
                let group = try #require(UncategorizedReview.groups(rows, rules: [rule], index: index).first)
                #expect(group.conflict == nil && group.isExpense == manualIncome)
                let choices = QuickReview.suggestions(for: group, index: index, categories: catalog)
                #expect(choices.first == expected && !choices.contains(manualIncome ? salary : groceries))
                let result = RuleCategorizer(rules: [rule]).apply(to: rows, categoryKinds: kinds)
                #expect(result.first { $0.id == target.id }?.categoryEvidence?.ruleID == rule.id)
            }
        }
    }

    @Test("История старого правила допускает совместимый MCC, но не подтверждает неизвестный")
    func legacyCodes() throws {
        let old = CategoryRule(conditions: [.merchantKey("luna"), .merchantSide(.expense)], categoryID: cafes, origin: .user)
        let engine = RuleCategorizer(rules: [old] + BuiltInRules.all)
        let known = transaction("LUNA", mcc: 5812) { $0.categoryID = cafes }
        let target = transaction("LUNA", account: otherBank)
        #expect(engine.apply(to: [known, target]).last?.categoryEvidence?.ruleID == old.id)
        let unknown = transaction("LUNA", mcc: 9999) { $0.categoryID = cafes }
        let same = transaction("LUNA", account: otherBank, mcc: 9999)
        #expect(engine.apply(to: [unknown, target, same]) == [unknown, target, same])
        let explicit = try #require(AlwaysRule.make(for: same, categoryID: cafes, existing: [old]))
        let resolved = RuleCategorizer(rules: [old, explicit])
        #expect(resolved.apply(to: [unknown, same]).last?.categoryEvidence?.ruleID == explicit.id)
    }

    @Test("Разные категории не голосуют большинством. Выбор для одного счёта не меняет другой")
    func isolatedChoices() throws {
        let first = transaction("LUNA")
        let second = transaction("LUNA", account: otherBank)
        let third = transaction("LUNA", account: Account.ID())
        let a = try #require(AlwaysRule.make(for: first, categoryID: cafes, existing: []))
        let b = try #require(AlwaysRule.make(for: second, categoryID: groceries, existing: [a]))
        for rules in [[a, b], [b, a]] {
            let engine = RuleCategorizer(rules: rules + BuiltInRules.all)
            #expect(engine.suggest(for: first)?.ruleID == a.id)
            #expect(engine.suggest(for: second)?.ruleID == b.id)
            #expect(engine.suggest(for: third) == nil)
            let local = UncategorizedReview.groups([first, second], rules: rules)
            #expect(local.count == 2 && local.allSatisfy { $0.transactions.count == 1 })
            #expect(local.allSatisfy { $0.conflict?.reason == .categories })
            let fourth = transaction("LUNA", account: Account.ID(), mcc: 5812)
            let another = transaction("LUNA", account: fourth.accountID, mcc: 5411)
            let groups = UncategorizedReview.groups([third, fourth, another], rules: rules)
            #expect(Set(groups.map(\.id)).count == 3)
            #expect(groups.allSatisfy { $0.conflict?.reason == .categories && $0.transactions.count == 1 })
            let group = try #require(groups.first { $0.transactions == [third] })
            let c = try #require(UncategorizedReview.assign(group, to: taxi, always: true, rules: rules).rule)
            let resolved = RuleCategorizer(rules: rules + [c])
            #expect(resolved.apply(to: [first, second, third, fourth]).map(\.categoryID) == [cafes, groceries, taxi, nil])
        }
    }

    @Test("Ответы банков разделяют вопросы без исходных покупок и при неполной истории",
          arguments: [nil, 5812, 5411] as [Int?], [false, true])
    func confirmedChoicesWithPartialHistory(code: Int?, reverse: Bool) throws {
        let a = transaction("LUNA", account: card, mcc: code)
        let b = transaction("Retail KAZ ALMATY BANK CARD PAYMENT LUNA", account: otherBank, mcc: code)
        let first = try #require(AlwaysRule.make(for: a, categoryID: cafes, existing: []))
        let second = try #require(AlwaysRule.make(for: b, categoryID: groceries, existing: [first]))
        let rules = reverse ? [second, first] : [first, second]
        let rows = reverse ? [b, a] : [a, b]
        let options = [category("cafes"), category("groceries"), category("taxi")]
        var saved = transaction("LUNA", account: otherBank) { $0.categoryID = self.groceries }
        let deleted = transaction("LUNA", account: card) {
            $0.categoryID = self.taxi
            $0.deletedAt = self.now
        }
        for history in [[deleted], [saved], [saved, deleted]] {
            let items = rows + history
            let groups = UncategorizedReview.groups(items, rules: rules)
            try #require(groups.count == 2)
            #expect(Set(QuickReview.queue(groups).compactMap(\.snoozeKey)).count == 2)
            for (row, local) in [(a, first), (b, second)] {
                let question = try #require(groups.first { $0.transactions == [row] })
                #expect(question.conflict?.reason == .categories)
                #expect(Set(question.conflict?.categories ?? []) == [cafes, groceries])
                let hints = QuickReview.suggestions(for: question, transactions: items, categories: options)
                #expect(hints.first == local.categoryID)
                let choice = UncategorizedReview.assign(question, to: taxi, always: true, rules: rules)
                let rule = try #require(choice.rule)
                #expect(rule.id == local.id && rule.confirmation?.contexts == [CategoryRule.Context(row)])
                let next = RuleCategorizer(rules: rules.filter { $0.id != rule.id } + [rule]).apply(to: [a, b])
                #expect(next.map(\.categoryID) == (row.id == a.id ? [taxi, groceries] : [cafes, taxi]))
            }
        }
        // Остался только ответ первого банка и покупка второго с другой категорией.
        saved.categoryLocked = true
        let partial = try #require(UncategorizedReview.groups([a, saved], rules: [first]).first)
        #expect(partial.conflict?.reason == .categories)
        #expect(QuickReview.suggestions(for: partial, transactions: [a, saved], categories: options).first == cafes)
    }

    @Test("Новый общий ответ не должен проиграть прежнему узкому правилу даже при совпадении категорий",
          arguments: [false, true])
    func sameCategorySeparateScopes(both: Bool) throws {
        let a = transaction("LUNA")
        let b = transaction("LUNA", account: otherBank)
        let first = try #require(AlwaysRule.make(for: a, categoryID: cafes, existing: []))
        let second = try #require(AlwaysRule.make(for: b, categoryID: cafes, existing: [first]))
        let rules = both ? [first, second] : [first]
        let groups = UncategorizedReview.groups([a, b], rules: rules)
        let question = try #require(groups.first { $0.transactions.contains(a) })
        let answer = UncategorizedReview.assign(question, to: taxi, always: true, rules: rules)
        let updated = try #require(answer.rule)
        let engine = RuleCategorizer(rules: rules.filter { $0.id != updated.id } + [updated])
        #expect(engine.suggest(for: a)?.categoryID == taxi)
        #expect(groups.count == 2 && question.transactions == [a])
        #expect(groups.allSatisfy { $0.conflict?.reason == .ruleScope && $0.conflict?.categories == [cafes] })
        #expect(Set(groups.compactMap(\.snoozeKey)).count == 2)
        let common = try #require(AlwaysRule.make(for: [a, b], side: .expense, categoryID: cafes, existing: []))
        let compatible = UncategorizedReview.groups([a, b], rules: [common])
        #expect(compatible.count == 1 && compatible.first?.conflict == nil)
    }

    @Test("Уточнение части группового ответа сохраняет остальные счета и не побеждает в новом банке")
    func narrowerAnswer() throws {
        let first = transaction("LUNA")
        let second = transaction("LUNA", account: otherBank)
        let third = transaction("LUNA", account: Account.ID())
        let group = try #require(UncategorizedReview.groups([first, second]).first)
        let common = try #require(UncategorizedReview.assign(group, to: cafes, always: true, rules: []).rule)
        let special = try #require(AlwaysRule.make(for: second, categoryID: taxi, existing: [common]))
        let engine = RuleCategorizer(rules: [common, special])
        #expect(engine.apply(to: [first, second, third]).map(\.categoryID) == [cafes, taxi, nil])
        let split = UncategorizedReview.groups([first, second], rules: [common, special])
        #expect(split.count == 2 && split.allSatisfy { $0.conflict?.reason == .categories })
    }
}

extension CategoryBackfillTests {
    @Test("Полный снимок запрещает спорное назначение без повторного чтения или записи истории")
    func noSecondHistoryRead() async throws {
        struct Rules: CategoryRuleRepository {
            let rule: CategoryRule
            func rules() async throws -> [CategoryRule] { [rule] }
            func merchantHistory(
                for keys: Set<String>, excludingHolds: Set<FinanceTransaction.ID>
            ) async throws -> MerchantHistory {
                Issue.record("Повторное чтение истории из базы")
                return MerchantHistory()
            }
            func save(_ rule: CategoryRule) async throws { Issue.record("Запись правила") }
            func delete(_ id: CategoryRule.ID) async throws { Issue.record("Удаление правила") }
        }
        let saved = transaction("LUNA") { $0.categoryID = FinanceCategory.systemID(for: "groceries") }
        let pending = transaction("LUNA")
        let store = Store([saved, pending])
        let rule = try #require(AlwaysRule.make(for: transaction("LUNA"), categoryID: FinanceCategory.systemID(for: "gifts"),
                                               existing: []))
        let engine = RuleBasedTransactionCategorizer(repository: Rules(rule: rule))
        #expect(try await CategoryBackfill.run(transactions: store, categorizer: engine) == 0)
        #expect(store.stored == [saved, pending])
    }
}
