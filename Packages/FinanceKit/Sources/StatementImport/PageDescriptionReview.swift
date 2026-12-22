import Domain
import Foundation

/// При потере верхней строки «Места» у первой покупки нового листа меняется
/// только одно описание. У соседа нет второй части, которая подтвердила бы
/// перенос. Даже точный ключ короткого варианта разрешает лишь отсрочку.
enum PageDescriptionReview {
    /// Сначала оставляем номера прямым повторам с совместимыми реквизитами.
    /// При совпадении только отпечатка различить покупки позволяют MCC и
    /// сумма в валюте операции. Ни файл, ни прежняя партия для проверки не нужны.
    static func deferred(
        _ rows: [ParsedRow], accountID: Account.ID, initial: [String], matched: inout [String],
        existing: Set<String>, history: [FinanceTransaction]?, checkCancellation: (() throws -> Void)?
    ) rethrows -> Set<Int> {
        guard let history, !existing.isEmpty, rows.contains(where: { $0.pageDescriptionForReview != nil })
        else { return [] }
        let recorded = PageExchange.History(history, accountID: accountID, existing: existing)
        func compatible(_ index: Int, _ key: String) -> Bool {
            guard let item = recorded.saved[key] ?? recorded.deleted[key] else { return true }
            let row = rows[index]
            if let a = row.mcc, let b = item.mcc, a != b { return false }
            if let a = row.originalAmount, let b = item.originalAmount, a != b { return false }
            return true
        }
        func key(_ row: ParsedRow, _ occurrence: Int = 0) -> String {
            ImportDeduplicator.fingerprint(for: row, accountID: accountID, occurrence: occurrence)
        }

        var groups: [String: (variant: ParsedRow, indices: [Int])] = [:]
        for (index, row) in rows.enumerated() {
            try checkCancellation?()
            guard let alternative = row.pageDescriptionForReview, row.description != alternative,
                  row.bankReference == nil, !row.isPending, initial[index] == matched[index],
                  !existing.contains(matched[index]) || !compatible(index, matched[index]) else { continue }
            var old = row
            old.description = alternative
            let base = key(old)
            if existing.contains(base) { groups[base, default: (old, [])].indices.append(index) }
        }
        guard !groups.isEmpty else { return [] }
        let owners = Dictionary(zip(matched, rows.indices), uniquingKeysWith: { first, _ in first })
        var deferred = Set<Int>()
        let claimants = Set(groups.values.flatMap { $0.indices })
        for (base, group) in groups {
            let old = group.variant
            let indices = group.indices
            var available: [String] = []
            var conflicts: [Int] = []
            var number = 0
            var candidate = base
            while existing.contains(candidate) || owners[candidate] != nil {
                try checkCancellation?()
                if existing.contains(candidate) {
                    if let owner = owners[candidate] {
                        // Другая покупка могла получить номер старой короткой
                        // строки только потому, что прежняя теперь напечатана целиком.
                        if matched[owner] == initial[owner], !compatible(owner, candidate),
                           indices.contains(where: { compatible($0, candidate) }) {
                            // Две встречные гипотезы нельзя разрешать порядком обхода.
                            if claimants.contains(owner) {
                                deferred.insert(owner)
                            } else {
                                conflicts.append(owner)
                            }
                            available.append(candidate)
                        }
                    } else {
                        available.append(candidate)
                    }
                }
                number += 1
                candidate = key(old, number)
            }
            for index in conflicts {
                try checkCancellation?()
                if let slot = available.firstIndex(where: { compatible(index, $0) }) {
                    matched[index] = available.remove(at: slot)
                } else {
                    matched[index] = candidate
                    repeat {
                        number += 1
                        candidate = key(old, number)
                    } while existing.contains(candidate) || owners[candidate] != nil
                }
            }
            for index in indices {
                try checkCancellation?()
                if available.contains(where: { compatible(index, $0) }) { deferred.insert(index) }
            }
            // Отсрочка не должна оставлять пропуск в нумерации. Иначе единственная
            // новая покупка получит номер 1 и снова придёт с номером 0 отдельно.
            let free = indices.filter { !existing.contains(matched[$0]) }
            let repeats = Dictionary(grouping: free, by: { key(rows[$0]) })
            for same in repeats.values where same.count > 1 {
                let order = same.filter { !deferred.contains($0) } + same.filter { deferred.contains($0) }
                let keys = same.map { matched[$0] }
                for (index, value) in zip(order, keys) { matched[index] = value }
            }
        }
        return deferred
    }
}
