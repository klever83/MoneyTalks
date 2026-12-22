import Categorization
import Domain
import Foundation
import Testing

extension BuiltInRulesCoverageTests {
    @Test("Точный вид услуги без кода продавца", arguments: [
        ("Retail BLR MINSK TRANSPORT PAYBYCARD.BY", "transport"),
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
    @Test("Старое правило PAYBYCARD с MCC автомойки не переносится в другой банк без получателя")
    func payByCardBackfill() async throws {
        let transport = FinanceCategory.systemID(for: "transport")
        let source = transaction("PAYBYCARD.BY") { $0.mcc = 7542 }
        let old = CategoryRule(
            conditions: [.merchantKey("paybycard"), .merchantSide(.expense)], categoryID: transport,
            origin: .user, confirmation: .init(keyVersion: 6, contexts: [.init(source)])
        )
        let payment = transaction("PAYBYCARD.BY")
        let refund = transaction("REFUND: PayByCard.by") {
            $0.amount.minorUnits = 500
            $0.kind = .income
        }
        let rows = [source.applying(old.evidence(userConfirmed: true)), payment, refund]
        let store = Store(rows)
        let engine = RuleBasedTransactionCategorizer(repository: TransactionCategorizerTests.StubRules([old]))
        #expect(try await CategoryBackfill.run(transactions: store, categorizer: engine) == 0)
        #expect(store.stored == rows)
        #expect(AlwaysRule.make(for: source, categoryID: transport, existing: []) == nil)
    }

    @Test("Канал и сокращённое название без получателя не дают общего правила", arguments: [
        "paybycard", "PAYBYCARD.BY g MINSK", "Retail BLR MINSK BANK CARD PAYMENT PayByCard.by",
        "БАНК PAYBYCARD", "PAYBYCARD BANK", "RBO -PAYBYCARD.BY- BAPB BLR, MINSK",
        "I.-SHOP -WWW.PAYBYCARD.BY-", "PAYBYCAR", "PAYBYCA BAPB", "PAYBYC…",
        "TRANSPORT PAYBYCAR", "TRANSP PAYBYCARD.BY"
    ])
    func payByCardWithoutRecipient(_ raw: String) {
        let item = transaction(raw)
        #expect(AlwaysRule.merchantKey(for: item) == nil)
        #expect(RuleCategorizer(rules: BuiltInRules.all).suggest(for: item) == nil)
    }

    @Test("Поездки из истории получают категорию один раз. Выбор человека сохраняется")
    func typeBackfill() async throws {
        let trip = transaction("TRANSPORT PAYBYCARD.BY")
        #expect(AlwaysRule.merchantKey(for: transaction("RBO -TRANSPORT PAYBYCARD.BY- BAPB")) != nil)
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
