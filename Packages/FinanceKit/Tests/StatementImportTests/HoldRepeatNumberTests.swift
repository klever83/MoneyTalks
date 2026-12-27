import Domain
import Foundation
import StatementImport
import Testing

extension ImportPlannerTests {
    @Test("БНБ. Отсрочка проведения не оставляет пропуск перед отдельной покупкой в ту же секунду",
          arguments: [false, true])
    func holdRepeatNumber(reverse: Bool) throws {
        let bnb = BankInfo(id: "by.bnb", name: "БНБ-Банк", country: "BY")
        let card = Account(name: "Карта", kind: .card, currency: .byn, bankID: bnb.id)
        let day = DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: ExchangeRateKey.minsk,
                                 year: 2026, month: 10, day: 2).date!
        func shop(_ hour: Int, _ mcc: Int, pending: Bool = false) -> ParsedRow {
            var item = ParsedRow(bookedAt: day.addingTimeInterval(TimeInterval(hour * 3_600)),
                                 amount: Money(minorUnits: -500, currency: .byn), description: "SHOP",
                                 mcc: mcc, isPending: pending)
            item.pageDetail = item.description
            return item
        }
        func plan(_ rows: [ParsedRow], saved: [FinanceTransaction]) -> ImportPlan {
            let input = ParsedStatement(accountHint: AccountHint(currency: .byn),
                                        period: DateInterval(start: day, duration: 86_400), rows: rows)
            return ImportPlanner.plan(
                statement: input, bank: bnb, account: card, isNewAccount: false,
                existingFingerprints: Set(saved.compactMap(\.fingerprint)), existingAccounts: [card],
                earliestTransactionDate: saved.map(\.bookedAt).min(), recentTransactions: saved,
                accountTransactions: saved, walletName: "Наличные"
            )
        }
        let first = shop(13, 5411, pending: true)
        let second = shop(13, 5812, pending: true)
        let posted = shop(13, 5812)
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
                #expect(partial.newTransactions.compactMap(\.mcc).sorted() == [5411] + extra.compactMap(\.mcc))
                #expect(partial.newTransactions.first { $0.mcc == 5411 }?.note == saved[i].note)
                var current = saved.filter { !partial.supersededHolds.contains($0.id) }
                current += partial.transactionsToSave
                #expect(current.filter(\.isPending).count == count + extra.count)
                #expect(current.reduce(0) { $0 + $1.amount.minorUnits } == -500 * Int64(count + 1 + extra.count))
                #expect(!plan(rows, saved: current).hasChanges)
            }
        }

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
