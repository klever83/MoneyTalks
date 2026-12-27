import Domain
import Foundation

/// Сверяет холды на стыках листов после изменения курса, порядка или описания.
///
/// Одинаковая сумма в валюте покупки может встретиться несколько раз. Сначала
/// распределяем совместимые строки по всей группе, включая соседние покупки без
/// переноса. Только после подтверждения стыка можно подставить прежний отпечаток
/// для проверки холда. В базу по-прежнему записывается фактическая сумма выписки.
struct PageExchange {
    var current: Set<Int> = []
    var previous: [Int: String] = [:]
    var uncertain: Set<Int> = []
    /// У канала одинаковые суммы и подписи не доказывают, что платёж один.
    /// Эти строки не участвуют в выборе холда и не блокируют соседнюю покупку.
    private(set) var unverifiedChannels: Set<Int> = []

    /// Номера продолжающих действовать холдов и соответствующих им проведений.
    /// Принимаются только вместе с подтверждённым стыком в той же группе.
    private(set) var repeatKeys: [Int: [Int: String]] = [:]

    private var candidates: [Int: [String]] = [:]
    private var assigned: [Int: Option] = [:]

    /// В HoldMatcher передаём распределение целиком, иначе соседний платёж
    /// с исходным курсом может повторно забрать номер уже занятого холда.
    /// Учитываем только группы, в которых подтвердился сам перенос.
    func comparisonKeys(for confirmed: Set<Int>) -> [Int: String] {
        guard !confirmed.isEmpty else { return [:] }
        var peers: [String: [Int]] = [:]
        for (index, keys) in candidates {
            for key in keys { peers[key, default: []].append(index) }
        }
        var pending = Array(confirmed)
        var seen = confirmed
        var keys: [Int: String] = [:]
        while let index = pending.popLast() {
            if let option = assigned[index], !option.legacy || confirmed.contains(index) {
                keys[index] = option.key
            }
            for key in candidates[index] ?? [] {
                for peer in peers.removeValue(forKey: key) ?? [] where seen.insert(peer).inserted {
                    pending.append(peer)
                }
            }
        }
        return keys
    }

    private struct Option {
        var key: String
        var legacy: Bool
        var exact: Bool
        var distance: TimeInterval
    }

    /// Для сверки нужны сразу две части одной истории. Живая операция
    /// может заменить холд. Уже заменённый холд служит только подтверждением
    /// старого описания или MCC для проведения из той же партии.
    struct History {
        let saved: [String: FinanceTransaction]
        var archived: [UUID: [FinanceTransaction]] = [:]
        /// По номеру повтора отличаем новую покупку от старого холда после отмены.
        var archivedByKey: [String: FinanceTransaction] = [:]
        /// Отпечаток вручную удалённой покупки нужен при распределении номеров
        /// повторов. Он не подтверждает наличие действующей операции или холда.
        var deleted: [String: FinanceTransaction] = [:]

        init(_ items: [FinanceTransaction], accountID: Account.ID, existing: Set<String>) {
            var active: [String: FinanceTransaction] = [:]
            for item in items where item.accountID == accountID && item.source == .imported {
                guard let key = item.fingerprint else { continue }
                if item.deletedAt == nil {
                    active[key] = item
                } else if item.isPending, let batch = item.supersededByBatchID, existing.contains(key) {
                    archived[batch, default: []].append(item)
                    archivedByKey[key] = item
                } else if item.supersededByBatchID == nil, existing.contains(key) {
                    deleted[key] = item
                }
            }
            saved = active
        }
    }

    static func resolve(
        rows: [ParsedRow], previousRows: [ParsedRow], accountID: Account.ID, history: History,
        previous: [String], current: [String], existing: Set<String>,
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> Self {
        var result = Self()
        let saved = history.saved
        result.repeatKeys = try repeatedHolds(
            rows: rows, previousRows: previousRows, previous: previous, current: current,
            saved: saved, existing: existing, accountID: accountID,
            uncertain: &result.uncertain, checkCancellation: checkCancellation
        )
        for (index, group) in result.repeatKeys where !rows[index].isPending {
            if let key = group[index] {
                result.previous[index] = key
            } else {
                // Уже проведённая покупка не может занять оставшийся холд,
                // даже когда банк опустил её MCC.
                result.current.insert(index)
            }
        }
        // Банк вправе перенести проведение на другое время. При следующей
        // загрузке старого отпечатка на эту дату нет. Сохранившийся в базе
        // холд подтверждает стык только вместе с проведением из той же партии.
        let archived = history.archived
        let keys = Set(current)
        let shown = Set(previous).union(keys)
        // Перестановка меняет номера всей серии одинаковых покупок. Если
        // признак сохранился только у одной строки, проверяем и её соседей.
        func alternate(_ index: Int) -> String {
            rows[index].isPending ? String(previous[index].dropFirst()) : "p" + previous[index]
        }
        func groupKey(_ index: Int) -> String {
            ImportDeduplicator.fingerprint(for: previousRows[index], accountID: accountID, occurrence: 0)
        }
        var reordered: Set<String> = []
        for (index, row) in rows.enumerated() {
            try checkCancellation?()
            guard let item = saved[alternate(index)] else { continue }
            let wrongCode = item.mcc != nil && row.mcc != nil && row.mcc != item.mcc
            let wrongAmount = item.originalAmount != nil && row.originalAmount != nil
                && row.originalAmount != item.originalAmount
            if wrongCode || wrongAmount { reordered.insert(groupKey(index)) }
        }
        let boundaries = rows.indices.filter { index in
            guard rows[index].previousPageDescription != nil, result.repeatKeys[index] == nil else { return false }
            let key = previous[index]
            let opposite = alternate(index)
            let row = rows[index]
            if !row.isPending, var posted = saved[current[index]], !posted.isPending,
               let batch = posted.importBatchID, let prior = archived[batch],
               row.mcc == nil || posted.mcc == nil || row.mcc == posted.mcc,
               row.originalAmount == nil || posted.originalAmount == nil || row.originalAmount == posted.originalAmount {
                posted.merchantRaw = previousRows[index].description
                posted.bookedAt = previousRows[index].bookedAt
                posted.fingerprint = key
                if prior.contains(where: { HoldMatcher.matches(hold: $0, posted: posted) }) {
                    result.current.insert(index)
                    return false
                }
            }
            // Устойчивые номера сверяются обычным путём. Удалённый холд
            // не даёт разрешения выбрать вместо него другой.
            if existing.contains(opposite) {
                guard saved[opposite] != nil, reordered.contains(groupKey(index)) else { return false }
            }
            guard !existing.contains(key) || keys.contains(key) else { return false }
            // Номера уже распределены с учётом MCC и исходной суммы.
            // Валютная покупка подтверждает только свой экземпляр повтора.
            if existing.contains(current[index]), let item = saved[current[index]], item.originalAmount != nil,
               item.isPending == row.isPending, item.bookedAt == row.bookedAt,
               ReflowedStatement.compatible(item, row),
               ReflowedStatement.compact(item.merchantRaw) == ReflowedStatement.compact(row.description) {
                result.current.insert(index)
            }
            return row.originalAmount != nil || result.current.contains(index) || saved[opposite] != nil
        }
        guard !boundaries.isEmpty else { return result }
        let originals = Set(boundaries.compactMap { rows[$0].originalAmount })
        let amounts = Set(boundaries.map { rows[$0].amount })
        let targets = saved.values.filter { item in
            guard let key = item.fingerprint, existing.contains(key), !shown.contains(key) else { return false }
            return amounts.contains(item.amount) || item.originalAmount.map(originals.contains) == true
        }
        let byOriginal = Dictionary(grouping: targets, by: \.originalAmount)
        let byAmount = Dictionary(grouping: targets, by: \.amount)
        let boundary = Set(boundaries)
        var options: [Int: [Option]] = [:]
        for (index, row) in rows.enumerated() {
            try checkCancellation?()
            let atBreak = boundary.contains(index)
            guard atBreak || (row.previousPageDescription == nil && !existing.contains(current[index])) else { continue }
            var group = byAmount[row.amount] ?? []
            if let amount = row.originalAmount {
                group += (byOriginal[amount] ?? []).filter { $0.amount != row.amount }
            }
            guard !group.isEmpty else { continue }
            let fresh = FinanceTransaction(
                accountID: accountID, bookedAt: row.bookedAt, amount: row.amount,
                originalAmount: row.originalAmount, merchantRaw: row.description, mcc: row.mcc,
                source: .imported, fingerprint: current[index], isPending: row.isPending
            )
            var old = fresh
            old.merchantRaw = previousRows[index].description
            old.bookedAt = previousRows[index].bookedAt
            old.fingerprint = previous[index]
            let channel = atBreak && (HoldMatcher.isChannel(fresh.merchantRaw) || HoldMatcher.isChannel(old.merchantRaw))
            // При двух похожих платежах канала слабый кандидат не должен затмить
            // точное совпадение. Строку с тем же номером повтора проверяем по
            // исходному ключу до перебора соседей, в обоих порядках импорта.
            if channel {
                let key = row.isPending ? String(current[index].dropFirst()) : "p" + current[index]
                if let exact = saved[key], !shown.contains(key), existing.contains(key),
                   exact.isPending != row.isPending,
                   HoldMatcher.matches(hold: row.isPending ? fresh : exact, posted: row.isPending ? exact : fresh) {
                    result.current.insert(index)
                    continue
                }
            }
            for item in group where item.isPending != row.isPending {
                try checkCancellation?()
                guard let fingerprint = item.fingerprint else { continue }
                func matches(_ candidate: FinanceTransaction) -> Bool {
                    HoldMatcher.matches(hold: row.isPending ? candidate : item, posted: row.isPending ? item : candidate)
                }
                let legacy = !matches(fresh)
                // При переоценке в валюте счёта меняется отпечаток. Если старое
                // или новое описание указывает на канал, недостаточно совпадения
                // в исходной валюте. Оставляем платёж на проверку без второй записи.
                if atBreak, legacy, channel || HoldMatcher.isChannel(item.merchantRaw) {
                    func sameDetails(_ candidate: FinanceTransaction) -> Bool {
                        HoldMatcher.sameDetails(
                            hold: row.isPending ? candidate : item, posted: row.isPending ? item : candidate
                        )
                    }
                    if sameDetails(old) || sameDetails(fresh) { result.unverifiedChannels.insert(index) }
                    continue
                }
                guard !legacy || (atBreak && matches(old)) else { continue }
                // Без подтверждения исходной валютной суммы меняется только
                // номер повтора. Соседний платёж с другой датой не подходит.
                if legacy, row.originalAmount == nil || item.originalAmount == nil {
                    guard item.bookedAt == old.bookedAt else { continue }
                }
                let key = row.isPending ? "p" + fingerprint : String(fingerprint.dropFirst())
                let candidate = legacy ? old : fresh
                options[index, default: []].append(Option(
                    key: key, legacy: legacy, exact: key == candidate.fingerprint,
                    distance: abs(item.bookedAt.timeIntervalSince(candidate.bookedAt))
                ))
            }
        }
        result.candidates = options.mapValues { $0.map(\.key) }
        result.assigned = try assign(&options, checkCancellation: checkCancellation)
        for index in boundaries {
            if let choice = result.assigned[index] {
                if choice.legacy {
                    result.previous[index] = choice.key
                    result.current.remove(index)
                } else {
                    result.current.insert(index)
                }
            } else if options[index]?.isEmpty == false {
                result.uncertain.insert(index)
            } else if existing.contains(current[index]), saved[current[index]] == nil {
                // Удалённая вручную покупка оставила только отпечаток.
                result.current.insert(index)
            }
        }
        return result
    }

    /// После частичного проведения банк нумерует оставшиеся холды с нуля.
    /// Сопоставляем их одновременно с проведениями по доступным MCC
    /// и исходным суммам. При конкуренции за показанный холд порядок строк ненадёжен.
    private static func repeatedHolds(
        rows: [ParsedRow], previousRows: [ParsedRow], previous: [String], current: [String],
        saved: [String: FinanceTransaction], existing: Set<String>, accountID: Account.ID,
        uncertain: inout Set<Int>, checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [Int: [Int: String]] {
        // Банк может сдвинуть время проведения. Проверяем его в окне
        // HoldMatcher только после подбора операций с одним описанием.
        let merchant = ReflowedStatement.compact
        let indices = previousRows.indices.filter { previousRows[$0].bankReference == nil }
        // Строки могли совпадать до исправления описания, после него
        // либо в обеих версиях. Каждую связанную группу сверяем один раз,
        // чтобы разные стыки не назначили один холд разным покупкам.
        var old = try Dictionary(grouping: indices) { index in
            try checkCancellation?()
            return merchant(previousRows[index].description)
        }
        var fresh = try Dictionary(grouping: indices) { index in
            try checkCancellation?()
            return merchant(rows[index].description)
        }
        var visited = Set<Int>()
        var repeated: [[Int]] = []
        for seed in indices where rows[seed].previousPageDescription != nil && visited.insert(seed).inserted {
            var component = [seed]
            var cursor = 0
            while cursor < component.count {
                try checkCancellation?()
                let current = component[cursor]
                cursor += 1
                let before = old.removeValue(forKey: merchant(previousRows[current].description)) ?? []
                let after = fresh.removeValue(forKey: merchant(rows[current].description)) ?? []
                for peer in before + after where visited.insert(peer).inserted { component.append(peer) }
            }
            if component.count > 1 { repeated.append(component) }
        }
        guard !repeated.isEmpty else { return [:] }
        let holds = Dictionary(grouping: saved.values.filter { $0.isPending }) { merchant($0.merchantRaw) }
        let currentKeys = Set(current)
        var result: [Int: [Int: String]] = [:]
        for indices in repeated {
            let remaining = indices.filter { index in
                if rows[index].isPending { return true }
                // Уже проведённая покупка на стыке важнее похожего холда
                // в соседней выписке. Её номер может занять только явно
                // показанный в этой выписке повтор.
                if existing.contains(previous[index]) && !currentKeys.contains(previous[index]) { return false }
                return saved[current[index]] == nil
            }
            guard !remaining.isEmpty, indices.allSatisfy({ index in
                guard !rows[index].isPending, let posted = saved[current[index]] else { return true }
                let row = rows[index]
                return !posted.isPending && (row.mcc == nil || posted.mcc == nil || row.mcc == posted.mcc)
                    && (row.originalAmount == nil || posted.originalAmount == nil || row.originalAmount == posted.originalAmount)
            }) else { continue }
            var options: [Int: [Option]] = [:]
            for index in remaining {
                try checkCancellation?()
                let row = previousRows[index]
                let posted = FinanceTransaction(
                    accountID: accountID, bookedAt: row.bookedAt, amount: row.amount,
                    originalAmount: row.originalAmount, merchantRaw: row.description, mcc: row.mcc,
                    source: .imported
                )
                for item in holds[merchant(row.description)] ?? [] {
                    try checkCancellation?()
                    guard let key = item.fingerprint, key.hasPrefix("ph:"), existing.contains(key),
                          !row.isPending || (row.amount == item.amount && row.bookedAt == item.bookedAt),
                          HoldMatcher.matches(hold: item, posted: posted) else { continue }
                    options[index, default: []].append(Option(key: key, legacy: true, exact: false, distance: 0))
                }
            }
            // Если все подходящие холды однозначно остаются в выписке,
            // отдельная покупка вне стыка не может быть их проведением.
            let shown = Set(options.compactMap { index, choices in
                rows[index].isPending && choices.count == 1 ? choices[0].key : nil
            })
            for index in remaining where !rows[index].isPending && rows[index].previousPageDescription == nil {
                if options[index]?.allSatisfy({ shown.contains($0.key) }) == true {
                    options[index] = nil
                }
            }
            // Отдельная новая покупка у того же продавца без подходящих
            // холдов не должна мешать сверке прежних покупок.
            guard !options.isEmpty else { continue }
            let candidates = options.keys
            let keyCount = Set(options.values.flatMap { $0.map(\.key) }).count
            let pairs: [Int: Option] = keyCount == candidates.count
                ? try assign(&options, checkCancellation: checkCancellation) : [:]
            guard pairs.count == candidates.count else {
                // На видимом стыке порядок строк помогает различить одинаковые
                // холды. При восстановленном стыке порядок мог измениться.
                let reconstructed = indices.contains { ReflowedStatement.hasReconstructedBoundary(rows[$0]) }
                let hasPosting = candidates.contains { !rows[$0].isPending }
                if candidates.contains(where: { rows[$0].isPending }),
                   candidates.count > keyCount || (reconstructed && hasPosting) {
                    uncertain.formUnion(candidates)
                }
                continue
            }
            let keys = pairs.mapValues { String($0.key.dropFirst()) }
            for index in indices where rows[index].previousPageDescription != nil {
                if keys[index] != nil || (!rows[index].isPending && saved[current[index]] != nil) {
                    result[index] = keys
                }
            }
        }
        return result
    }

    /// Разбираем однозначные пары до тех пор, пока появляются новые. Один
    /// холд не может достаться двум строкам. Расстояние помогает выбрать строку
    /// для одного холда, но не один из нескольких прежних холдов для переноса
    /// личной заметки. При неоднозначности сохраняем варианты для отсрочки.
    private static func assign(
        _ options: inout [Int: [Option]], checkCancellation: (() throws -> Void)?
    ) rethrows -> [Int: Option] {
        var result: [Int: Option] = [:]
        while !options.isEmpty {
            try checkCancellation?()
            let singles = options.compactMapValues { $0.count == 1 ? $0.first : nil }
            // Если один платёж подходит только одному холду, сохраняем его
            // раньше точного совпадения соседа с несколькими альтернативами.
            // Когда альтернативы есть у обоих, точный отпечаток разрешает выбор.
            let reserved = Set(singles.values.map(\.key))
            var proposals = singles
            for (index, choices) in options where choices.count > 1 {
                if let exact = choices.first(where: \.exact), !reserved.contains(exact.key) {
                    proposals[index] = exact
                }
            }
            let groups = Dictionary(grouping: proposals, by: { $0.value.key })
            var used: Set<String> = []
            for (key, group) in groups {
                let exact = group.filter { $0.value.exact }
                let choices = exact.isEmpty ? group : exact
                let distance = choices.map(\.value.distance).min()
                let nearest = choices.filter { $0.value.distance == distance }
                guard nearest.count == 1, let winner = nearest.first else { continue }
                result[winner.key] = winner.value
                options[winner.key] = nil
                used.insert(key)
            }
            guard !used.isEmpty else { break }
            options = options.compactMapValues { choices in
                let remaining = choices.filter { !used.contains($0.key) }
                return remaining.isEmpty ? nil : remaining
            }
        }
        return result
    }
}
