import Categorization
import Domain
import Foundation
import Testing

extension BuiltInRulesCoverageTests {
    @Test("Точный вид услуги без кода продавца", arguments: [
        ("Retail BLR MINSK TRANSPORT PAYBYCARD.BY", "transport"),
        ("Retail BLR TRANSPORT PAYBYCARD.BY", "transport"),
        ("CARDPAYMENT BLR TRANSPORT PAYBYCARD.BY", "transport"),
        ("TRANSPORT PAYBYCARD.BY >g PINSK BY", "transport"),
        ("Оплата товаров и услуг TRANSPORT PAYBYCARD", "transport"),
        ("Автомойка Север", "transport"),
        ("RBO -BISTRO SVET-", "cafes"),
        ("Бистро №1", "cafes"),
        ("SHAURMA NA UGLYAH", "cafes"),
        ("Шаурма у озера", "cafes"),
        ("Строймаркет Домик", "home")
    ])
    func specificTypes(_ raw: String, _ expected: String) {
        #expect(key(raw) == FinanceCategory.systemID(for: expected))
    }

    @Test("Недостаточно данных или это другое слово", arguments: [
        "Коммерческий TRANSPORT", "PAYBYCARD.BY", "RETRANSPORT PAYBYCARD.BY",
        "TRANSPORT PAYBYCARDINAL", "STROYMARKETPLACE", "BISTROLOGY",
        "MOYKA", "Мойка для кухни", "BISTRO BANK", "MOBILE BANK",
        "ATMALF AVTOMOYKA", "БАНК СТРОЙМАРКЕТ"
    ])
    func weakTypes(_ raw: String) {
        #expect(key(raw) == nil)
    }

    @Test("Название места в поступлении не означает, что это возврат", arguments: [
        "Поступление за аренду от ООО «Бистро»", "Перечисление от AVTOMOYKA NORD",
        "TRANSPORT PAYBYCARD.BY", "STROYMARKET NOVA", "KAFE LIME", "AZS LIME",
        "Поступление от GREEN CAFE", "KAFE MILA", "Зачисление от SANTA BISTRO"
    ])
    func incomeIsNotRefund(_ raw: String) {
        #expect(key(raw, minor: 10_000) == nil)
    }

    @Test("Явный возврат и зачисление с парной покупкой сохраняют расходную категорию")
    func refundWithType() throws {
        let home = FinanceCategory.systemID(for: "home")
        #expect(key("Возврат STROYMARKET NOVA", minor: 100) == home)
        #expect(key("Возврат Transport PayByCard.by", minor: 100) == FinanceCategory.systemID(for: "transport"))
        #expect(key("Возврат SHOP GREEN", minor: 100) == FinanceCategory.systemID(for: "groceries"))
        #expect(key("Возврат GREEN CAFE", minor: 100) == nil)
        let account = Account.ID()
        let batch = UUID()
        let amounts: [Int64] = [-1_000, 500]
        let items: [FinanceTransaction] = amounts.map { minor in
            var payment = FinanceTransaction(
                accountID: account, bookedAt: Date(timeIntervalSince1970: minor < 0 ? 1_800_000_000 : 1_800_086_400),
                amount: Money(minorUnits: minor, currency: .byn),
                merchantRaw: "STROYMARKET NOVA", source: .imported
            )
            payment.importBatchID = batch
            return payment
        }
        let assigned = categorizer.apply(to: items)
        #expect(assigned.count == 2)
        #expect(assigned.allSatisfy { $0.categoryID == home })
    }

    @Test("Код продавца и комиссия важнее общего признака")
    func strongerEvidence() {
        let store = FinanceCategory.systemID(for: "groceries")
        #expect(key("BISTRO", mcc: 5411) == store)
        #expect(key("PAYBYCARD.BY", mcc: 7542) == FinanceCategory.systemID(for: "transport"))
        #expect(key("Комиссия: PAYBYCARD.BY", mcc: 7542) == FinanceCategory.systemID(for: "fees"))
        #expect(key("TRANSPORT PAYBYCARD.BY", mcc: 5411) == store)
        #expect(key("Комиссия: TRANSPORT PAYBYCARD", mcc: 4111) == FinanceCategory.systemID(for: "fees"))
        #expect(key("AVTOMOYKA", mcc: 6011) == nil)
    }
}

extension CategoryBackfillTests {
    @Test("Старое правило PAYBYCARD с MCC автомойки не переносится в другой банк без получателя", arguments: [
        ("PAYBYCARD.BY", "REFUND: PAYBYCARD.BY"),
        ("PAYBYCARD.BY g PINSK", "REFUND: PAYBYCARD.BY g PINSK"),
        ("PAYBYCARD.BY ALMATY, KAZ", "REFUND: PAYBYCARD.BY ALMATY, KAZ"),
        ("PAYBYCARD.BY ALMATY,KAZ", "REFUND: PAYBYCARD.BY ALMATY,KAZ"),
        ("PAYBYCARD.BY KOBRIN", "REFUND: PAYBYCARD.BY KOBRIN"),
        ("PAY BYCARD.BY >г. ЛИДА BY", "Возврат покупки PAY BYCARD.BY >г. ЛИДА BY"),
        ("CARDPAYMENT PAYBYCARD.BY VILNIUS BY", "REFUND: CARDPAYMENT PAYBYCARD.BY VILNIUS BY"),
        ("Оплатакартой PAYBYCARD.BY", "REFUND: Оплатакартой PAYBYCARD.BY"),
        ("PAY BYCARD.BY", "REFUND: PAY BYCARD.BY"),
        ("PAYBYCARD000123.BY", "REFUND: PAYBYCARD000123.BY"),
        ("KAZ ALMATY PAYBYCARD.BY", "REFUND: KAZ ALMATY PAYBYCARD.BY"),
        ("Retail BLR PAY BYCARD.BY", "REFUND: Retail BLR PAY BYCARD.BY"),
        ("Retail BLR PAY BYCARD.BY", "CARDPAYMENT REFUND: BLR PAY BYCARD.BY"),
        ("TERMINAL000123 KAZ PAY BYCARD.BY", "REFUND: TERMINAL000123 KAZ PAY BYCARD.BY"),
        ("TRANSP PAY BYCARD.BY", "REFUND: TRANSP PAY BYCARD.BY"),
        ("BANKCARDPAYMENT PAYBYCARD.BY", "BANKCARDPAYMENT REFUND: PAYBYCARD.BY"),
        ("CARDPAYMENTNOFEE PAY BYCARD.BY", "REFUND: CARDPAYMENTNOFEE PAY BYCARD.BY"),
        ("CARDPAYMENTKAZ PAY BYCARD.BY", "REFUND: CARDPAYMENTKAZ PAY BYCARD.BY"),
        ("BANKCARDPAYMENT KAZ ALMATY PAYBYCARD.BY", "BANKCARDPAYMENT REFUND: KAZ ALMATY PAYBYCARD.BY"),
        ("GEO TBILISI TRANSP PAY BYCARD.BY USD", "Возврат покупки GEO TBILISI TRANSP PAY BYCARD.BY USD"),
        ("USD CARDPAYMENT KAZ ALMATY PAYBYCARD.BY", "USD CARDPAYMENT REFUND: KAZ ALMATY PAYBYCARD.BY"),
        ("CARDPAYMENTS FRA PARIS PAYBYCARD.BY EUR", "REFUND: CARDPAYMENTS FRA PARIS PAYBYCARD.BY EUR"),
        ("RUB CARDPAYMENTS RUS MOSCOW PAY BYCARD.BY", "RUB CARDPAYMENTS REFUND: RUS MOSCOW PAY BYCARD.BY")
    ])
    func payByCardBackfill(_ raw: String, _ refundRaw: String) async throws {
        let transport = FinanceCategory.systemID(for: "transport")
        let source = transaction(raw) { $0.mcc = 7542 }
        let old = CategoryRule(
            conditions: [.merchantKey(MerchantNormalizer.key(raw)), .merchantSide(.expense)], categoryID: transport,
            origin: .user, confirmation: .init(keyVersion: 6, contexts: [.init(source)])
        )
        let payment = transaction(raw)
        let refund = transaction(refundRaw) {
            $0.amount.minorUnits = 500
            $0.kind = .income
        }
        let rows = [source.applying(old.evidence(userConfirmed: true)), payment, refund]
        let store = Store(rows)
        let engine = RuleBasedTransactionCategorizer(repository: TransactionCategorizerTests.StubRules([old]))
        #expect(try await CategoryBackfill.run(transactions: store, categorizer: engine) == 0)
        #expect(store.stored == rows)
        #expect(AlwaysRule.merchantKey(for: refund) == nil)
        #expect(AlwaysRule.make(for: source, categoryID: transport, existing: []) == nil)
    }

    @Test("Канал и сокращённое название без получателя не дают общего правила", arguments: [
        "paybycard", "PAYBYCARD.BY g MINSK", "Retail BLR MINSK BANK CARD PAYMENT PayByCard.by",
        "PayByCard.by >g Pinsk BY", "PAYBYCARD.BY г.Берёза", "PAYBYCARD.BY Г.\u{202F}ЖЛОБИН 10 BYN",
        "PAY BY CARD.B Y G. BOBRUISK", "PAYBYCARD.BY Полоцк", "TRANSP PAY BYCARD.BY KOBRIN BY",
        "PAYBYCARD.BY Усть-Каменогорск", "PAYBYCARD.BY >NOVY DVOR BY", "PAYBYCARD.BY г. Новый Двор",
        "g PINSK PAYBYCARD.BY", "PAYBYCARD000123.BY PINSK", "BANKCARDPAYMENT PAYBYCARD.BY G LIDA",
        "PAYBYCARD.BY TERMINAL000123 g PINSK", "PAYBYCARD.BY PINSK TERMINAL 000123",
        "PAYBYCAR g LIDA", "PAYBYCAR LIDA", "PAYBYCARD.BY g Лида NO COMMISSION",
        "PAYBYCARD.BY СВЕТЛОГОРСК 12,00 BYN", "PAYBYCARD.BY Жлобин 000123 BY",
        "PAYBYCARD.BY PINSK BY NO FEE", "PAYBYCARD.BY >g. Молодечно BY", "PAYBYCARD.BY ALMATY KAZ",
        "PAYBYCARD.BY Пинск, BY", "PAYBYCARD.BY ПИНСК,BLR", "PAY BYCARD.BY Усть-Каменогорск, KAZ",
        "PAYBYCARD.BY BAR, MNE", "PAYBYCARD.BY SANTA， USA", "PAYBYCARD.BY ALMATY/KAZ",
        "PAYBYCARD.BY ALMATY;\u{202F}KAZ", "PAYBYCARD.BY ALMATY. KAZ", "PAYBYCARD.BY ALMATY (KAZ)",
        "PAYBYCARD.BY г. Бар", "PAYBYCARD.BY SANTA", "CARDPAYMENT PAYBYCARD.BY >g SANTA BY",
        "БАНК PAYBYCARD", "PAYBYCARD BANK", "RBO -PAYBYCARD.BY- BAPB BLR, MINSK",
        "I.-SHOP -WWW.PAYBYCARD.BY-", "PAYBYCAR", "PAYBYCA BAPB", "PAYBYC…",
        "TRANSPORT PAYBYCAR", "TRANSP PAYBYCARD.BY", "Оплатакартой PAYBYCARD.BY", "PAY BYCARD.BY",
        "BANKCARDPAYMENTPAYBYCARD.BY", "Оп лата кар той PAY BY CARD.BY",
        "Retail BLR MINSK PaymentByBankCard PAY BYCARD.BY 000123 KAZ ALMATY",
        "PAYBYCARD000123.BY", "000123PAYBYCARD.BY", "PAYBYCARD.BY TERMINAL000123",
        "TERMINAL 000123 PAYBYCARD.BY", "Оплатакартой PAYBYCARD.BY TERMINAL 000123",
        "PAY BYCARD.BY BANK", "Оплатакартой WWW.PAY BYCARD.BY", "Оплатакартой PAYBYCARD.BY000123",
        "Терминал000123 PAY BYCARD.BY", "I.-SHOP -WWW.PAY BYCARD.BY-",
        "KAZ, ALMATY PAYBYCARD.BY 1 200,50 KZT", "POL,WARSZAWA PAYBYCARD.BY 10.00 PLN",
        "ОплатаКартой  EUR  GEO TBILISI Pay ByCard.by", "USD BANKCARDPAYMENT PAYBYCARD.BY",
        "RUB ОплатаКартой KAZ ALMATY TRANSP PAY BYCARD.BY", "TRANSP PAY BYCARD.BY NO COMMISSION",
        " KAZ\tALMATY   TRANSP PAY  BYCARD.BY TERMINAL000123 BYN", "TRANSP PAY BY CARD.BY",
        "KAZ ALMATY PAY BYCARD.BY 15.20USD", "TRANSP PAY BYCARD.B Y", "TRAN SP PAY BYCARD.BY",
        "CARDPAYMENT EUR FRA PARIS PAYBYCARD.BY", "CARDPAYMENTS EUR FRA PARIS PAYBYCARD.BY",
        "Retail BLR PAY BYCARD.BY TERMINAL000123", "TERMINAL000123 KAZ ALMATY PAY BYCARD.BY",
        "Retail BLR PAY BYCAR", "Retail BLR PAY BYCARD.B Y 15.20 USD", "KAZ P AYBYCARD.BY",
        "TRANSP KAZ ALMATY PAY BYCARD.BY", "RBO KAZ ALMATY PAY BYCARD.BY BAPB",
        "PAY BYCARD.BY KAZ ALMATY TERMINAL000123", "Retail BLR PAY BYCARD.BY NO COMMISSION",
        "Retail BLR PAY\u{202F}BYCARD.\u{00A0}B Y", "BANKCARDPAYMENT KAZ PAY BYCARD.BY",
        "KAZ ALMATY PAY BYCARD.BY TRANSP", "PAY BYCARD.BY TERMINAL000123 KAZ ALMATY",
        "KAZ ALMATY TERMINAL000123 PAY BYCARD.BY", "PAY BYCARD.BY RBO KAZ ALMATY",
        "Retail BLR PAY BYCARD.BY BANK", "CARDPAYMENT KAZ TRANSP PAY BYCARD.BY",
        "KAZ ALMATY PAY BY CARD.BY TRANSP", "CARDPAYMENT USA SANTA PAYBYCARD.BY",
        "CARD PAY MENT KAZ PAY BYCARD.BY N O COMMISSION", "BANKCARDPAYMENTNOFEE PAY BYCARD.BY",
        "CARD PA YMENTF ROM LUNA PAYBYCARD.BY",
        "ОплатакартойBLR P AYBYCARD.BY", "CARDPAYMENTNO F EE: PAY BYCARD.BY",
        "CARD PAY MENT N O COMM ISSION: PAY BYCARD.BY"
    ])
    func payByCardWithoutRecipient(_ raw: String) {
        let item = transaction(raw)
        #expect(AlwaysRule.merchantKey(for: item) == nil)
        #expect(RuleCategorizer(rules: BuiltInRules.all).suggest(for: item) == nil)
    }

    @Test("Комиссия за платёж через PAYBYCARD не переносит категорию покупки", arguments: [
        "Комиссия: BANKCARDPAYMENT KAZ ALMATY PAYBYCARD.BY USD",
        "Комиссия: PAYBYCARD.BY g PINSK",
        "Retail GEO TBILISI Commission: TRANSP PAY BYCARD.BY", "Оплата картой Fee: PAY BYCARD.BY",
        "CARDPAYMENT FRA\u{202F}PARIS Commission\u{202F}: PAYBYCARD.BY EUR",
        "Оплата\u{00A0}картой RUS MOSCOW Комиссия: PAY BYCARD.BY RUB",
        "BANK CARDPAYMENTComm ission: PAY BYCARD.BY", "ОплатакартойКо миссия: TRANSPORT PAYBYCARD.BY"
    ])
    func payByCardFee(_ raw: String) {
        let fee = transaction(raw) { $0.mcc = 7542 }
        #expect(AlwaysRule.merchantKey(for: fee) == nil)
        let suggestion = RuleCategorizer(rules: BuiltInRules.all).suggest(for: fee)
        #expect(suggestion?.categoryID == FinanceCategory.systemID(for: "fees"))
        #expect(suggestion?.reason == .bankFee)
    }

    @Test("Ширина пробела не меняет получателя после заголовка", arguments: [" ", "\u{00A0}", "\u{202F}"])
    func payByCardHeaderSpaces(_ space: String) {
        for prefix in [
            "CARD PAYMENT FRA PARIS", "Retail GBR Hornchurch BANK CARD PAYMENT", "Оплата картой RUS MOSCOW",
            "BANK CAR DPAYMENT KAZ ALMATY", "Оп латакар той POL,WARSZAWA",
        ] {
            let header = prefix.replacingOccurrences(of: " ", with: space) + space
            let channel = "PAY" + space + "BYCARD.BY"
            #expect(AlwaysRule.merchantKey(for: transaction(header + channel)) == nil)
            for name in ["LUNA", "NOVA"] {
                let shop = transaction(header + name + space + channel)
                #expect(AlwaysRule.merchantKey(for: shop) == name.lowercased() + " pay bycard")
            }
        }
    }

    @Test("Валюта и город не объединяют разных получателей PAYBYCARD", arguments: [
        "EUR CARDPAYMENT FRA PARIS", "USD CARDPAYMENTS GBR LONDON", "CARDPAYMENTS KAZ ALMATY"
    ])
    func payByCardHeaderCollision(_ header: String) {
        let first = transaction(header + " LUNA PAYBYCARD.BY")
        let second = transaction(header + " NOVA PAYBYCARD.BY")
        if let key = AlwaysRule.merchantKey(for: first) {
            #expect(key != AlwaysRule.merchantKey(for: second))
        }
    }

    @Test("Город рядом с PAYBYCARD не объединяет названных получателей", arguments: [
        ("", " PAYBYCARD.BY g PINSK"), ("", " PAY BYCARD.BY Лида BY"),
        ("PAYBYCARD.BY ", " г. Пинск"), ("PAYBYCARD.BY ", " PINSK"),
        ("PAYBYCARD.BY ", " MINSK"), ("PAYBYCARD.BY ", " KAZ ALMATY"),
        ("PAYBYCARD.BY ", " BLR PINSK"), ("PAYBYCARD.BY ", " >g LIDA BY"),
        ("", " PAYBYCARD.BY ALMATY,KAZ"), ("PAYBYCARD.BY ", ", PINSK"), ("PAYBYCARD.BY ", ",PINSK"),
        ("PAYBYCARD.BY*", ""), ("PAYBYCARD.BY TERMINAL000123 ", ""),
        ("PAYBYCARD.BY * ", ""), ("PAYBYCARD.BY: ", ""),
        ("PAYBYCARD.BY SHOP ", ""), ("PAYBYCARD.BY ", " STORE"), ("Retail BLR PAYBYCARD.BY ", ""),
        ("CARDPAYMENT BLR MINSK PAYBYCARD.BY ", ""), ("BANK CARD PAYMENT KAZ ALMATY PAY BYCARD.BY ", ""),
    ])
    func payByCardCityAndShop(_ prefix: String, _ suffix: String) throws {
        let first = transaction(prefix + "LUNA" + suffix)
        let second = transaction(prefix + "NOVA" + suffix)
        let travel = FinanceCategory.systemID(for: "travel")
        let rule = try #require(AlwaysRule.make(for: first, categoryID: travel, existing: []))
        #expect(try #require(AlwaysRule.merchantKey(for: first)).contains("luna"))
        #expect(try #require(AlwaysRule.merchantKey(for: second)).contains("nova"))
        #expect(rule.matches(first) && !rule.matches(second))
        let refund = transaction("REFUND: " + first.merchantRaw) {
            $0.amount.minorUnits = 500
            $0.kind = .income
        }
        #expect(rule.matches(refund))
    }

    @Test("Разрывы PAYBYCARD.BY с городом и без него не добавляют получателя", arguments: [
        ("", ""), ("", " PINSK"), ("", " >g LIDA BY"),
        ("TRANSP ", ""), ("KAZ ALMATY BANKCARDPAYMENT TRANSP ", ""),
        ("Retail BLR ", ""), ("Retail BLR MINSK ", ""), ("CARDPAYMENT KAZ ", ""), ("CARDPAYMENTKAZ ", "")
    ])
    func payByCardWordBreaks(_ prefix: String, _ suffix: String) throws {
        let name = "PAYBYCARD.BY"
        for mask in 0..<(1 << (name.count - 1)) {
            var raw = String(name.prefix(1))
            for (index, letter) in name.dropFirst().enumerated() {
                if mask & (1 << index) != 0 { raw += " " }
                raw.append(letter)
            }
            let item = transaction(prefix + raw + suffix)
            try #require(AlwaysRule.merchantKey(for: item) == nil, "\(item.merchantRaw)")
        }
    }

    @Test("Полный продавец и проезд сохраняют право на своё правило", arguments: [
        "Оплатакартой LUNA PAYBYCARD.BY", "LUNA PAY BYCARD.BY", "PAYBYCARD.BY TERMINALSTORE",
        "PAYBYCARDINAL", "PAY BYCARDINAL", "CARDPAYMENTS PAYBYCARD.BY", "000123 LUNA PAYBYCARD.BY",
        "TRANSPORT PAYBYCARD.BY 000123", "RBO -TRANSPORT PAYBYCARD.BY- BAPB",
        "TRANSPORT PAYBYCARD.BY PINSK", "TRANSPORT PAYBYCARD.BY г. Пинск", "PAYBYCARDINAL g PINSK",
        "Оплатакартой TRANSPORT PAYBYCARD.BY 000123", "PAYBYCARD.BY TERMINAL000123 LUNA",
        "KAZ ALMATY LUNA PAY BYCARD.BY KZT", "KAZ ALMATY TRANSPORT PAYBYCARD.BY USD",
        "BANKCARDPAYMENT REFUNDSTUDIO PAYBYCARD.BY", "TRANSPARK PAY BYCARD.BY", "USDMARKET PAYBYCARD.BY",
        "ALMATY PAYBYCARD.BY", "USA NAILS", "PAYCARD.BY", "KAZ ALMATY PAYCARD.BY",
        "CARDPAYMENTS PAY BYCARD.BY", "MERCHANT PAYBYCARD.BY", "PAYBYCARDBY", "TRANSPAY BYCARD.BY",
        "KAZ ALMATY USDSTORE PAY BYCARD.BY", "TRAN SPARK PAY BYCARD.BY",
        "CARDPAYMENTS PAYBYCARD.BY USD", "FRA PARIS CARDPAYMENTS PAYBYCARD.BY EUR",
        "EUR CARDPAYMENTS PAYBYCARD.BY", "USD BANK CARD PAYMENT LUNA PAYBYCARD.BY",
        "RUB CARDPAYMENT LUNA PAYBYCARD.BY", "CARDPAYMENT FRA PARIS TRANSPORT PAYBYCARD.BY",
        "Retail BLR PAY BYCARD.BY LUNA", "Retail BLR PAYBYCARD.BY LUNA", "Retail BLR MINSK LUNA PAY BYCARD.BY",
        "Retail KAZ ALMATY LUNA PAYBYCARD.BY", "CARDPAYMENT KAZ PAY BYCARD.BY NOVA",
        "Retail BLR PAY BYCARDINAL", "Retail BLR PAYCARD.BY", "Retail BLR MINSK TRANSPORT PAYBYCARD.BY",
        "Retail BLR MINSK CARDPAYMENTS PAYBYCARD.BY", "Retail BLR MINSK PAY BYCARD.BY TERMINALSTORE",
        "CARD PAY MENT FROMAGE PAYBYCARD.BY", "CARDPAYMENT COMMISSIONER LUNA PAYBYCARD.BY",
        "CARDPAYMENTNOFEE LUNA PAYBYCARD.BY", "CARD PAY MENT NOVA PAY BYCARD.BY N O COMMISSION",
        "CARDPAYMENTKAZ ALMATY LUNA PAY BYCARD.BY", "ОплатакартойBLR P AYBYCARD.BY NOVA"
    ])
    func payByCardWithRecipient(_ raw: String) throws {
        let category = FinanceCategory.systemID(for: "travel")
        let rule = try #require(AlwaysRule.make(for: transaction(raw), categoryID: category, existing: []))
        let refund = transaction("REFUND: \(raw)") {
            $0.amount.minorUnits = 500
            $0.kind = .income
        }
        let engine = RuleCategorizer(rules: [rule] + BuiltInRules.all)
        #expect(engine.suggest(for: refund)?.ruleID == rule.id)
    }

    @Test("Поездки из истории получают категорию один раз. Выбор человека сохраняется")
    func typeBackfill() async throws {
        let trip = transaction("TRANSPORT PAYBYCARD.BY")
        #expect(AlwaysRule.merchantKey(for: transaction("LUNA PAYBYCARD.BY")) == "luna paybycard")
        let manual = FinanceCategory.systemID(for: "travel")
        let fixed = transaction("TRANSPORT PAYBYCARD.BY") {
            $0.categoryID = manual
            $0.categoryLocked = true
        }
        let unknown = transaction("PAYBYCARD.BY")
        let income = transaction("Поступление за аренду от ООО «Бистро»") {
            $0.amount.minorUnits = 10_000
            $0.kind = .income
        }
        let store = Store([trip, fixed, unknown, income])
        let engine = RuleBasedTransactionCategorizer(repository: NoRules())
        #expect(try await CategoryBackfill.run(transactions: store, categorizer: engine) == 1)
        #expect(try await CategoryBackfill.run(transactions: store, categorizer: engine) == 0)
        let saved = Dictionary(uniqueKeysWithValues: store.stored.map { ($0.id, $0) })
        #expect(saved[trip.id]?.categoryID == FinanceCategory.systemID(for: "transport"))
        #expect(saved[trip.id]?.categoryEvidence?.rulesVersion == BuiltInRules.version)
        #expect(saved[fixed.id] == fixed)
        #expect(saved[unknown.id] == unknown)
        #expect(saved[income.id] == income)
        let rule = try #require(AlwaysRule.make(for: trip, categoryID: manual, existing: []))
        let custom = RuleCategorizer(rules: [rule] + BuiltInRules.all)
        #expect(custom.suggest(for: trip)?.categoryID == manual)
        #expect(custom.suggest(for: trip)?.reason == .user)
    }
}
