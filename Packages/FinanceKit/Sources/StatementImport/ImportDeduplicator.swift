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
        let result = resolve(rows, accountID: accountID, existing: existing)
        return (result.new, result.duplicates)
    }

    /// Отпечатки, по которым нашли дубли, нужны также для сверки сохранённых холдов.
    static func resolve(
        _ rows: [ParsedRow], accountID: Account.ID, existing: Set<String>
    ) -> (new: [(row: ParsedRow, fingerprint: String)], duplicates: [ParsedRow], fingerprints: Set<String>) {
        var new: [(row: ParsedRow, fingerprint: String)] = []
        var duplicates: [ParsedRow] = []
        let matched = matchingFingerprints(rows, accountID: accountID, existing: existing)
        for (row, fingerprint) in zip(rows, matched) {
            if existing.contains(fingerprint) {
                duplicates.append(row)
            } else {
                new.append((row, fingerprint))
            }
        }
        return (new, duplicates, Set(matched))
    }

    /// В прежнем импорте хвост первой покупки попадал к следующей. Требуем обе
    /// старые строки на конкретной границе страниц. Считаем повторы после выбора
    /// описаний, иначе следующая идентичная покупка займёт чужой порядковый номер.
    private static func matchingFingerprints(
        _ rows: [ParsedRow], accountID: Account.ID, existing: Set<String>
    ) -> [String] {
        let current = fingerprints(for: rows, accountID: accountID)
        guard !existing.isEmpty, rows.contains(where: { $0.previousPageDescription != nil }),
              !current.allSatisfy(existing.contains) else { return current }
        let previousRows = rows.map { row in
            var old = row
            old.description = row.previousPageDescription ?? row.description
            old.bookedAt = row.previousPageDate ?? row.bookedAt
            return old
        }
        let previous = fingerprints(for: previousRows, accountID: accountID)
        var selected = rows
        var paired: Set<Int> = []
        let boundaries = Dictionary(grouping: rows.indices.filter {
            rows[$0].previousPageDescription != nil && rows[$0].previousPageBreak != nil
        }, by: { rows[$0].previousPageBreak })
        for indices in boundaries.values where indices.count >= 2 {
            // В соседней строке мог поменяться статус. Старый холд подтверждает
            // перенос, но проведённая покупка должна пройти обычную замену холда.
            guard indices.allSatisfy({ index in
                let key = previous[index]
                let alternate = rows[index].isPending ? String(key.dropFirst()) : "p" + key
                return existing.contains(key) || existing.contains(alternate)
            }) else { continue }
            for index in indices where existing.contains(previous[index]) {
                selected[index] = previousRows[index]
                paired.insert(index)
            }
        }
        guard !paired.isEmpty else { return current }
        let corrected = fingerprints(for: selected, accountID: accountID)
        // Выбор в пользу прежней раскладки допустим только при дополнительных
        // точных совпадениях. Полностью актуальная история всегда приоритетна.
        guard paired.allSatisfy({ existing.contains(corrected[$0]) }),
              existing.intersection(corrected).count > existing.intersection(current).count else { return current }
        return corrected
    }
}
