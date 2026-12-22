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
    func pairsAcrossAccounts() throws {
        let out = transaction(card, -10_000)
        let into = transaction(deposit, 10_000, hours: 30)
        let coffee = transaction(card, -500, "Кофе", hours: 1)
        let pairs = TransferMatcher.pairs(in: [out, coffee, into])
        #expect(pairs == [TransferMatcher.Pair(outgoing: out.id, incoming: into.id)])

        let marked = TransferMatcher.apply(pairs, to: [out, coffee, into])
        #expect(marked.map(\.kind) == [.transfer, .expense, .transfer])
        #expect(marked[0].transferPairID != nil && marked[0].transferPairID == marked[2].transferPairID)
        let totals = try #require(try Totals.byCurrency(marked)[.byn])
        #expect(totals.expense.minorUnits == 500)
        #expect(totals.income.minorUnits == 0)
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

    @Test("Обмен не связывается с зарплатой или процентами без подтверждения суммы")
    func currencyPurchaseEvidence() {
        let salary = transaction(card, 30_000, "Поступление на контракт клиента")
        let savings = transaction(deposit, -30_000, "Перевод на копилку")
        #expect(TransferMatcher.pairs(in: [salary, savings]).isEmpty)
        #expect(TransferMatcher.pairs(in: [salary, OwnTransfers.marked(savings)]).isEmpty)
        let interest = transaction(usd, 200, "Поступление на контракт клиента", currency: .usd)
        var purchase = transaction(card, -30_000, "Payment From Client Contract")
        let actual = transaction(usd, 10_000, "Перевод", currency: .usd, hours: 49)
        #expect(TransferMatcher.pairs(in: [salary, purchase, interest]).isEmpty)
        #expect(TransferMatcher.pairs(in: [OwnTransfers.marked(purchase), interest]).isEmpty)
        purchase.originalAmount = Money(minorUnits: -10_000, currency: .usd)
        let pair = TransferMatcher.Pair(outgoing: purchase.id, incoming: actual.id)
        for out in [purchase, OwnTransfers.marked(purchase)] {
            #expect(TransferMatcher.pairs(in: [interest, out]).isEmpty)
            #expect(TransferMatcher.pairs(in: [actual, out, salary, interest]) == [pair])
            let otherCard = transaction(deposit, -10_000, "Перевод P2P", currency: .usd)
            #expect(TransferMatcher.pairs(in: [out, actual, otherCard]).isEmpty)
            var conflicting = actual
            conflicting.originalAmount = Money(minorUnits: 99, currency: .byn)
            #expect(TransferMatcher.pairs(in: [out, conflicting]).isEmpty)
            let duplicate = transaction(usd, 10_000, currency: .usd)
            #expect(TransferMatcher.pairs(in: [out, actual, duplicate]).isEmpty)
        }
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

    @Test("На разных счетах учитываем конкурента с обеих сторон строго ближе минуты",
          arguments: [false, true], [59, 60, 61])
    func ambiguityBoundary(extraDebit: Bool, seconds: Int) {
        let debit = transaction(card, -500)
        let deposit = transaction(deposit, 500)
        let other = transaction(usd, extraDebit ? -500 : 500, hours: Double(seconds) / 3600)
        let pair = TransferMatcher.Pair(outgoing: debit.id, incoming: deposit.id)
        let expected = seconds < 60 ? [] : [pair]
        #expect(TransferMatcher.pairs(in: [debit, deposit, other]) == expected)
        #expect(TransferMatcher.pairs(in: [other, deposit, debit]) == expected)
    }

    @Test("Уже связанная операция не мешает второй паре на другом счёте")
    func usedCompetitor() {
        let first = transaction(card, -500)
        let second = transaction(card, -500, hours: 2)
        let a = transaction(deposit, 500)
        let b = transaction(usd, 500, hours: 4)
        let pairs = TransferMatcher.pairs(in: [first, second, a, b])
        #expect(pairs == [
            TransferMatcher.Pair(outgoing: first.id, incoming: a.id),
            TransferMatcher.Pair(outgoing: second.id, incoming: b.id),
        ])
    }

    @Test("Пятьсот переводов на одинаковую сумму не теряют порядок и не образуют лишних пар")
    func denseTransfers() {
        let debits = (0..<500).map { _ in transaction(card, -500) }
        let credits = (0..<500).map { _ in transaction(deposit, 500) }
        let pairs = TransferMatcher.pairs(in: debits + credits)
        let expected = zip(debits, credits).map { TransferMatcher.Pair(outgoing: $0.id, incoming: $1.id) }
        #expect(pairs == expected)
    }

    @Test("Проверка отмены не меняет порядок пар и не разрешает неоднозначность на третьем счёте",
          arguments: [false, true])
    func cancellablePairs(thirdAccount: Bool) throws {
        let debits = (0..<40).map { _ in transaction(card, -500) }
        let credits = (0..<40).map { transaction(thirdAccount && $0 == 39 ? usd : deposit, 500) }
        let pool = debits + credits
        let pairs = try TransferMatcher.pairs(in: pool, checkCancellation: Task.checkCancellation)
        #expect(pairs == TransferMatcher.pairs(in: pool))
        #expect(pairs.count == (thirdAccount ? 0 : debits.count))
    }

    @Test("Поиск прекращается внутри разбора 500 × 500 кандидатов на трёх счетах")
    func interruptDenseTransfers() {
        let debits = (0..<500).map { _ in transaction(card, -500) }
        let credits = (0..<500).map { transaction($0 == 499 ? usd : deposit, 500) }
        // Тот же объём подготовки без подходящих пар — точка отсчёта для отмены
        // внутри разбора конкурентов, независимо от скорости машины.
        let unrelated = (0..<500).map { transaction($0 == 499 ? usd : deposit, 501) }
        var preparation = 0
        _ = TransferMatcher.pairs(in: debits + unrelated) { preparation += 1 }
        var checks = 0
        #expect(throws: CancellationError.self) {
            _ = try TransferMatcher.pairs(in: debits + credits) {
                checks += 1
                if checks > preparation + 1 { throw CancellationError() }
            }
        }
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
