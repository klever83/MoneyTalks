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
        var previousStatus: [String: (fingerprint: String, description: String, exactOnly: Bool)] = [:]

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
        _ rows: [ParsedRow], accountID: Account.ID, existing: Set<String>, incomplete: Bool = false,
        accountHistory: [FinanceTransaction]? = nil
    ) -> Match {
        var result = Match()
        let matched = matchingFingerprints(
            rows, accountID: accountID, existing: existing, incomplete: incomplete,
            accountHistory: accountHistory, result: &result
        )
        if !result.uncertain.isEmpty {
            for group in repeatGroups(containing: result.uncertain, in: rows, accountID: accountID) {
                result.uncertain.formUnion(group)
            }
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
    private static func repeatGroups(
        containing seeds: Set<Int>, in rows: [ParsedRow], accountID: Account.ID
    ) -> [[Int]] {
        guard !seeds.isEmpty else { return [] }
        var groups: [String: [Int]] = [:]
        let keys = rows.enumerated().map { index, row in
            let current = fingerprint(for: row, accountID: accountID, occurrence: 0)
            let previous = row.previousPageDescription == nil
                ? current : fingerprint(for: previousRow(row), accountID: accountID, occurrence: 0)
            groups[current, default: []].append(index)
            if previous != current { groups[previous, default: []].append(index) }
            return (current, previous)
        }
        var components: [[Int]] = []
        var visited = Set<Int>()
        for seed in seeds where visited.insert(seed).inserted {
            var pending = [seed]
            var component: [Int] = []
            while let index = pending.popLast() {
                component.append(index)
                let (current, previous) = keys[index]
                for key in [current, previous] {
                    guard let group = groups.removeValue(forKey: key) else { continue }
                    for other in group where visited.insert(other).inserted { pending.append(other) }
                }
            }
            components.append(component)
        }
        return components
    }

    /// В прежнем импорте хвост первой покупки попадал к следующей. Требуем обе
    /// старые строки на конкретной границе страниц. Считаем повторы после выбора
    /// описаний, иначе следующая идентичная покупка займёт чужой порядковый номер.
    private static func matchingFingerprints(
        _ rows: [ParsedRow], accountID: Account.ID, existing: Set<String>, incomplete: Bool,
        accountHistory: [FinanceTransaction]?, result: inout Match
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
        var currentExchange = Set<Int>()
        let exchanged = exchangeMatches(
            for: previousRows, actual: rows, accountID: accountID, history: accountHistory ?? [],
            previous: previous, current: current, existing: existing, direct: &currentExchange, result: &result
        )
        let ambiguousExchange = result.uncertain
        if incomplete {
            // Без соседней строки прежний отпечаток может относиться и к списанию,
            // и к холду. Не записываем спорную строку до проверки полной выписки.
            for index in rows.indices where previous[index] != current[index] {
                let key = previous[index]
                let alternate = rows[index].isPending ? String(key.dropFirst()) : "p" + key
                if existing.contains(key) || existing.contains(alternate) || exchanged[index] != nil {
                    result.uncertain.insert(index)
                }
            }
        }
        // Удалённая строка защищает от дублей, но не должна подменять
        // описание при поиске действующего холда.
        let saved = accountHistory.map { transactions in
            transactions.reduce(into: [String: FinanceTransaction]()) { result, item in
                if item.deletedAt == nil, let key = item.fingerprint { result[key] = item }
            }
        }
        let currentIndex = Dictionary(zip(current, rows.indices), uniquingKeysWith: { first, _ in first })
        // Отпечаток не включает MCC и сумму в исходной валюте. Эти поля
        // различают покупку, проведённую до обновления, и соседний холд.
        func compatible(_ row: ParsedRow, _ item: FinanceTransaction) -> Bool {
            if let a = row.mcc, let b = item.mcc, a != b { return false }
            if let a = row.originalAmount, let b = item.originalAmount { return a == b }
            return row.amount == item.amount
        }
        func hasSeparateHold(at index: Int, key: String) -> Bool {
            guard !rows[index].isPending, let other = currentIndex[key], other != index,
                  let hold = saved?["p" + key], hold.isPending, compatible(rows[index], hold) else { return false }
            // Банк мог поменять порядок повторов. Первый номер в группе
            // тогда занят другой покупкой и не доказывает совпадение с этой.
            if let posted = saved?[key], compatible(rows[index], posted),
               !compatible(rows[other], posted) { return false }
            return true
        }
        for indices in boundaries.values where indices.count >= 2 {
            if !ambiguousExchange.isDisjoint(with: indices) {
                result.uncertain.formUnion(indices)
                continue
            }
            // В соседней строке мог поменяться статус. Старый холд подтверждает
            // перенос, но проведённая покупка должна пройти обычную замену холда.
            guard indices.allSatisfy({ index in
                let key = previous[index]
                let alternate = rows[index].isPending ? String(key.dropFirst()) : "p" + key
                // После замены валютного холда сохраняется новая сумма.
                // При повторной загрузке её подтверждает текущий отпечаток.
                if currentExchange.contains(index) || exchanged[index] != nil { return true }
                if let original = saved?[key], !compatible(rows[index], original),
                   !hasSeparateHold(at: index, key: key) {
                    // После проведения обеих покупок старый ключ может
                    // принадлежать соседней строке, а обе уже есть в истории.
                    return currentIndex[key] != nil && existing.contains(current[index])
                }
                return existing.contains(key) || existing.contains(alternate)
            }) else { continue }
            for index in indices {
                let key = previous[index]
                // Если сначала провели соседнюю покупку, она могла занять
                // прежний ключ этой строки. Не забираем у неё точный дубль,
                // пока по старому ключу ещё есть отдельный действующий холд.
                if currentExchange.contains(index) { continue }
                if exchanged[index] == nil && existing.contains(key) && !hasSeparateHold(at: index, key: key) {
                    selected[index] = previousRows[index]
                    paired.insert(index)
                } else if exchanged[index] != nil
                    || existing.contains(rows[index].isPending ? String(key.dropFirst()) : "p" + key) {
                    changedStatus.insert(index)
                }
            }
        }
        guard !paired.isEmpty || !changedStatus.isEmpty else { return current }
        var corrected = fingerprints(for: selected, accountID: accountID)
        // После замены холда одна строка пары уже записана с новым описанием,
        // соседняя — со старым. Проверяем всю серию повторов в обоих вариантах.
        let mixed = paired.filter { existing.contains(current[$0]) && current[$0] != previous[$0] }
        if !mixed.isEmpty {
            var preferred = selected
            for index in mixed { preferred[index] = rows[index] }
            let candidate = fingerprints(for: preferred, accountID: accountID)
            // Независимые покупки на разных стыках могли быть сохранены
            // разными версиями приложения. Не сравниваем всю выписку одним числом.
            for group in repeatGroups(containing: Set(mixed), in: rows, accountID: accountID) {
                let before = group.filter { existing.contains(corrected[$0]) }.count
                let after = group.filter { existing.contains(candidate[$0]) }.count
                guard after > before,
                      group.allSatisfy({ !paired.contains($0) || existing.contains(candidate[$0]) }) else { continue }
                for index in group {
                    selected[index] = preferred[index]
                    corrected[index] = candidate[index]
                }
            }
        }
        // Не теряем точные совпадения. Полностью актуальная история
        // проверена до сверки со старыми описаниями.
        guard paired.allSatisfy({ existing.contains(corrected[$0]) }),
              existing.intersection(corrected).count >= existing.intersection(current).count else { return current }
        result.uncertain.subtract(paired)
        result.uncertain.subtract(changedStatus)
        guard !changedStatus.isEmpty else { return corrected }
        let active = saved.map { Set($0.keys) }
        var comparison = selected
        if let active {
            reservePendingRepeats(
                rows: selected, previous: previousRows, changed: changedStatus, accountID: accountID,
                existing: existing, active: active, corrected: &corrected
            )
        }
        // Повтор мог быть записан раньше проведения холда и уже занять
        // номер 0. Для проведения используем незанятый номер того же ключа.
        var free: [String: [Int]] = [:]
        for index in selected.indices.reversed()
            where !changedStatus.contains(index) && !existing.contains(corrected[index]) {
            let base = fingerprint(for: selected[index], accountID: accountID, occurrence: 0)
            free[base, default: []].append(index)
        }
        let shown = Set(corrected)
        for index in changedStatus.sorted() {
            let old = exchanged[index] ?? previous[index]
            let other = rows[index].isPending ? String(old.dropFirst()) : "p" + old
            guard active?.contains(other) != false else { continue }
            let key = corrected[index]
            let alternate = rows[index].isPending ? String(key.dropFirst()) : "p" + key
            // Если второй холд всё ещё есть в выписке, HoldMatcher не будет
            // проводить его. Для первой покупки свободный номер не нужен.
            if existing.contains(key) || (active?.contains(alternate) == true && !shown.contains(alternate)) {
                // Текущий номер мог занять и второй холд. Сопоставляем старый
                // только при наличии отдельной строки для каждого из двух.
                let base = fingerprint(for: selected[index], accountID: accountID, occurrence: 0)
                guard let available = free[base]?.popLast() else { continue }
                corrected.swapAt(index, available)
            }
            comparison[index] = previousRows[index]
        }
        // Перенумеровываем и соседние одинаковые покупки. Иначе при подмене
        // одного описания две строки могут получить один отпечаток холда.
        var comparisonKeys = fingerprints(for: comparison, accountID: accountID)
        for (index, key) in exchanged where comparison[index].description == previousRows[index].description {
            comparisonKeys[index] = key
        }
        for index in rows.indices where comparisonKeys[index] != corrected[index] {
            // Повтор с тем же описанием мог только сменить номер. Для него
            // сохраняем штатный поиск по времени, валюте, сумме и продавцу.
            result.previousStatus[corrected[index]] = (
                comparisonKeys[index], comparison[index].description, changedStatus.contains(index)
            )
        }
        return corrected
    }

    /// При проведении в другой валюте банк может уточнить курс. Сравниваем
    /// обе версии по обычным правилам холдов. Подменяем только ключ для поиска,
    /// в базу пойдёт окончательная сумма. Спорные совпадения откладываем.
    private static func exchangeMatches(
        for rows: [ParsedRow], actual: [ParsedRow], accountID: Account.ID, history: [FinanceTransaction],
        previous: [String], current: [String], existing: Set<String>, direct: inout Set<Int>, result: inout Match
    ) -> [Int: String] {
        let indices = rows.indices.filter {
            rows[$0].previousPageDescription != nil && rows[$0].originalAmount != nil
        }
        guard !indices.isEmpty else { return [:] }
        let active = Set(history.compactMap { $0.deletedAt == nil ? $0.fingerprint : nil })
        let possible = history.filter { item in
            item.originalAmount != nil && item.deletedAt == nil && item.source == .imported
                && item.fingerprint.map(existing.contains) == true
        }
        let byAmount = Dictionary(grouping: possible, by: \.originalAmount)
        // Сначала распределяем холды, которым соответствуют обычные строки
        // без переноса. Поиск по прежнему описанию не может занять их место.
        let plain = actual.indices.compactMap { index -> FinanceTransaction? in
            let row = actual[index]
            guard row.previousPageDescription == nil, row.originalAmount != nil,
                  !existing.contains(current[index]) else { return nil }
            return FinanceTransaction(
                accountID: accountID, bookedAt: row.bookedAt, amount: row.amount,
                originalAmount: row.originalAmount, merchantRaw: row.description, mcc: row.mcc,
                source: .imported, fingerprint: current[index], isPending: row.isPending
            )
        }
        let currentKeys = Set(current)
        let availableHistory = possible.filter { $0.fingerprint.map(currentKeys.contains) != true }
        let forward = HoldMatcher.pairs(availableHistory.filter(\.isPending), plain.filter { !$0.isPending })
        let reverse = HoldMatcher.pairs(plain.filter(\.isPending), availableHistory.filter { !$0.isPending })
        let reservedIDs = Set(forward.map(\.hold.id)).union(reverse.map(\.posted.id))
        let shown = Set(previous).union(currentKeys)
        var matches: [Int: String] = [:]
        for index in indices {
            let row = rows[index]
            let key = previous[index]
            let opposite = row.isPending ? String(key.dropFirst()) : "p" + key
            // Номер прежней операции надёжнее совпадения валютной суммы.
            // Отдельный точный холд с актуальным названием оставляем повтору.
            if existing.contains(opposite) { continue }
            if existing.contains(key), !currentKeys.contains(key) { continue }
            let deleted = existing.contains(current[index]) && !active.contains(current[index])
            let candidates = byAmount[row.originalAmount] ?? []
            let transaction = FinanceTransaction(
                accountID: accountID, bookedAt: row.bookedAt, amount: row.amount,
                originalAmount: row.originalAmount, merchantRaw: row.description, mcc: row.mcc,
                source: .imported, fingerprint: key, isPending: row.isPending
            )
            // Не отдаём чужое точное проведение строке с тем же номиналом.
            // Когда описание уже верно, сопоставление остаётся за HoldMatcher.
            var fresh = transaction
            fresh.merchantRaw = actual[index].description
            fresh.fingerprint = current[index]
            func available(_ item: FinanceTransaction) -> String? {
                guard item.isPending != row.isPending, let fingerprint = item.fingerprint,
                      !shown.contains(fingerprint) else { return nil }
                let candidate = row.isPending ? "p" + fingerprint : String(fingerprint.dropFirst())
                if currentKeys.contains(candidate), candidate != current[index] { return nil }
                return candidate
            }
            // Ближайшая строка с прежним названием может оказаться другой
            // покупкой. Сохраняем за ней пару лишь при наличии альтернативы.
            let hasDirect = candidates.contains { item in
                if item.isPending == row.isPending {
                    return item.fingerprint.map(currentKeys.contains) == true
                        && item.amount == fresh.amount && item.bookedAt == fresh.bookedAt
                        && item.merchantRaw.lowercased().filter { !$0.isWhitespace }
                            == fresh.merchantRaw.lowercased().filter { !$0.isWhitespace }
                        && (item.mcc == nil || fresh.mcc == nil || item.mcc == fresh.mcc)
                }
                return available(item) != nil && HoldMatcher.matches(
                    hold: row.isPending ? fresh : item, posted: row.isPending ? item : fresh
                )
            }
            let keys = candidates.compactMap { item -> String? in
                guard !hasDirect || !reservedIDs.contains(item.id),
                      let candidate = available(item),
                      HoldMatcher.matches(hold: row.isPending ? transaction : item,
                                          posted: row.isPending ? item : transaction) else { return nil }
                return candidate
            }
            // Удалённое проведение оставляет только отпечаток. Не принимаем
            // его за новую покупку, когда ей подходит отдельный старый холд.
            if keys.isEmpty && (deleted || hasDirect) {
                direct.insert(index)
                continue
            }
            if keys.count == 1 { matches[index] = keys[0] }
            if keys.count > 1 { result.uncertain.insert(index) }
        }
        for group in Dictionary(grouping: matches.keys, by: { matches[$0] }).values where group.count > 1 {
            result.uncertain.formUnion(group)
            for index in group { matches[index] = nil }
        }
        return matches
    }

    /// Два одинаковых холда могли иметь номера 0 и 1. После проведения первого
    /// второй снова получает номер 0. Возвращаем его прежний номер только если
    /// в истории есть вся группа, а оставшиеся холды ещё действуют.
    private static func reservePendingRepeats(
        rows: [ParsedRow], previous: [ParsedRow], changed: Set<Int>, accountID: Account.ID,
        existing: Set<String>, active: Set<String>, corrected: inout [String]
    ) {
        guard rows.contains(where: \.isPending) else { return }
        var original = rows
        var groups: [String: [Int]] = [:]
        for index in changed where !rows[index].isPending {
            original[index] = previous[index]
            original[index].isPending = true
            groups[fingerprint(for: original[index], accountID: accountID, occurrence: 0)] = []
        }
        guard !groups.isEmpty else { return }
        for index in original.indices where original[index].isPending {
            let base = fingerprint(for: original[index], accountID: accountID, occurrence: 0)
            groups[base]?.append(index)
        }
        for indices in groups.values where indices.count > 1 {
            let keys = indices.enumerated().map {
                fingerprint(for: original[$0.element], accountID: accountID, occurrence: $0.offset)
            }
            let pending = zip(indices, keys).filter { rows[$0.0].isPending }
            guard keys.allSatisfy(existing.contains),
                  pending.allSatisfy({ active.contains($0.1) }) else { continue }
            for (index, key) in pending {
                corrected[index] = key
            }
        }
    }
}
