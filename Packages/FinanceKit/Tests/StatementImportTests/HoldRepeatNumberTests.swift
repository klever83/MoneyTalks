import Domain
import Foundation
import StatementImport
import Testing

@Suite("БНБ. Повторы при смене статуса одной из одинаковых покупок")
struct HoldRepeatNumberTests {
    let bnb = BankInfo(id: "by.bnb", name: "БНБ-Банк", country: "BY")
    let card = Account(name: "Карта", kind: .card, currency: .byn, bankID: "by.bnb")
    let day = DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: ExchangeRateKey.minsk,
                             year: 2026, month: 10, day: 2).date!

    private func shop(_ hour: Int, _ mcc: Int, pending: Bool = false) -> ParsedRow {
        var item = ParsedRow(bookedAt: day.addingTimeInterval(TimeInterval(hour * 3_600)),
                             amount: Money(minorUnits: -500, currency: .byn), description: "SHOP",
                             mcc: mcc, isPending: pending)
        item.pageDetail = item.description
        return item
    }

    private func plan(_ rows: [ParsedRow], saved: [FinanceTransaction], incomplete: Bool = false) -> ImportPlan {
        let input = ParsedStatement(accountHint: AccountHint(currency: .byn),
                                    period: DateInterval(start: day, duration: 86_400), rows: rows,
                                    warnings: incomplete ? [.init(reason: .uncertainText(words: 1))] : [])
        return ImportPlanner.plan(
            statement: input, bank: bnb, account: card, isNewAccount: false,
            existingFingerprints: Set(saved.compactMap(\.fingerprint)), existingAccounts: [card],
            earliestTransactionDate: saved.map(\.bookedAt).min(), recentTransactions: saved,
            accountTransactions: saved, walletName: "Наличные"
        )
    }

    @Test("При частичном проведении остаются соседние холды и отдельная новая покупка", arguments: [false, true])
    func partialClearing(reverse: Bool) throws {
        let first = shop(13, 5411, pending: true)
        let second = shop(13, 5812, pending: true)
        // Два разных MCC в одну секунду. Банк провёл первую покупку,
        // оставив остальные в обработке. Номер оставшейся строки мог измениться.
        for count in 1...3 {
            let pending = Array(repeating: second, count: count)
            let old = [first] + pending
            var saved = plan(reverse ? Array(old.reversed()) : old, saved: []).newTransactions
            let i = try #require(saved.firstIndex { $0.mcc == 5411 })
            saved[i].note = "Только продукты"
            let purchase = shop(13, 5411)
            for extra in [[], [shop(13, 5999, pending: true)]] {
                let rows = reverse ? [purchase] + pending + extra : extra + pending + [purchase]
                let partial = plan(rows, saved: saved)
                #expect(partial.supersededHolds == [saved[i].id])
                let expectedCodes = [5411] + extra.compactMap(\.mcc)
                #expect(partial.newTransactions.compactMap(\.mcc).sorted() == expectedCodes)
                #expect(partial.newTransactions.first { $0.mcc == 5411 }?.note == saved[i].note)
                var current = saved.filter { !partial.supersededHolds.contains($0.id) }
                current += partial.transactionsToSave
                #expect(current.filter(\.isPending).count == count + extra.count)
                let balance = current.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
                let expectedBalance = -500 * Int64(count + 1 + extra.count)
                #expect(balance == expectedBalance)
                #expect(!plan(rows, saved: current).hasChanges)
            }
        }
    }

    @Test("В повторной выписке у холда исчезла сумма в валюте покупки или MCC", arguments: [false, true])
    func missingDetails(currency: Bool) {
        let payment = shop(13, 5411)
        let first = shop(13, 5411, pending: true)
        var second = shop(13, 5812, pending: true)
        var updated = second
        if currency {
            second.originalAmount = Money(minorUnits: -150, currency: Currency(code: "USD"))
        } else {
            updated.mcc = nil
        }
        let recent = plan([payment], saved: []).newTransactions
        let older = plan([first, second], saved: recent)
        let replay = plan([payment, updated], saved: recent + older.transactionsToSave)
        #expect(!replay.hasChanges && replay.duplicates == 2)
    }

    @Test("После отката первой партии холд из неполной выписки остаётся в единственном числе")
    func rollbackEarlierHold() {
        let saved = plan([shop(13, 5411, pending: true)], saved: []).newTransactions
        let rows = [shop(13, 5411), shop(13, 5812, pending: true)]
        let partial = plan(rows, saved: saved, incomplete: true)
        #expect(partial.newTransactions.map(\.mcc) == [5812])
        // После отката первой партии осталась только вторая блокировка.
        let full = plan(rows, saved: partial.transactionsToSave)
        #expect(full.newTransactions.map(\.mcc) == [5411])
        #expect(full.duplicates == 1)
    }

    @Test("Порядок проведений не меняет номер оставшегося холда", arguments: [false, true])
    func mixedStatusOrder(reverse: Bool) {
        let first = shop(13, 5411, pending: true)
        let second = shop(13, 5812, pending: true)
        let third = shop(13, 5999, pending: true)
        let paid = shop(13, 5812)
        let old = plan([first, second, third], saved: []).newTransactions
        let middle = plan([paid, first, third], saved: old)
        let saved = old.filter { !middle.supersededHolds.contains($0.id) } + middle.transactionsToSave
        let purchase = shop(13, 5411)
        let last = plan(reverse ? [paid, purchase, third] : [purchase, paid, third], saved: saved)
        #expect(last.newTransactions.map(\.mcc) == [5411])
        #expect(last.supersededHolds.count == 1)
        #expect(last.duplicates == 2)
    }

    @Test("Обратный импорт нескольких проведений и оставшихся блокировок", arguments: [false, true])
    func previousHolds(reverse: Bool) {
        let first = shop(13, 5411, pending: true)
        let second = shop(13, 5812, pending: true)
        let posted = shop(13, 5812)
        // Обратный порядок импорта. Сначала загружены проведения, затем старые холды.
        for paidCount in 1...3 {
            for heldCount in 1...3 {
                let paid = Array(repeating: posted, count: paidCount)
                let held = Array(repeating: first, count: heldCount)
                let all = held + Array(repeating: second, count: paidCount)
                let old = reverse ? Array(all.reversed()) : all
                let recent = plan(paid, saved: []).newTransactions
                let older = plan(old, saved: recent)
                #expect(older.newTransactions.map(\.mcc) == held.map(\.mcc))
                let combined = recent + older.newTransactions
                let overlap = plan(held + paid, saved: combined)
                #expect(!overlap.hasChanges && overlap.duplicates == all.count)
                #expect(!plan(old, saved: combined).hasChanges)
            }
        }
    }

    @Test("БНБ. Отсрочка проведения не оставляет пропуск перед отдельной покупкой в ту же секунду",
          arguments: [false, true])
    func holdRepeatNumber(reverse: Bool) throws {
        let pending = [shop(10, 5411, pending: true), shop(12, 5411, pending: true)]
        let holds = plan(pending, saved: []).newTransactions
        try #require(holds.count == 2)
        let payment = shop(13, 5812)
        let rows = [shop(13, 5411), payment]
        let full = plan(reverse ? rows.reversed() : rows, saved: holds)
        try #require(full.newTransactions.map(\.mcc) == [5812])
        #expect(full.supersededHolds.isEmpty)
        let history = holds + full.newTransactions
        for order in [rows, Array(rows.reversed())] {
            let replay = plan(order, saved: history)
            #expect(replay.duplicates == 1 && !replay.hasChanges)
            #expect(replay.statement.warnings.map(\.reason) == [.ambiguousHolds(count: 1)])
        }
        let last = plan(pending + [payment], saved: history)
        let balance = (history + last.transactionsToSave).reduce(0) { $0 + $1.amount.minorUnits }
        #expect(balance == -1_500)
        #expect(last.newTransactions.count == 0)
        #expect(last.duplicates == 3)
        #expect(last.supersededHolds.isEmpty)

        // Кафе могло быть холдом той же секунды. Его отпечаток уже вернул
        // проведению номер 0, даже если банк показал эту строку второй.
        var priorCafe = try #require(plan([shop(13, 5812, pending: true)], saved: []).newTransactions.first)
        let settled = plan(reverse ? rows.reversed() : rows, saved: holds + [priorCafe])
        #expect(settled.supersededHolds == [priorCafe.id])
        #expect(settled.newTransactions.first?.fingerprint == ImportDeduplicator.fingerprint(
            for: payment, accountID: card.id, occurrence: 0
        ))
        priorCafe.deletedAt = .now
        priorCafe.supersededByBatchID = settled.batchID
        let again = plan(pending + [payment], saved: holds + settled.newTransactions + [priorCafe])
        #expect(again.duplicates == 3 && again.newTransactions.isEmpty)

        // Два свободных номера подряд. Подтверждённая замена и личная заметка
        // остаются у подходящей покупки, даже если изменился её номер в превью.
        var cafe = try #require(plan([shop(9, 5812, pending: true)], saved: []).newTransactions.first)
        cafe.note = "Заказ в кафе"
        let other = shop(13, 5999)
        let mixed = plan([rows[0], payment, other], saved: holds + [cafe])
        let justAccepted = plan([payment, other], saved: holds + [cafe])
        #expect(mixed.newTransactions.map(\.mcc) == [5812, 5999])
        #expect(mixed.newTransactions.map(\.id) == justAccepted.newTransactions.map(\.id))
        #expect(mixed.newTransactions.map(\.note) == [cafe.note, ""])
        #expect(mixed.supersededHolds == [cafe.id])
        let accepted = try #require(mixed.newTransactions.first)
        #expect(mixed.replacedHoldByTransactionID[accepted.id]?.id == cafe.id)
    }
}
