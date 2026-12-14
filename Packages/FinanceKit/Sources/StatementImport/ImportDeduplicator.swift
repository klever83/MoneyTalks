import CryptoKit
import Domain
import Foundation

/// Отпечатки операций, чтобы повторный импорт той же или пересекающейся выписки не создавал дублей.
public enum ImportDeduplicator {
    /// Отпечаток строки. Если банк дал свой идентификатор, используем его.
    /// Иначе хэш от счёта, времени, суммы, описания и порядкового номера среди одинаковых строк
    /// (два кофе по 5 BYN в одной кофейне за день — это две разные операции).
    /// У операции в обработке свой префикс: проведённая версия с теми же полями не должна
    /// считаться её дублем, она заменяет холд (см. `HoldMatcher`).
    public static func fingerprint(for row: ParsedRow, accountID: Account.ID, occurrence: Int) -> String {
        let base = postedFingerprint(for: row, accountID: accountID, occurrence: occurrence)
        return row.isPending ? "p" + base : base
    }

    private static func postedFingerprint(for row: ParsedRow, accountID: Account.ID, occurrence: Int) -> String {
        if let reference = row.bankReference, !reference.isEmpty {
            // Банк может дать один номер нескольким строкам (операция и её комиссия): различаем по повтору.
            return occurrence == 0 ? "ref:\(reference)" : "ref:\(reference)#\(occurrence)"
        }
        let key = [
            accountID.rawValue.uuidString,
            String(Int64(row.bookedAt.timeIntervalSince1970)),
            String(row.amount.minorUnits),
            row.amount.currency.code,
            row.description.lowercased().filter { !$0.isWhitespace },
            String(occurrence),
        ].joined(separator: "|")
        let digest = SHA256.hash(data: Data(key.utf8))
        return "h:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Отпечатки для всех строк выписки с учётом повторов.
    public static func fingerprints(for rows: [ParsedRow], accountID: Account.ID) -> [String] {
        var seen: [String: Int] = [:]
        return rows.map { row in
            let base = fingerprint(for: row, accountID: accountID, occurrence: 0)
            let occurrence = seen[base, default: 0]
            seen[base] = occurrence + 1
            return occurrence == 0 ? base : fingerprint(for: row, accountID: accountID, occurrence: occurrence)
        }
    }

    /// Делит строки на новые и уже импортированные.
    public static func split(
        _ rows: [ParsedRow],
        accountID: Account.ID,
        existing: Set<String>
    ) -> (new: [(row: ParsedRow, fingerprint: String)], duplicates: [ParsedRow]) {
        var new: [(row: ParsedRow, fingerprint: String)] = []
        var duplicates: [ParsedRow] = []
        let current = fingerprints(for: rows, accountID: accountID)
        let legacy = legacyDuplicates(rows, accountID: accountID, current: current, existing: existing)
        for (index, row) in rows.enumerated() {
            let fingerprint = current[index]
            if existing.contains(fingerprint) || legacy.contains(index) {
                duplicates.append(row)
            } else {
                new.append((row, fingerprint))
            }
        }
        return (new, duplicates)
    }

    /// До исправления переноса последняя строка места могла попасть в начало
    /// следующей операции. Принимаем только целые пары старых отпечатков.
    /// Одно совпадение не доказывает, что вторая покупка уже была в базе.
    private static func legacyDuplicates(
        _ rows: [ParsedRow], accountID: Account.ID, current: [String], existing: Set<String>
    ) -> Set<Int> {
        guard !existing.isEmpty, rows.contains(where: { $0.previousPageDescription != nil }) else { return [] }
        let previous = fingerprints(for: rows.map { row in
            var old = row
            old.description = row.previousPageDescription ?? row.description
            old.bookedAt = row.previousPageDate ?? row.bookedAt
            return old
        }, accountID: accountID)
        var used = Set(current).intersection(existing)
        var matches: Set<Int> = []
        for i in rows.indices.dropFirst() {
            let j = i - 1
            guard let page = rows[i].previousPageBreak, page == rows[j].previousPageBreak,
                  rows[i].previousPageDescription != nil, rows[j].previousPageDescription != nil,
                  !existing.contains(current[j]), !existing.contains(current[i]),
                  existing.contains(previous[j]), existing.contains(previous[i]),
                  !used.contains(previous[j]), !used.contains(previous[i]) else { continue }
            used.insert(previous[j])
            used.insert(previous[i])
            matches.insert(j)
            matches.insert(i)
        }
        return matches
    }
}
