import Domain
import Foundation
@testable import StatementImport
import Testing

@Suite("Операции в обработке")
struct HoldMatcherTests {
    let account = Account(name: "БНБ", kind: .card, currency: .byn)
    let day: TimeInterval = 86_400
    let start = Date(timeIntervalSince1970: 1_790_000_000)

    func transaction(
        _ minorUnits: Int64, _ merchant: String, days: Double = 0, pending: Bool = false,
        original: Money? = nil, fingerprint: String? = nil
    ) -> FinanceTransaction {
        FinanceTransaction(
            accountID: account.id,
            bookedAt: start.addingTimeInterval(days * day),
            amount: Money(minorUnits: minorUnits, currency: .byn),
            originalAmount: original,
            merchantRaw: merchant,
            source: .imported,
            importBatchID: UUID(),
            fingerprint: fingerprint,
            isPending: pending
        )
    }

    @Test("Проведённая операция заменяет холд с той же суммой, сначала с тем же описанием")
    func replaces() {
        let coffee = transaction(-500, "COFFEE", pending: true)
        let shop = transaction(-500, "SHOP", days: 0.1, pending: true)
        let postedShop = transaction(-500, "SHOP", days: 2)
        let postedCoffee = transaction(-500, "COFFEE", days: 3)
        let resolution = HoldMatcher.resolve(
            new: [postedShop, postedCoffee], existing: [coffee, shop], statementFingerprints: [], period: nil
        )
        #expect(resolution.replaced == [postedShop.id: shop, postedCoffee.id: coffee])
        #expect(resolution.cancelled.isEmpty && resolution.alreadyPosted.isEmpty)
    }

    @Test("При отложенной строке только исходная точная пара независима от спора",
          arguments: [false, true])
    func deferredAndExactPairs(reverse: Bool) {
        let direct = transaction(-700, "LUNA", pending: true, fingerprint: "ph:first")
        let reconstructed = transaction(-700, "NOVA", pending: true, fingerprint: "ph:second")
        let other = transaction(-700, "METRO 123", pending: true, fingerprint: "ph:third")
        let posted = transaction(-700, "LUNA", fingerprint: "h:first")
        let restored = transaction(-700, "NOVA", fingerprint: "h:second")
        let separate = transaction(-700, "METRO 456", fingerprint: "h:fourth")
        let holds = [direct, reconstructed, other]
        let postings = [separate, restored, posted]
        let result = HoldMatcher.resolve(
            new: reverse ? holds : postings, existing: reverse ? postings : holds,
            statementFingerprints: [], period: DateInterval(start: start, duration: 60 * day),
            hasDeferredRows: true, exactOnly: [reverse ? reconstructed.id : restored.id]
        )
        #expect(result.cancelled.isEmpty)
        if reverse {
            #expect(result.alreadyPosted == [direct.id])
            #expect(result.deferred == [reconstructed.id])
        } else {
            #expect(result.replaced == [posted.id: direct])
            #expect(result.deferred == [restored.id])
        }
    }

    @Test("Отмена прерывает сравнение холдов и проведений в обоих направлениях даже без совпадений",
          arguments: [false, true], [false, true])
    func interruptMatching(older: Bool, incomplete: Bool) {
        let holds = (0..<128).map { _ in transaction(-500, "Магазин", pending: true) }
        let posted = (0..<128).map { _ in transaction(-500, "Кафе") }
        var checks = 0
        #expect(throws: CancellationError.self) {
            _ = try HoldMatcher.resolve(
                new: older ? holds : posted, existing: older ? posted : holds,
                statementFingerprints: [], period: nil, incomplete: incomplete
            ) {
                checks += 1
                if checks == 10 { throw CancellationError() }
            }
        }
    }

    @Test("Сумма в валюте счёта при проведении изменилась: холд узнаётся по сумме покупки")
    func originalAmount() {
        let euro = Money(minorUnits: -1_000, currency: Currency(code: "EUR"))
        let hold = transaction(-3_510, "SHOP", pending: true, original: euro)
        let posted = transaction(-3_498, "SHOP", days: 1, original: euro)
        let resolution = HoldMatcher.resolve(new: [posted], existing: [hold], statementFingerprints: [], period: nil)
        #expect(resolution.replaced[posted.id] == hold)
    }

    @Test("Не холд, другой знак или дата вне окна — не замена")
    func mismatches() {
        let hold = transaction(-500, "SHOP", pending: true)
        let refund = transaction(500, "SHOP", days: 1)
        let late = transaction(-500, "SHOP", days: 20)
        let early = transaction(-500, "SHOP", days: -2)
        let resolution = HoldMatcher.resolve(
            new: [refund, late, early], existing: [hold, transaction(-500, "SHOP")], statementFingerprints: [], period: nil
        )
        #expect(resolution.replaced.isEmpty)
    }

    @Test("Покупка в другом месте не заменяет холд и не скрывает его при обратном импорте")
    func differentMerchants() {
        var hold = transaction(-500, "CAFE", pending: true)
        hold.note = "личная заметка"
        let pharmacy = transaction(-500, "PHARMACY", days: 1)
        #expect(HoldMatcher.resolve(new: [pharmacy], existing: [hold], statementFingerprints: [], period: nil).replaced.isEmpty)
        #expect(HoldMatcher.resolve(new: [hold], existing: [pharmacy], statementFingerprints: [], period: nil).alreadyPosted.isEmpty)
        let shop = transaction(-500, "SHOP 24", pending: true)
        #expect(!HoldMatcher.matches(hold: shop, posted: transaction(-500, "SHOP 99")))
        let same = transaction(-500, "SHOP24", fingerprint: "h:purchase")
        let spaced = transaction(-500, "SHOP 24", pending: true, fingerprint: "ph:purchase")
        #expect(HoldMatcher.matches(hold: spaced, posted: same))
        #expect(HoldMatcher.matches(hold: shop, posted: transaction(-500, " shop  24 ")))
        var other = transaction(-500, "CAFE")
        hold.mcc = 5812
        other.mcc = 5912
        #expect(!HoldMatcher.matches(hold: hold, posted: other))
        #expect(!HoldMatcher.matches(hold: transaction(-500, "", pending: true), posted: transaction(-500, "")))
    }

    @Test("При изменении границ слов или типа операции для переноса ответа нужен точный отпечаток", arguments: [
        ("LUNA", "LU NA"), ("AT M LUNA", "ATM LUNA"), ("ATM LUNA", "ATM LUNA"),
        ("P2 P LUNA", "P2P LUNA"), ("Оплатакартой INTERNET 123", "Оплата картой INTERNET 123"),
    ])
    func uncertainDecision(before: String, after: String) {
        var hold = transaction(-700, before, pending: true, fingerprint: "ph:one")
        hold.mcc = 5812
        hold.categoryLocked = true
        hold.categoryID = FinanceCategory.ID()
        hold.note = "Только эта покупка"
        var next = transaction(-700, after, days: 1, fingerprint: "h:two")
        #expect(HoldMatcher.sameDetails(hold: hold, posted: next))
        #expect(!HoldMatcher.matches(hold: hold, posted: next))
        next.fingerprint = nil
        let plan = HoldMatcher.resolve(new: [next], existing: [hold], statementFingerprints: [], period: nil)
        #expect(plan.replaced.isEmpty)
        plan.applyDecisions(to: &next)
        #expect(next.categoryID == nil && next.note.isEmpty && next.holdDecisionSource == nil)

        var exact = transaction(-700, after, fingerprint: "h:one")
        #expect(HoldMatcher.matches(hold: hold, posted: exact))
        exact.mcc = 9999
        #expect(!HoldMatcher.matches(hold: hold, posted: exact))
        exact.mcc = nil
        exact.accountID = Account.ID()
        #expect(!HoldMatcher.matches(hold: hold, posted: exact))
    }

    @Test("Результат сверки не заменяет более позднюю категорию и заметку проведения")
    func independentDecision() throws {
        var hold = transaction(-700, " LUNA ", pending: true)
        hold.mcc = 5812
        hold.categoryLocked = true
        hold.categoryID = FinanceCategory.ID()
        hold.note = "Заметка холда"
        var posted = transaction(-700, "lUna", days: 1)
        let plan = HoldMatcher.resolve(new: [posted], existing: [hold], statementFingerprints: [], period: nil)
        try #require(plan.replaced[posted.id] == hold)
        posted.note = "Новая заметка"
        var chosen = posted.applying(CategoryEvidence(
            categoryID: FinanceCategory.ID(), reason: .user, ruleID: CategoryRule.ID(),
            rulesVersion: nil, userConfirmed: true
        ))
        let original = chosen
        plan.applyDecisions(to: &chosen)
        #expect(chosen == original)
        plan.applyDecisions(to: &posted)
        #expect(posted.categoryID == hold.categoryID && posted.note == original.note)
    }

    @Test("Утрата разделителя в проведении не разрешает обучение на канале", arguments: [false, true])
    func holdWasChannel(confirmed: Bool) throws {
        var hold = transaction(-700, "Оплата картой INTERNET 123", pending: true, fingerprint: "ph:exact")
        if confirmed {
            hold.categoryID = FinanceCategory.ID()
            hold.categoryLocked = true
        }
        var posted = transaction(-700, "Оплатакартой INTERNET 123", fingerprint: "h:exact")
        // Даже до встречи с холдом слитное описание не должно обучать правило.
        try #require(HoldMatcher.isChannel(hold) && HoldMatcher.isChannel(posted))
        #expect(RuleMerchantKey(posted) == nil)
        let plan = HoldMatcher.resolve(new: [posted], existing: [hold], statementFingerprints: [], period: nil)
        plan.applyDecisions(to: &posted)
        #expect(posted.categoryID == hold.categoryID && posted.categoryLocked == confirmed)
        #expect(HoldMatcher.isChannel(posted) && RuleMerchantKey(posted) == nil)
        // В старой выписке буквальное имя совпадает уже с проведением.
        // Оба варианта канала требуют точного совпадения.
        let other = transaction(-700, posted.merchantRaw, days: -1, pending: true, fingerprint: "ph:other")
        let older = HoldMatcher.resolve(new: [other], existing: [posted], statementFingerprints: [], period: nil)
        #expect(older.alreadyPosted.isEmpty)
        posted.categoryID = nil
        #expect(posted.holdDecisionSource == nil && HoldMatcher.isChannel(posted))
        #expect(RuleMerchantKey(posted) == nil)
    }

    @Test("Равнозначные кандидаты не зависят от порядка строк")
    func ambiguous() {
        let a = transaction(-500, "SHOP", pending: true)
        let b = transaction(-500, "SHOP", pending: true)
        let first = transaction(-500, "SHOP", days: 1)
        let second = transaction(-500, "SHOP", days: 1)
        #expect(HoldMatcher.pairs([a, b], [first]).isEmpty)
        #expect(HoldMatcher.pairs([b, a], [first]).isEmpty)
        #expect(HoldMatcher.pairs([a], [first, second]).isEmpty)
    }

    @Test("Канал без получателя не устанавливает связь. Два одинаковых платежа различаются отпечатками")
    func channelAndDuplicates() {
        let channel = transaction(-500, "MOBILE BANK", pending: true)
        #expect(!HoldMatcher.matches(hold: channel, posted: transaction(-500, "MOBILE BANK")))
        let a = transaction(-500, "SHOP", pending: true, fingerprint: "ph:1")
        let b = transaction(-500, "SHOP", pending: true, fingerprint: "ph:2")
        let first = transaction(-500, "SHOP", fingerprint: "h:1")
        let second = transaction(-500, "SHOP", fingerprint: "h:2")
        let result = HoldMatcher.resolve(new: [second, first], existing: [a, b], statementFingerprints: [], period: nil)
        #expect(result.replaced == [first.id: a, second.id: b])
    }

    @Test("Название банка и заголовок оплаты картой сами по себе не означают платёжный канал",
          arguments: ["LUNA BANK", "BANK CARD PAYMENT LUNA", "Retail KAZ ALMATY BANK CARD PAYMENT LUNA"])
    func merchantIsNotChannel(_ name: String) {
        let item = transaction(-700, name)
        #expect(!HoldMatcher.isChannel(item))
        #expect(!HoldMatcher.isChannel(item, key: MerchantNormalizer.key(name)))
    }

    @Test("MCC наличных не заменяет точный отпечаток канала в обоих порядках импорта",
          arguments: [
              "MOBILE BANK", "INTERNET BANK", "SMS BANK", "Мобильный банк", MerchantNormalizer.bsbDescription,
              "MOBILEBANK", "Оплата через INTERNET BANK 123", "Оплата банковской картой INTERNET 123",
              MerchantNormalizer.bsbDescription + " SMS BANK 321", "Оплата через МОБИЛЬНЫЙ БАНК 456",
              "Retail KAZ ALMATY Оплата банковской картой INTERNET 123", "Retail GEO TBILISI Оплата картой SMS 456",
          ], [6010, 6011])
    func channelCashMCC(_ name: String, _ mcc: Int) {
        var hold = transaction(-700, name, pending: true, fingerprint: "ph:hold")
        hold.mcc = mcc
        hold.confirmOwnTransfer()
        #expect(HoldMatcher.isChannel(hold))
        #expect(HoldMatcher.isChannel(hold, key: MerchantNormalizer.key(name)))
        var neighbor = transaction(-700, name, days: 1, fingerprint: "h:other")
        for code in [nil, mcc] {
            neighbor.mcc = code
            #expect(HoldMatcher.isChannel(neighbor))
            let newer = HoldMatcher.resolve(
                new: [neighbor], existing: [hold], statementFingerprints: ["h:other"], period: nil
            )
            let older = HoldMatcher.resolve(
                new: [hold], existing: [neighbor], statementFingerprints: ["ph:hold"], period: nil
            )
            let partial = HoldMatcher.resolve(
                new: [neighbor], existing: [hold], statementFingerprints: ["h:other"], period: nil, incomplete: true
            )
            #expect(newer.replaced.isEmpty)
            #expect(older.alreadyPosted.isEmpty)
            #expect(partial.deferred.isEmpty)
        }

        // Отсутствие MCC не мешает совпадению, но два разных кода несовместимы.
        var exact = transaction(-700, name, fingerprint: "h:hold")
        #expect(HoldMatcher.matches(hold: hold, posted: exact))
        let repeated = HoldMatcher.resolve(
            new: [hold], existing: [exact], statementFingerprints: ["ph:hold"], period: nil
        )
        #expect(repeated.alreadyPosted == [hold.id])
        exact.mcc = mcc
        #expect(HoldMatcher.matches(hold: hold, posted: exact))
        exact.mcc = 5411
        #expect(!HoldMatcher.matches(hold: hold, posted: exact))
    }

    @Test("Заголовок платежа и номер без имени не разрешают перенос заметки без точного отпечатка",
          arguments: ["BANK CARD PAYMENT 123", "BANKCARDPAYMENT 123", "BANK CARDPAYMENT 123",
                      "CARD PAY MENT 123", "Оплатакартой 123", "BANKCARDPAYMENT KAZ ALMATY 123",
                      "BANKCARDPAYMENT123", "ОплатаКартой456", "BANKCARDPAYMENT Commission: 123"])
    func numericPaymentHeader(_ raw: String) {
        var hold = transaction(-700, raw, pending: true, fingerprint: "ph:first")
        hold.note = "Личная заметка"
        hold.categoryLocked = true
        hold.categoryID = FinanceCategory.systemID(for: "gifts")
        let posted = transaction(-700, raw, days: 1, fingerprint: "h:second")
        #expect(RuleMerchantKey(hold) == nil)
        #expect(HoldMatcher.relation(hold: hold, posted: posted) == .review)
        let forward = HoldMatcher.resolve(new: [posted], existing: [hold], statementFingerprints: [], period: nil)
        let reverse = HoldMatcher.resolve(new: [hold], existing: [posted], statementFingerprints: [], period: nil)
        #expect(forward.replaced.isEmpty && forward.deferred == [posted.id])
        #expect(reverse.alreadyPosted.isEmpty && reverse.deferred == [hold.id])
        let exact = transaction(-700, raw, fingerprint: "h:first")
        #expect(HoldMatcher.relation(hold: hold, posted: exact) == .exact)
    }

    @Test("Разные номера поездок и разные имена не становятся одной покупкой из-за заголовка",
          arguments: [("123", "456"), ("METRO 123", "METRO 456"), ("LUNA", "LUNA BANK"), ("LUNA", "NOVA")])
    func independentHeaderPayments(_ first: String, _ other: String) {
        let hold = transaction(-700, "BANKCARDPAYMENT " + first, pending: true)
        let next = transaction(-700, "BANK CARD PAY MENT " + other, days: 1)
        #expect(HoldMatcher.relation(hold: hold, posted: next) == .independent)
        let plan = HoldMatcher.resolve(new: [next], existing: [hold], statementFingerprints: [], period: nil)
        #expect(plan.replaced.isEmpty && plan.deferred.isEmpty)
    }

    @Test("Только полный известный заголовок с названием канала исключает ключ при слипшихся словах")
    func joinedPaymentHeaders() {
        let channels = [
            "Оплатакартой INTERNET 123", "ОПЛАТАБАНКОВСКОЙ КАРТОЙ SMS 456",
            "Оплата побанковскойкарте MOBILE 123", "BANKCARD PAYMENT KAZ ALMATY INTERNET 123",
            "Retail GEO TBILISI CARDPAYMENT SMS 123", "PaymentByBankCard MOBILE 123",
            "Комиссия: Оплатакартой INTERNET 123", "ОплатаКартойINTERNET123",
            "BANKCARDPAYMENTMOBILEBANK", "Оп лата кар тойИНТЕРНЕТ 123",
            "Оплатакартой INTERNET 123 BLR MINSK", "BANKCARDPAYMENTMOBILE456 KAZ ALMATY",
            "Комиссия: Оплатакартой INTERNET 123 GEO TBILISI",
        ]
        for description in channels {
            let item = transaction(-700, description)
            #expect(HoldMatcher.isChannel(item), "\(description)")
            #expect(RuleMerchantKey(item) == nil)
        }
        for merchant in ["A1 INTERNET", "INTERNET123", "CARDPAYMENT LUNA", "Магазин Оплатакартой INTERNET",
                         "Оплатакартой A1 INTERNET", "CARDPAYMENTS INTERNET", "NOVA BANK",
                         "Оплатакартой A1 INTERNET 123 BLR MINSK", "BANKCARDPAYMENT LUNA KAZ ALMATY"] {
            let item = transaction(-700, merchant)
            #expect(!HoldMatcher.isChannel(item), "\(merchant)")
        }
    }

    @Test("Перестановки пробелов в известных фразах не открывают обучение при первом проведении",
          arguments: ["Оплата картой INTERNET 123", "BANK CARD PAYMENT MOBILE 456",
                      "ОПЛАТА ПО БАНКОВСКОЙ КАРТЕ ИНТЕРНЕТ 123"])
    func channelWordBoundaries(_ source: String) {
        let words = source.split(separator: " ")
        for mask in 0..<(1 << (words.count - 1)) {
            var name = String(words[0])
            for index in 1..<words.count {
                if mask & (1 << (index - 1)) != 0 { name += "  " }
                name += words[index]
            }
            let item = transaction(-700, name)
            #expect(HoldMatcher.isChannel(item), "\(name)")
            #expect(RuleMerchantKey(item) == nil, "\(name)")
            for marker in ["Комиссия: ", "Commission: "] {
                let fee = transaction(-700, marker + name)
                #expect(HoldMatcher.isChannel(fee), "\(marker)\(name)")
                #expect(RuleMerchantDescription(fee).isSeparateFee)
            }
        }
    }

    @Test("Канал в любом из описаний требует отпечатка даже при разнице в один пробел", arguments: [
        ("MOBILEBANK", "MOBILE BANK"),
        ("Оплатакартой INTERNET 123", "Оплата картой INTERNET 123"),
        ("Комиссия: Оплатакартой SMS 123", "Комиссия: Оплата картой SMS 123"),
        ("BANKCARDPAYMENT Commission: SMS 123", "BANK CARD PAYMENT Commission: SMS 123"),
    ])
    func channelWhitespace(joined: String, spaced: String) {
        var compact = transaction(-700, joined, pending: true)
        compact.mcc = 6011
        #expect(!HoldMatcher.matches(hold: compact, posted: transaction(-700, spaced, days: 1)))
        var channel = transaction(-700, spaced, pending: true)
        channel.mcc = 6011
        #expect(!HoldMatcher.matches(hold: channel, posted: transaction(-700, joined, days: 1)))
    }

    @Test("Комиссия за канал требует исходного отпечатка даже при совпадающих реквизитах", arguments: [
        "Комиссия: MOBILE BANK", "Комиссия за INTERNET BANK 456", "Оплата комиссии за МОБИЛЬНЫЙ БАНК",
        "Fee: MOBILE BANK", "Commission: INTERNET BANK", "Комиссия: BANK CARD PAYMENT KAZ ALMATY INTERNET 123",
        "Fee: Оплата картой GEO TBILISI SMS 123", "Commission: KAZ ALMATY INTERNET 123",
        "Retail KAZ ALMATY Commission: SMS 123", "Оплата картой Fee: INTERNET 123",
        "BANK CARD PAYMENT GEO TBILISI Комиссия: SMS 456", "Оплата комиссии: KAZ ALMATY INTERNET 123",
        "Комиссия: Оплата картой GEO TBILISI SMS 123", "Commission: MOB ILE BANK",
        "Оплата комиссии за — GEO TBILISI SMS 123", "Commission: MOBILE BANK P2P NO FEE",
        "BANKCARDPAYMENT Commission: SMS 123", "BANK CARDPAYMENT Fee: INTERNET 123 BLR MINSK",
        "Оплатакартой KAZ ALMATY Комиссия: SMS 123", "Retail GEO TBILISI CARDPAYMENT Commission: SMS 123",
        "BANKCARDPAYMENT Commission: SMS123", "Оплатакартой Комиссия: KAZ ALMATY SMS123",
        "BANKCARDPAYMENTCOMMISSION: SMS 123", "CARD PAY MENTFEE: INTERNET 456",
        "ОплатаКартойКомиссия: SMS 123", "BANK CARDPAYMENT Com mission: MOBILE BANK",
        "BANK CARD PAYMENT Fee: INTERNET123 BLR MINSK", "Комиссия: BANKCARDPAYMENT SMS123",
    ], [-700, 700] as [Int64])
    func feeChannel(_ name: String, amount: Int64) {
        for code: Int? in [nil, 5812, 6011] {
            var hold = transaction(amount, name, pending: true, fingerprint: "ph:hold")
            hold.note = "Только для выбранной комиссии"
            hold.mcc = code
            let other = transaction(amount, name, days: 1, fingerprint: "h:next")
            #expect(CashWithdrawals.isFee(name))
            #expect(HoldMatcher.isChannel(hold))
            #expect(HoldMatcher.isChannel(hold, key: MerchantNormalizer.key(name)))
            #expect(HoldMatcher.sameDetails(hold: hold, posted: other))
            #expect(!HoldMatcher.matches(hold: hold, posted: other))
            let forward = HoldMatcher.resolve(new: [other], existing: [hold], statementFingerprints: [], period: nil)
            let reverse = HoldMatcher.resolve(new: [hold], existing: [other], statementFingerprints: [], period: nil)
            let partial = HoldMatcher.resolve(
                new: [other], existing: [hold], statementFingerprints: [], period: nil, incomplete: true
            )
            #expect(forward.replaced.isEmpty && reverse.alreadyPosted.isEmpty && partial.deferred.isEmpty)
            var exact = transaction(amount, name, fingerprint: "h:hold")
            let matched = HoldMatcher.resolve(new: [exact], existing: [hold], statementFingerprints: [], period: nil)
            matched.applyDecisions(to: &exact)
            #expect(exact.note == hold.note)
            if code != nil {
                exact.mcc = 5411
                #expect(!HoldMatcher.matches(hold: hold, posted: exact))
            }
        }
    }

    @Test("Комиссия за услугу конкретного банка сама по себе не означает платёжный канал",
          arguments: ["Комиссия: БАНК NOVA", "Fee: LUNA BANK", "Commission: NOVA INTERNET",
                      "BANKCARDPAYMENT Fee: LUNA BANK", "ОплатаКартой Commission: NOVA INTERNET",
                      "BANKCARDPAYMENT Fee: NOVA INTERNET123", "Комиссия: INTERNET123"])
    func feeForMerchant(_ name: String) {
        let hold = transaction(-700, name, pending: true)
        #expect(!HoldMatcher.isChannel(hold))
        #expect(HoldMatcher.matches(hold: hold, posted: transaction(-700, name, days: 1)))
    }

    @Test("Пометка об отсутствии комиссии не мешает узнать канал и перевод на свою карту",
          arguments: ["NO FEE", "NO   FEE:", "No Commission:", "NO   COMMISSION :",
                      "BANKCARDPAYMENTNO FEE:", "CARD PAY MENT N O COMMISSION:", "ОплатакартойNO COMMISSION:"])
    func channelWithoutFee(_ marker: String) {
        let name = "\(marker) MOBILE BANK перевод на свою карту"
        let debit = transaction(-700, name)
        var credit = transaction(700, "Перевод между своими счетами")
        credit.accountID = Account.ID()
        #expect(!CashWithdrawals.isFee(name) && !RuleMerchantDescription(debit).isSeparateFee)
        #expect(OwnTransfers.matches(debit))
        #expect(TransferMatcher.pairs(in: [debit, credit]).count == 1)
        #expect(HoldMatcher.isChannel(debit))
    }

    @Test("Снятие без ключа магазина сопоставляется по MCC или по признаку банкомата в описании")
    func cashWithoutMerchant() {
        var numeric = transaction(-700, "123", pending: true)
        numeric.mcc = 6011
        #expect(HoldMatcher.matches(hold: numeric, posted: transaction(-700, "123", days: 1)))
        let atm = transaction(-700, "ATM 123", pending: true)
        #expect(HoldMatcher.matches(hold: atm, posted: transaction(-700, "ATM 123", days: 1)))
    }

    @Test("Числовой продавец с тем же отпечатком не удваивает списание в обоих порядках импорта")
    func numericMerchant() {
        var hold = transaction(-500, "777", pending: true, fingerprint: "ph:777")
        var posted = transaction(-500, "777", fingerprint: "h:777")
        hold.mcc = 5411
        posted.mcc = 5411
        let forward = HoldMatcher.resolve(new: [posted], existing: [hold], statementFingerprints: ["h:777"], period: nil)
        let reverse = HoldMatcher.resolve(new: [hold], existing: [posted], statementFingerprints: ["ph:777"], period: nil)
        #expect(forward.replaced[posted.id] == hold)
        #expect(reverse.alreadyPosted == [hold.id])
    }

    @Test("Холд, которого нет в выписке спустя месяц, отменён; свежий и всё ещё в обработке остаются")
    func cancels() {
        let old = transaction(-500, "OLD", pending: true, fingerprint: "ph:old")
        let stillPending = transaction(-700, "STILL", pending: true, fingerprint: "ph:still")
        let fresh = transaction(-900, "FRESH", days: 20, pending: true, fingerprint: "ph:fresh")
        let period = DateInterval(start: start.addingTimeInterval(-day), end: start.addingTimeInterval(40 * day))
        let resolution = HoldMatcher.resolve(
            new: [], existing: [old, stillPending, fresh], statementFingerprints: ["ph:still"], period: period
        )
        #expect(resolution.cancelled == [old])

        // Выписка не покрывает дату холда: судить о нём нельзя.
        let later = DateInterval(start: start.addingTimeInterval(day), end: start.addingTimeInterval(40 * day))
        #expect(HoldMatcher.resolve(new: [], existing: [old], statementFingerprints: [], period: later).cancelled.isEmpty)
    }

    @Test("Холд старой выписки, уже сохранённый проведённым, не импортируется")
    func alreadyPosted() {
        let posted = transaction(-500, "SHOP", days: 1)
        let hold = transaction(-500, "SHOP", pending: true)
        let manual = FinanceTransaction(
            accountID: account.id, bookedAt: start, amount: Money(minorUnits: -800, currency: .byn),
            merchantRaw: "Рынок", source: .manual
        )
        let manualHold = transaction(-800, "MARKET", pending: true)
        let resolution = HoldMatcher.resolve(
            new: [hold, manualHold], existing: [posted, manual], statementFingerprints: [], period: nil
        )
        // Ручная операция с той же суммой — не проведённый холд.
        #expect(resolution.alreadyPosted == [hold.id])
    }

    @Test("Пересекающиеся выписки с одинаковыми суммами в соседние дни: холды не путаются с соседними операциями")
    func overlappingStatements() {
        // Выписка за 1–12: холд метро 12-го и проведённая поездка 11-го. Выписка за 1–13 показывает их
        // так же и добавляет проведённую поездку 13-го и новый холд 12-го чуть раньше.
        let hold = transaction(-90, "METRO", days: 11, pending: true, fingerprint: "ph:hold")
        let postedYesterday = transaction(-90, "METRO", days: 10, fingerprint: "h:posted")
        let newPosted = transaction(-90, "METRO", days: 12)
        let newHold = transaction(-90, "METRO", days: 11, pending: true)
        let resolution = HoldMatcher.resolve(
            new: [newPosted, newHold],
            existing: [hold, postedYesterday],
            statementFingerprints: ["ph:hold", "h:posted"],
            period: DateInterval(start: start, end: start.addingTimeInterval(13 * day))
        )
        // Холд всё ещё в обработке: соседняя поездка его не проводит.
        #expect(resolution.replaced.isEmpty)
        // Вчерашняя поездка есть в этой же выписке: новый холд — другая операция.
        #expect(resolution.alreadyPosted.isEmpty)
        #expect(resolution.cancelled.isEmpty)
    }
}
