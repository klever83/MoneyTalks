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

    struct Match {
        var new: [(row: ParsedRow, fingerprint: String)] = []
        var duplicates: [ParsedRow] = []
        var fingerprints: Set<String> = []
        fileprivate var uncertain: Set<Int> = []
        var deferredCount = 0
        var previousStatus: [String: (fingerprint: String, description: String)] = [:]

        /// Отпечатки удалённых строк нужны для дедупликации, но не должны
        /// подменять описание при поиске действующего холда.
        mutating func limitStatusChanges(to transactions: [FinanceTransaction]) {
            guard !previousStatus.isEmpty else { return }
            let active = Set(transactions.compactMap { $0.deletedAt == nil ? $0.fingerprint : nil })
            previousStatus = previousStatus.filter { _, old in
                let key = old.fingerprint
                return active.contains(key.hasPrefix("p") ? String(key.dropFirst()) : "p" + key)
            }
        }

        /// Для замены холда по прежнему описанию требуем обе строки на стыке.
        func forHoldMatching(_ item: FinanceTransaction) -> FinanceTransaction {
            guard let key = item.fingerprint, let previous = previousStatus[key] else { return item }
            var copy = item
            copy.fingerprint = previous.fingerprint
            copy.merchantRaw = previous.description
            return copy
        }
    }

    /// Отпечатки, по которым нашли дубли, нужны также для сверки сохранённых холдов.
    static func resolve(
        _ rows: [ParsedRow], accountID: Account.ID, existing: Set<String>, incomplete: Bool = false
    ) -> Match {
        var result = Match()
        let matched = matchingFingerprints(
            rows, accountID: accountID, existing: existing, incomplete: incomplete, result: &result
        )
        if !result.uncertain.isEmpty {
            includeRepeats(of: &result.uncertain, in: rows, accountID: accountID)
        }
        for (index, fingerprint) in matched.enumerated() {
            if existing.contains(fingerprint) {
                result.duplicates.append(rows[index])
            } else if result.uncertain.contains(index) {
                result.deferredCount += 1
            } else {
                result.new.append((rows[index], fingerprint))
            }
        }
        result.fingerprints = Set(matched)
        return result
    }

    private static func previousRow(_ row: ParsedRow) -> ParsedRow {
        var old = row
        old.description = row.previousPageDescription ?? row.description
        old.bookedAt = row.previousPageDate ?? row.bookedAt
        return old
    }

    /// После восстановления соседней строки у одинаковых покупок может
    /// сдвинуться номер повтора. Откладываем всю связанную группу, учитывая
    /// оба описания. Каждый ключ и каждую строку обходим не более одного раза.
    private static func includeRepeats(
        of uncertain: inout Set<Int>, in rows: [ParsedRow], accountID: Account.ID
    ) {
        var groups: [String: [Int]] = [:]
        let keys = rows.enumerated().map { index, row in
            let current = fingerprint(for: row, accountID: accountID, occurrence: 0)
            let previous = row.previousPageDescription == nil
                ? current : fingerprint(for: previousRow(row), accountID: accountID, occurrence: 0)
            groups[current, default: []].append(index)
            if previous != current { groups[previous, default: []].append(index) }
            return (current, previous)
        }
        var pending = Array(uncertain)
        while let index = pending.popLast() {
            let (current, previous) = keys[index]
            for key in [current, previous] {
                guard let group = groups.removeValue(forKey: key) else { continue }
                for other in group where uncertain.insert(other).inserted {
                    pending.append(other)
                }
            }
        }
    }

    /// В прежнем импорте хвост первой покупки попадал к следующей. Требуем обе
    /// старые строки на конкретной границе страниц. Считаем повторы после выбора
    /// описаний, иначе следующая идентичная покупка займёт чужой порядковый номер.
    private static func matchingFingerprints(
        _ rows: [ParsedRow], accountID: Account.ID, existing: Set<String>, incomplete: Bool, result: inout Match
    ) -> [String] {
        let current = fingerprints(for: rows, accountID: accountID)
        guard !existing.isEmpty, rows.contains(where: { $0.previousPageDescription != nil }),
              !current.allSatisfy(existing.contains) else { return current }
        let previousRows = rows.map(previousRow)
        let previous = fingerprints(for: previousRows, accountID: accountID)
        var selected = rows
        var paired: Set<Int> = []
        var changedStatus: Set<Int> = []
        var boundaries: [Int: [Int]] = [:]
        for index in rows.indices where rows[index].previousPageDescription != nil {
            for page in rows[index].previousPageBreaks {
                boundaries[page, default: []].append(index)
            }
        }
        if incomplete {
            // Без соседней строки прежний отпечаток может относиться и к списанию,
            // и к холду. Не записываем спорную строку до проверки полной выписки.
            for index in rows.indices where previous[index] != current[index] {
                let key = previous[index]
                let alternate = rows[index].isPending ? String(key.dropFirst()) : "p" + key
                if existing.contains(key) || existing.contains(alternate) {
                    result.uncertain.insert(index)
                }
            }
        }
        for indices in boundaries.values where indices.count >= 2 {
            // В соседней строке мог поменяться статус. Старый холд подтверждает
            // перенос, но проведённая покупка должна пройти обычную замену холда.
            guard indices.allSatisfy({ index in
                let key = previous[index]
                let alternate = rows[index].isPending ? String(key.dropFirst()) : "p" + key
                return existing.contains(key) || existing.contains(alternate)
            }) else { continue }
            for index in indices {
                if existing.contains(previous[index]) {
                    selected[index] = previousRows[index]
                    paired.insert(index)
                } else {
                    changedStatus.insert(index)
                }
            }
        }
        guard !paired.isEmpty || !changedStatus.isEmpty else { return current }
        let corrected = fingerprints(for: selected, accountID: accountID)
        // Не теряем точные совпадения. Полностью актуальная история
        // проверена до сверки со старыми описаниями.
        guard paired.allSatisfy({ existing.contains(corrected[$0]) }),
              existing.intersection(corrected).count >= existing.intersection(current).count else { return current }
        result.uncertain.subtract(paired)
        result.uncertain.subtract(changedStatus)
        for index in changedStatus {
            let key = corrected[index]
            let alternate = rows[index].isPending ? String(key.dropFirst()) : "p" + key
            guard !existing.contains(key), !existing.contains(alternate) else { continue }
            result.previousStatus[key] = (previous[index], previousRows[index].description)
        }
        return corrected
    }
}
