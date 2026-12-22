import Categorization
import Domain
import Foundation
import Persistence
@testable import StatementImport
import Testing

@Suite("Один продавец для анкеты, правил и импорта", .serialized)
struct MerchantKeyConsistencyTests {
    let a = Account(name: "А", kind: .card, currency: .byn)
    let b = Account(name: "Б", kind: .card, currency: .byn)
    let cafes = FinanceCategory.systemID(for: "cafes")
    let gifts = FinanceCategory.systemID(for: "gifts")
    let day = Date(timeIntervalSince1970: 1_790_000_000)

    func item(_ raw: String, _ account: Account, _ code: Int? = nil) -> FinanceTransaction {
        FinanceTransaction(accountID: account.id, bookedAt: day, amount: Money(minorUnits: -500, currency: .byn),
                           merchantRaw: raw, mcc: code, source: .imported, fingerprint: "покупка")
    }

    @Test("Заголовок, место и пробелы не меняют признаки продавца и канала", arguments: [
        "BANK CARD PAYMENT KAZ ALMATY", "  BANK\tCARD  PAYMENT  KAZ  ALMATY  ",
        "KAZ ALMATY BANK CARD PAYMENT", "Retail GEO TBILISI PAYMENT BY BANK CARD",
        "PAYMENT BY BANK CARD GEO TBILISI", "Оплата банковской картой POL,WARSZAWA",
        " ОПЛАТА   КАРТОЙ: KAZ ALMATY", "Retail KAZ ALMATY Оплата картой",
        "BANK CARD PAYMENT Retail GEO TBILISI", "Retail   BLR MINSK  BANK CARD PAYMENT",
        "CARD PAYMENT KAZ ALMATY", "Оплата по банковской карте GEO TBILISI",
    ])
    func paymentPermutations(prefix: String) async throws {
        let db = try AppDatabase.inMemory()
        let rules = GRDBCategoryRuleRepository(database: db)
        let engine = RuleBasedTransactionCategorizer(repository: rules, builtIn: [])
        for (source, target) in [(a, b), (b, a)] {
            let store = try #require(AlwaysRule.make(for: item("LUNA", source), categoryID: cafes, existing: []))
            let service = try #require(AlwaysRule.make(for: item("LUNA BANK", source), categoryID: gifts, existing: []))
            try await rules.save(store)
            try await rules.save(service)
            for code: Int? in [nil, 5812, 5411] {
                let cases: [(String, String?, Bool)] = [
                    ("INTERNET 123", nil, true), ("MOBILE 456", nil, true), ("SMS 789", nil, true),
                    ("МОБИЛЬНЫЙ БАНК 123", nil, true), ("LUNA 123", "luna", false),
                    ("LUNA BANK", "luna bank", false), ("TRANSFER LUNA", nil, false),
                    ("LUNA…", nil, false), ("123", nil, false),
                ]
                let rows = cases.map { item(prefix + " " + $0.0, target, code) }
                let imported = try await engine.categorize(rows)
                #expect(try await engine.categorizeHistory(rows) == imported)
                for (index, (_, key, channel)) in cases.enumerated() {
                    let row = rows[index]
                    let label = Comment(rawValue: "\(row.merchantRaw), MCC \(String(describing: code))")
                    #expect(AlwaysRule.merchantKey(for: row) == key, label)
                    #expect((AlwaysRule.make(for: row, categoryID: cafes, existing: []) != nil) == (key != nil), label)
                    #expect(UncategorizedReview.groups([row]).first?.merchantKey == key, label)
                    #expect(!QuickReview.channelGroups([row]).isEmpty == channel, label)
                    #expect(HoldMatcher.isChannel(row) == channel, label)
                    #expect(HoldMatcher.isChannel(row, key: MerchantNormalizer.key(row.merchantRaw)) == channel, label)
                    if channel {
                        var hold = row
                        hold.isPending = true
                        hold.fingerprint = "pдругая"
                        #expect(!HoldMatcher.matches(hold: hold, posted: row), label)
                        hold.fingerprint = "pпокупка"
                        #expect(HoldMatcher.matches(hold: hold, posted: row), label)
                    }
                    #expect(store.matches(row) == (key == "luna") && service.matches(row) == (key == "luna bank"), label)
                    let expected = key == "luna" && code != 5411 ? cafes : (key == "luna bank" && code == nil ? gifts : nil)
                    #expect(imported[index].categoryID == expected, label)
                    #expect(imported[index].merchantRaw == row.merchantRaw && imported[index].mcc == code, label)
                    #expect(imported[index].fingerprint == row.fingerprint, label)
                }
            }
            try await rules.delete(store.id)
            try await rules.delete(service.id)
        }
    }

    @Test("Признаки перевода в исходной или очищенной строке запрещают общее правило", arguments: [
        "CARD PAYMENT FROM LUNA", "  Card   payment\tFROM   LUNA ", "BANK CARD PAYMENT\nFROM LUNA",
        "CARD PAYMENT PAYMENT   FROM LUNA", "Оплата картой Перевод LUNA",
        "CARD PAYMENT P2P LUNA", "Оплата картой ПОСТУПЛЕНИЕ  НА  КОНТРАКТ LUNA",
        "Card-Payment: FROM LUNA", "Retail KAZ ALMATY BANK CARD PAYMENT FROM LUNA",
        "CARD PAY MENT FROM LUNA", "BANKCARDPAYMENT FROM LUNA", "CARD PAYMENTFROM LUNA",
        "CARD PAYMENT FR OM LUNA", "Retail KAZ ALMATY CARD PA YMENTF ROM LUNA",
    ])
    func transferPermutations(raw: String) throws {
        for code: Int? in [nil, 5812] {
            let row = item(raw, b, code)
            let rule = try #require(AlwaysRule.make(for: item("LUNA", a), categoryID: cafes, existing: []))
            #expect(AlwaysRule.merchantKey(for: row) == nil)
            #expect(!rule.matches(row) && !CategoryRule.Condition.merchantKey("luna").matches(row))
            #expect(RuleCategorizer(rules: [rule]).apply(to: [row]) == [row])
            #expect(AlwaysRule.affected(by: rule, in: [row]).isEmpty)
            #expect(UncategorizedReview.groups([row], rules: [rule]).first?.canCreateRule == false)
        }
    }

    /// В PDF может исчезнуть любой пробел или появиться разрыв внутри слова.
    /// Меняем только служебную часть, окончание имени сохраняем буквально.
    private func splitVariants(_ phrase: String) -> [String] {
        let compact = phrase.filter { !$0.isWhitespace }
        var result = [phrase, compact, compact.map(String.init).joined(separator: " ")]
        for index in compact.indices.dropFirst() {
            result.append(String(compact[..<index]) + " \t" + compact[index...])
        }
        return result
    }

    @Test("Граница заголовка и комиссии не меняет тип операции, MCC наличных или канал", arguments: [
        "BANK CARD PAYMENT Commission", "CARD PAYMENT Fee", "Оплата картой Комиссия",
        "Оплата по банковской карте Оплата комиссии за",
    ])
    func feeMarkerBoundaries(_ source: String) {
        let rules = RuleCategorizer(rules: BuiltInRules.all)
        let fees = FinanceCategory.systemID(for: "fees")
        for marker in splitVariants(source) {
            let raw = marker + ": SMS 123"
            let payment = item(raw, b, 6011)
            #expect(HoldMatcher.isChannel(payment), "\(raw)")
            #expect(!CashWithdrawals.isCashOperation(payment), "\(raw)")
            #expect(rules.suggest(for: payment)?.categoryID == fees, "\(raw)")
            #expect(AlwaysRule.merchantKey(for: payment) == nil, "\(raw)")
        }
    }

    @Test("Пропуск пробелов в полном маркере перевода не открывает обучение", arguments: [
        "BANK CARD PAYMENT FROM", "CARD PAYMENT P2P", "Оплата картой Перевод",
        "Оплата картой Поступление на контракт",
    ])
    func transferMarkerBoundaries(_ source: String) {
        for marker in splitVariants(source) {
            let raw = marker + " LUNA"
            let payment = item(raw, b)
            #expect(AlwaysRule.merchantKey(for: payment) == nil, "\(raw)")
            #expect(!CategoryRule.Condition.merchantKey("luna").matches(payment), "\(raw)")
        }
    }

    @Test("Общая часть названия не делает покупку комиссией, переводом или каналом", arguments: [
        "BANK CARD PAYMENT COFFEE: LUNA", "CARD PAY MENT FROMAGE LUNA", "CARD PAYMENT FROMAGE LUNA",
        "CARDPAYMENT COMMISSIONER LUNA", "SHOP BANKCARDPAYMENTCOMMISSION: LUNA",
        "Оплатакартой ПЕРЕУЛОК LUNA", "CARDPAYMENT A1 INTERNET 123",
    ])
    func serviceWordInMerchant(_ raw: String) {
        let payment = item(raw, a)
        #expect(!CashWithdrawals.isFee(raw) && !HoldMatcher.isChannel(payment))
        #expect(RuleMerchantDescription(payment).hasHoldName)
        if raw.contains("A1 INTERNET") {
            #expect(AlwaysRule.merchantKey(for: payment) == nil)
        } else {
            #expect(AlwaysRule.merchantKey(for: payment) != nil)
        }
    }

    @Test("Переносы и повторные пробелы не маскируют перевод между своими счетами",
          arguments: ["Оплата картой МЕЖДУ  СВОИМИ\tСЧЕТАМИ LUNA", "CARD PAYMENT FROM   CLIENT CONTRACT LUNA",
                      "Оплата картой на\nсвою   карту LUNA"])
    func ownTransferSpaces(raw: String) {
        for code: Int? in [nil, 4829] {
            let row = item(raw, a, code)
            #expect(AlwaysRule.merchantKey(for: row) == nil)
            #expect(UncategorizedReview.groups([row]).first?.canCreateRule == false)
        }
    }

    @Test("Канал после места в начале строки остаётся каналом и без служебного заголовка",
          arguments: ["KAZ ALMATY INTERNET 123", "  GEO,TBILISI  SMS 123", "POL\tWARSZAWA MOBILE 123"])
    func placeBeforeChannel(raw: String) {
        let row = item(raw, a)
        #expect(AlwaysRule.merchantKey(for: row) == nil)
        #expect(QuickReview.channelGroups([row]).first?.transactions == [row])
        #expect(HoldMatcher.isChannel(row))
        #expect(AlwaysRule.merchantKey(for: item("USA NAILS", b)) == "usa nails")
        #expect(AlwaysRule.merchantKey(for: item("LUNA KAZ ALMATY INTERNET", b)) == "luna")
    }
}
