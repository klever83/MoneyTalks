import Domain
import Foundation

/// Подсказка для пересекающихся выписок. Совпадение суммы и дня проведения
/// не доказывает тождество операций и не влияет на отбор строк для импорта.
package enum PostingMatches {
    private struct Key: Hashable {
        let amount: Money
        let day: Date

        init?(_ row: FinanceTransaction, calendar: Calendar) {
            guard let date = row.postedAt, row.deletedAt == nil, !row.isPending,
                  row.source == .imported, !row.amount.isZero else { return nil }
            amount = row.amount
            day = calendar.startOfDay(for: date)
        }
    }

    /// Повторяющиеся суммы расходуем по одной. Каждую старую выписку
    /// сравниваем отдельно, потому что она может относиться к другому счёту.
    package static func counts(
        incoming: [FinanceTransaction], saved: [FinanceTransaction], accounts: [UUID: Account.ID]
    ) -> [UUID: Int] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = ExchangeRateKey.minsk
        var available: [Key: Int] = [:]
        for row in incoming {
            guard let key = Key(row, calendar: calendar) else { continue }
            available[key, default: 0] += 1
        }
        var used: [UUID: [Key: Int]] = [:]
        var counts: [UUID: Int] = [:]
        for row in saved {
            // В партию входят и вторые стороны снятий в кошельке.
            guard let id = row.importBatchID, accounts[id] == row.accountID,
                  let key = Key(row, calendar: calendar), let limit = available[key],
                  (used[id]?[key] ?? 0) < limit else { continue }
            used[id, default: [:]][key, default: 0] += 1
            counts[id, default: 0] += 1
        }
        return counts
    }
}
