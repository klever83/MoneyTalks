import Analytics
import Domain
import Foundation
import StatementImport
import Testing

@Suite("Переводы между своими счетами")
struct TransferMatcherTests {
    let card = Account.ID()
    let deposit = Account.ID()
    let usd = Account.ID()
    let start = Date(timeIntervalSince1970: 1_790_000_000)

    func transaction(
        _ account: Account.ID, _ minorUnits: Int64, _ description: String = "Перевод",
        currency: Currency = .byn, hours: Double = 0, original: Money? = nil
    ) -> FinanceTransaction {
        FinanceTransaction(
            accountID: account,
            bookedAt: start.addingTimeInterval(hours * 3_600),
            amount: Money(minorUnits: minorUnits, currency: currency),
            originalAmount: original,
            merchantRaw: description,
            source: .imported
        )
    }

    @Test("Списание и зачисление на ту же сумму на разных счетах — перевод, в расходы не попадает")
    func pairsAcrossAccounts() {
        let out = transaction(card, -10_000)
        let into = transaction(deposit, 10_000, hours: 30)
        let coffee = transaction(card, -500, "Кофе", hours: 1)
        let pairs = TransferMatcher.pairs(in: [out, coffee, into])
        #expect(pairs == [TransferMatcher.Pair(outgoing: out.id, incoming: into.id)])

        let marked = TransferMatcher.apply(pairs, to: [out, coffee, into])
        #expect(marked.map(\.kind) == [.transfer, .expense, .transfer])
        #expect(marked[0].transferPairID != nil && marked[0].transferPairID == marked[2].transferPairID)
        #expect(Totals.byCurrency(marked)[.byn]?.expense.minorUnits == 500)
        #expect(Totals.byCurrency(marked)[.byn]?.income.minorUnits == 0)
    }

    @Test("Вне окна в три дня пары нет")
    func outsideWindow() {
        let pairs = TransferMatcher.pairs(in: [transaction(card, -10_000), transaction(deposit, 10_000, hours: 80)])
        #expect(pairs.isEmpty)
    }

    @Test("В одном счёте покупка и возврат на ту же сумму — не перевод")
    func refundIsNotTransfer() {
        let pairs = TransferMatcher.pairs(in: [
            transaction(card, -2_500, "Retail BLR MINSK SHOP"),
            transaction(card, 2_500, "Retail BLR MINSK SHOP", hours: 2),
        ])
        #expect(pairs.isEmpty)
    }

    @Test("В одном счёте пара с общим номером документа — перевод (контракт и карта)")
    func sameAccountWithReference() {
        let into = transaction(card, 250_000, "Пополнение контракта 000000-00000-000001")
        let out = transaction(card, -250_000, "Перевод с карты 000000-00000-000001")
        let other = transaction(card, -250_000, "Перевод с карты 000000-00000-000002")
        #expect(TransferMatcher.pairs(in: [into, other, out]) == [TransferMatcher.Pair(outgoing: out.id, incoming: into.id)])
    }

    @Test("Покупка валюты Приорбанка: пара с долларовым контрактом, а не с зарплатой того же дня")
    func currencyPurchaseWithoutRate() {
        // Зарплата пришла на рублёвый контракт и в тот же день целиком ушла на покупку долларов.
        let salary = transaction(card, 302_000, "Поступление на контракт клиента 000000-00000-000001")
        let purchase = transaction(card, -302_000, "Payment From Client Contract 000000-00000-000001", hours: 1)
        let dollars = transaction(usd, 100_000, "Поступление на контракт клиента 000000-00000-000009", currency: .usd, hours: 1)
        #expect(TransferMatcher.pairs(in: [salary, purchase, dollars]) == [
            TransferMatcher.Pair(outgoing: purchase.id, incoming: dollars.id),
        ])
        // При раздельном импорте рублёвое списание уже стало переводом без пары.
        var saved = OwnTransfers.marked(purchase)
        #expect(saved.kind == .transfer)
        #expect(TransferMatcher.pairs(in: [salary, saved, dollars]) == [
            TransferMatcher.Pair(outgoing: saved.id, incoming: dollars.id),
        ])
        #expect(TransferMatcher.pairs(in: [saved, salary]).isEmpty)
        saved.transferDeclined = true
        #expect(TransferMatcher.pairs(in: [saved, dollars]).isEmpty)
        // Та же операция в выписке по счёту.
        let fromAccount = transaction(deposit, -302_000, "Перевод с продажей валюты по списку ПДПП между счетами клиента")
        #expect(TransferMatcher.pairs(in: [fromAccount, dollars]) == [
            TransferMatcher.Pair(outgoing: fromAccount.id, incoming: dollars.id),
        ])
        // Без курса нельзя выбрать одно из двух долларовых зачислений, даже на одном счёте.
        let otherCredit = transaction(usd, 900, "Поступление на контракт клиента", currency: .usd, hours: 2)
        #expect(TransferMatcher.pairs(in: [purchase, dollars, otherCredit]).isEmpty)
        let otherDebit = transaction(card, -2700, "Payment From Client Contract", hours: 2)
        #expect(TransferMatcher.pairs(in: [otherDebit, purchase, dollars]).isEmpty)
        #expect(TransferMatcher.pairs(in: [transaction(card, -100, "Перевод между счетами клиента"), dollars]).isEmpty)
        // Через два дня это уже не та покупка.
        let later = transaction(usd, 100_000, "Поступление на контракт клиента 000000-00000-000009", currency: .usd, hours: 49)
        #expect(TransferMatcher.pairs(in: [purchase, later]).isEmpty)
        // Без покупки валюты разные валюты по-прежнему не сравниваются.
        #expect(TransferMatcher.pairs(in: [transaction(card, -302_000, "Перевод"), dollars]).isEmpty)
    }

    @Test("Обмен валют: сумма в валюте операции совпадает со второй стороной")
    func currencyExchange() {
        let out = transaction(card, -29_500, original: Money(minorUnits: -10_000, currency: .usd))
        let into = transaction(usd, 10_000, currency: .usd, hours: 1)
        #expect(TransferMatcher.pairs(in: [out, into]) == [TransferMatcher.Pair(outgoing: out.id, incoming: into.id)])
        // Без суммы в валюте операции разные валюты не сравнить: пары нет.
        #expect(TransferMatcher.pairs(in: [transaction(card, -29_500), into]).isEmpty)
    }

    @Test("Ближайшая по времени пара выигрывает, равноудалённые на разных счетах не угадываются")
    func closestAndAmbiguous() {
        let out = transaction(card, -5_000)
        let near = transaction(deposit, 5_000, hours: 1)
        let far = transaction(usd, 5_000, hours: 20)
        #expect(TransferMatcher.pairs(in: [out, far, near]) == [TransferMatcher.Pair(outgoing: out.id, incoming: near.id)])

        let twin = transaction(usd, 5_000, hours: 1)
        #expect(TransferMatcher.pairs(in: [out, near, twin]).isEmpty)
    }

    @Test("Два одинаковых перевода между теми же счетами склеиваются оба")
    func repeatedTransfers() {
        let pairs = TransferMatcher.pairs(in: [
            transaction(card, -5_000), transaction(card, -5_000, hours: 2),
            transaction(deposit, 5_000, hours: 1), transaction(deposit, 5_000, hours: 3),
        ])
        #expect(pairs.count == 2)
    }

    @Test("Категория от пользователя, «Это не перевод», удалённые и уже связанные операции не трогаются")
    func skipsLockedDeletedAndPaired() {
        var locked = transaction(card, -10_000)
        locked.categoryLocked = true
        var deleted = transaction(card, -10_000)
        deleted.deletedAt = start
        var paired = transaction(card, -10_000)
        paired.transferPairID = UUID()
        paired.kind = .transfer
        var declined = transaction(card, -10_000)
        declined.transferDeclined = true
        #expect(TransferMatcher.pairs(in: [locked, deleted, paired, declined, transaction(deposit, 10_000)]).isEmpty)
    }

    @Test("Идентификатор пары одинаковый при повторном поиске")
    func stablePairID() {
        let out = transaction(card, -10_000)
        let into = transaction(deposit, 10_000)
        #expect(TransferMatcher.pairs(in: [out, into]).first?.id == TransferMatcher.pairs(in: [into, out]).first?.id)
    }

    @Test("Одна сумма без признаков перевода — не пара: заправка и перевод от друга")
    func sameAmountWithoutTransferSigns() {
        let fuel = transaction(card, -5_000, "Retail BLR MINSK AZS N12")
        let friend = transaction(deposit, 5_000, "Зачисление перевода от физлица", hours: 20)
        #expect(TransferMatcher.pairs(in: [fuel, friend]).isEmpty)
    }

    @Test("MCC покупки исключает перевод, даже если в описании есть «перевод»")
    func purchaseMCC() {
        var out = transaction(card, -5_000, "Оплата перевод ERIP")
        out.mcc = 4900
        #expect(TransferMatcher.pairs(in: [out, transaction(deposit, 5_000, "Перевод", hours: 2)]).isEmpty)
        var p2p = transaction(card, -5_000, "Перевод P2P")
        p2p.mcc = 4829
        #expect(TransferMatcher.pairs(in: [p2p, transaction(deposit, 5_000, "Перевод", hours: 2)]).count == 1)
    }

    @Test("Покупка и возврат с общим номером документа в одном счёте — не перевод")
    func refundWithSharedReference() {
        let pairs = TransferMatcher.pairs(in: [
            transaction(card, -2_500, "Retail BLR MINSK SHOP RRN 123456789012"),
            transaction(card, 2_500, "Credit BLR MINSK SHOP RRN 123456789012", hours: 2),
        ])
        #expect(pairs.isEmpty)
    }

    @Test("Комиссия за перевод — не сторона перевода")
    func transferFee() {
        let pairs = TransferMatcher.pairs(in: [
            transaction(card, -100, "Комиссия за перевод P2P"),
            transaction(deposit, 100, "Перевод P2P", hours: 1),
        ])
        #expect(pairs.isEmpty)
        // «NO FEE» у Приорбанка — не комиссия.
        #expect(TransferMatcher.pairs(in: [
            transaction(card, -100, "CH Debit BLR MINSK P2P SDBO NO FEE"),
            transaction(deposit, 100, "CH Payment BLR MINSK P2P SDBO NO FEE", hours: 1),
        ]).count == 1)
    }
}
