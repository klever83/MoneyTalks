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
            // У произвольного кода банка тоже может быть окончание «#1».
            // Номер повтора ставим перед таким кодом в отдельном пространстве ключей.
            if referenceHasNumber(reference) { return "ref2:\(occurrence):\(reference)" }
            return referenceKey(reference, occurrence: occurrence)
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

    /// Меняем только коды, которые могли совпасть с номером повтора.
    /// Например, в «ABC#1/fee» окончание однозначно и ключ остаётся прежним.
    private static func referenceHasNumber(_ reference: String) -> Bool {
        guard let marker = reference.lastIndex(of: "#") else { return false }
        let suffix = reference[reference.index(after: marker)...]
        guard let number = Int(suffix), number > 0 else { return false }
        return suffix == String(number)
    }

    private static func referenceKey(_ reference: String, occurrence: Int) -> String {
        occurrence == 0 ? "ref:\(reference)" : "ref:\(reference)#\(occurrence)"
    }

    /// Отпечатки для всех строк выписки с учётом повторов.
    /// Проверка отмены перед каждой строкой позволяет не хешировать остаток большой выписки.
    public static func fingerprints(
        for rows: [ParsedRow], accountID: Account.ID, checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [String] {
        var seen: [String: Int] = [:]
        return try rows.map { row in
            try checkCancellation?()
            let base = fingerprint(for: row, accountID: accountID, occurrence: 0)
            let occurrence = seen[base, default: 0]
            seen[base] = occurrence + 1
            return occurrence == 0 ? base : fingerprint(for: row, accountID: accountID, occurrence: occurrence)
        }
    }

    /// Делит строки на новые и уже импортированные. При отмене не возвращает неполную выборку.
    public static func split(
        _ rows: [ParsedRow],
        accountID: Account.ID,
        existing: Set<String>,
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> (new: [(row: ParsedRow, fingerprint: String)], duplicates: [ParsedRow]) {
        let result = try resolve(
            rows, accountID: accountID, existing: existing, checkCancellation: checkCancellation
        )
        return (result.new, result.duplicates)
    }

    /// Дата и сумма в истории доступны для правки, исходный отпечаток
    /// остаётся прежним. Среди одновременных платежей могут быть уже удалённые
    /// или перенесённые за окно поиска. Нужны только занятые номера этих серий.
    package static func missingRepeatKeys(
        for rows: [ParsedRow], accountID: Account.ID, existing: Set<String>,
        history: [FinanceTransaction], checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> Set<String> {
        guard !existing.isEmpty, history.contains(where: { $0.isPending && $0.deletedAt == nil })
        else { return [] }
        var seen = Set<Int64>()
        var concurrent = Set<Int64>()
        for row in rows where !row.isPending {
            try checkCancellation?()
            let time = Int64(row.bookedAt.timeIntervalSince1970)
            if !seen.insert(time).inserted { concurrent.insert(time) }
        }
        guard !concurrent.isEmpty else { return [] }
        var counts: [String: Int] = [:]
        var keys = Set<String>()
        for row in rows where !row.isPending && concurrent.contains(Int64(row.bookedAt.timeIntervalSince1970)) {
            try checkCancellation?()
            let base = fingerprint(for: row, accountID: accountID, occurrence: 0)
            let slot = counts[base, default: 0]
            counts[base] = slot + 1
            guard slot > 0 else { continue }
            keys.insert(base)
            keys.insert(fingerprint(for: row, accountID: accountID, occurrence: slot))
        }
        keys.formIntersection(existing)
        if !keys.isEmpty { keys.subtract(history.compactMap(\.fingerprint)) }
        return keys
    }

    struct Match {
        var new: [(row: ParsedRow, fingerprint: String)] = []
        /// Номера в исходной таблице нужны при ручной сверке одинаковых списаний.
        var newPositions: [Int] = []
        var duplicates: [ParsedRow] = []
        /// Прежняя вёрстка могла затронуть только сопоставление с холдом.
        /// Спор об уже проведённой покупке по-прежнему блокирует её запись.
        fileprivate var disputedHolds: [Int: Set<FinanceTransaction.ID>] = [:]
        fileprivate var restored: [Int: ParsedRow] = [:]
        var evidence = HoldMatcher.StatementEvidence()
        var fingerprints: Set<String> = []
        fileprivate var uncertain: Set<Int> = []
        fileprivate var fixedDescriptions: Set<Int> = []
        var deferredCount = 0
        var previousStatus: [String: (fingerprint: String, description: String, exactOnly: Bool)] = [:]

        /// Для замены холда по прежнему описанию требуем обе строки на стыке.
        func forHoldMatching(_ item: FinanceTransaction) -> FinanceTransaction {
            guard let key = item.fingerprint, evidence.disputed[key] == nil,
                  let previous = previousStatus[key] else { return item }
            var copy = item
            copy.fingerprint = previous.fingerprint
            copy.merchantRaw = previous.description
            return copy
        }
    }

    /// Отпечатки, по которым нашли дубли, нужны также для сверки сохранённых холдов.
    /// `initial` содержит исходные отпечатки тех же строк в том же порядке и для того же счёта.
    /// При отсутствии предварительного расчёта вычисляем их один раз перед сверкой.
    static func resolve(
        _ rows: [ParsedRow], accountID: Account.ID, existing: Set<String>,
        incomplete: Bool = false, accountHistory: [FinanceTransaction]? = nil, initial: [String]? = nil,
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> Match {
        let keys = try initial ?? fingerprints(for: rows, accountID: accountID, checkCancellation: checkCancellation)
        var result = Match()
        let matched = try matchingFingerprints(
            rows, accountID: accountID, existing: existing, incomplete: incomplete,
            accountHistory: accountHistory, initial: keys, result: &result, checkCancellation: checkCancellation
        )
        // Ранее буквальный номер с «#» мог обозначать ещё и повтор другой строки.
        // Если в истории только прежний ключ, не записываем вторую копию наугад.
        var numbered: [String: Int] = [:]
        for (index, row) in rows.enumerated() {
            if existing.isEmpty { break }
            if index.isMultiple(of: 64) { try checkCancellation?() }
            guard let reference = row.bankReference, referenceHasNumber(reference) else { continue }
            let prefix = row.isPending ? "p" : ""
            let code = prefix + "ref:" + reference
            let occurrence = numbered[code, default: 0]
            numbered[code] = occurrence + 1
            if existing.contains(prefix + referenceKey(reference, occurrence: occurrence)),
               !existing.contains(matched[index]) {
                result.uncertain.insert(index)
            }
        }
        let seeds = result.uncertain.union(result.disputedHolds.keys)
        for group in try repeatGroups(
            containing: seeds, in: rows, accountID: accountID,
            fixedDescriptions: result.fixedDescriptions, checkCancellation: checkCancellation
        ) {
            // Риск повторной записи касается всей нумерации. Спор о холде
            // касается только его кандидатов. У покупки с соседним номером
            // могут совпадать секунды и сумма в BYN, но отличаться валюта покупки.
            if incomplete || group.contains(where: { result.uncertain.contains($0) || rows[$0].isPending }) {
                result.uncertain.formUnion(group)
            }
        }
        for (index, fingerprint) in matched.enumerated() {
            if index.isMultiple(of: 64) { try checkCancellation?() }
            if existing.contains(fingerprint) {
                result.duplicates.append(rows[index])
                if !rows[index].isPending {
                    let row = result.restored[index] ?? rows[index]
                    result.evidence.repeated.append((row, fingerprint))
                    if result.restored[index] != nil { result.evidence.atBoundary.insert(fingerprint) }
                }
            } else if result.uncertain.contains(index) {
                result.deferredCount += 1
            } else {
                result.new.append((rows[index], fingerprint))
                result.newPositions.append(index + 1)
            }
            if !rows[index].isPending, let possible = result.disputedHolds[index] {
                // На повторе решение по одной строке не должно превращать
                // отложенную соседнюю строку в автоматическое проведение.
                result.evidence.disputed[fingerprint] = possible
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
    /// оба описания. Если прежнее имя уже занято прямой парой, оно не
    /// участвует в перенумерации. У такой строки проверяем только текущее имя.
    private static func repeatGroups(
        containing seeds: Set<Int>, in rows: [ParsedRow], accountID: Account.ID, fixedDescriptions: Set<Int> = [],
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [[Int]] {
        guard !seeds.isEmpty else { return [] }
        var groups: [String: [Int]] = [:]
        let keys = try rows.enumerated().map { index, row in
            try checkCancellation?()
            let current = fingerprint(for: row, accountID: accountID, occurrence: 0)
            let previous = row.previousPageDescription == nil || fixedDescriptions.contains(index)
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

    /// Код из холда восстанавливаем только для нумерации повторов. В самой
    /// операции остаётся значение из выписки, в том числе отсутствие MCC.
    private static func comparisonCode(
        for item: FinanceTransaction, rows: [ParsedRow], indices: [Int], keys: [String],
        history: PageExchange.History, pending: [FinanceTransaction],
        checkCancellation: (() throws -> Void)?
    ) rethrows -> Int? {
        guard item.mcc == nil, !item.isPending, item.deletedAt == nil, let batch = item.importBatchID,
              let archived = history.archived[batch],
              indices.filter({ history.saved[keys[$0]]?.importBatchID == batch }).count == 1
        else { return item.mcc }
        func original(_ index: Int) -> FinanceTransaction {
            let old = previousRow(rows[index])
            var candidate = item
            candidate.merchantRaw = old.description
            candidate.bookedAt = old.bookedAt
            return candidate
        }
        // В одной партии могут быть и другие проведения. Учитываем только
        // те холды, которым соответствует эта покупка до исправления переноса.
        let candidates = try archived.filter { hold in
            try checkCancellation?()
            return indices.contains { HoldMatcher.matches(hold: hold, posted: original($0)) }
        }
        guard candidates.count == 1, let prior = candidates.first, let inferred = prior.mcc else { return nil }
        // Точное проведение без кода сохраняет свой номер даже после ручной
        // замены. Код из архива может уточнить его только при совпадении двух
        // прежних операций по времени, сумме и именам на старой границе.
        let literal = indices.filter {
            rows[$0].mcc == nil && rows[$0].originalAmount == item.originalAmount
                && rows[$0].description == item.merchantRaw
        }
        if !literal.isEmpty {
            guard prior.bookedAt == item.bookedAt, prior.amount == item.amount,
                  try pending.contains(where: { hold in
                      try checkCancellation?()
                      guard hold.bookedAt == prior.bookedAt, hold.amount == prior.amount,
                            let code = hold.mcc, code != inferred else { return false }
                      return literal.contains { HoldMatcher.matches(hold: hold, posted: original($0)) }
                  }) else { return nil }
        }
        // Нельзя отдать номер строке с таким кодом, когда этот же MCC
        // подходит ещё не проведённой покупке.
        let shared = try pending.contains { hold in
            try checkCancellation?()
            guard hold.mcc == nil || hold.mcc == inferred else { return false }
            if HoldMatcher.sameDetails(hold: hold, posted: item) { return true }
            return indices.contains {
                rows[$0].previousPageDescription != nil && HoldMatcher.sameDetails(hold: hold, posted: original($0))
            }
        }
        return shared ? nil : inferred
    }

    /// После исправления переноса две разные покупки могут получить одно
    /// описание. Если банк поменял их местами, уже проведённая покупка
    /// сохраняет номер, подтверждённый MCC и валютной суммой. Переставляем
    /// только имеющиеся номера внутри одной группы, не меняя сами операции.
    private static func alignRepeats(
        _ rows: [ParsedRow], keys: [String], accountID: Account.ID, history: PageExchange.History,
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [String] {
        let live = history.saved
        guard !live.isEmpty else { return keys }
        let pending = live.values.filter(\.isPending)
        let groups = try Dictionary(grouping: rows.indices) { index in
            try checkCancellation?()
            return fingerprint(for: rows[index], accountID: accountID, occurrence: 0)
        }
        var result = keys
        for indices in groups.values where indices.count > 1 {
            guard indices.contains(where: { live[keys[$0]] != nil || history.deleted[keys[$0]] != nil })
            else { continue }
            var available = Set(indices)
            var remaining = Set(indices)
            for slot in indices {
                try checkCancellation?()
                guard let item = live[keys[slot]] ?? history.deleted[keys[slot]] else { continue }
                let code = try comparisonCode(
                    for: item, rows: rows, indices: indices, keys: keys, history: history,
                    pending: pending, checkCancellation: checkCancellation
                )
                var matches = remaining.filter { index in
                    let row = rows[index]
                    // Сумма уже учтена в отпечатке. При ручной правке она
                    // меняется только в истории. Номера банка суммы не содержат.
                    let sameAmount = (row.bankReference?.isEmpty ?? true) || row.amount == item.amount
                    return sameAmount && (row.mcc == nil || code == nil || row.mcc == code) &&
                        (row.originalAmount == nil || item.originalAmount == nil || row.originalAmount == item.originalAmount)
                }
                // Написание из проведения различает строки даже тогда, когда
                // внутри имени добавился пробел. Если все имена одинаковы,
                // банк мог лишь перенести MCC из холда в проведение.
                if matches.count > 1 {
                    let literal = matches.filter {
                        rows[$0].mcc == item.mcc && rows[$0].originalAmount == item.originalAmount
                            && rows[$0].description == item.merchantRaw
                    }
                    if !literal.isEmpty, code == item.mcc { matches = literal }
                    let exact = matches.filter { rows[$0].mcc == code }
                    if !exact.isEmpty { matches = exact }
                    let original = matches.filter { rows[$0].originalAmount == item.originalAmount }
                    if !original.isEmpty { matches = original }
                }
                // При равнозначных покупках храним исходный номер повтора.
                guard let winner = matches.contains(slot) ? slot : matches.min(), matches.allSatisfy({
                    rows[$0].mcc == rows[winner].mcc && rows[$0].originalAmount == rows[winner].originalAmount
                }) else { continue }
                result[winner] = keys[slot]
                remaining.remove(winner)
                available.remove(slot)
            }
            for (index, slot) in zip(remaining.sorted(), available.sorted()) {
                result[index] = keys[slot]
            }
        }
        return result
    }

    /// В прежнем импорте хвост первой покупки попадал к следующей. Требуем обе
    /// старые строки на конкретной границе страниц. Считаем повторы после выбора
    /// описаний, иначе следующая идентичная покупка займёт чужой порядковый номер.
    /// Если хотя бы одно из описаний обозначает канал, восстановленный отпечаток
    /// не даёт права переносить решение с холда.
    private static func matchingFingerprints(
        _ rows: [ParsedRow], accountID: Account.ID, existing: Set<String>, incomplete: Bool,
        accountHistory: [FinanceTransaction]?, initial: [String], result: inout Match,
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [String] {
        guard !existing.isEmpty, !initial.allSatisfy(existing.contains) else { return initial }
        let hasPages = rows.contains { $0.previousPageDescription != nil }
        // После частичного ответа следующая выгрузка может уместиться на
        // одном листе, а совпадающие по секунде списания поменяться местами.
        let hasHolds = accountHistory?.contains {
            $0.isPending && $0.deletedAt == nil && $0.accountID == accountID
        } == true
        guard hasPages || hasHolds else { return initial }
        let history = PageExchange.History(accountHistory ?? [], accountID: accountID, existing: existing)
        func ordered(_ items: [ParsedRow], keys: [String]? = nil) throws -> [String] {
            let keys = try keys ?? fingerprints(for: items, accountID: accountID, checkCancellation: checkCancellation)
            return try alignRepeats(
                items, keys: keys, accountID: accountID, history: history, checkCancellation: checkCancellation
            )
        }
        let current = try ordered(rows, keys: initial)
        guard hasPages else { return current }
        let previousRows = rows.map(previousRow)
        var previous = try fingerprints(for: previousRows, accountID: accountID, checkCancellation: checkCancellation)
        var selected = rows
        var paired: Set<Int> = []
        var changedStatus: Set<Int> = []
        var repeatKeys: [Int: String] = [:]
        var boundaries: [Int: [Int]] = [:]
        for index in rows.indices where rows[index].previousPageDescription != nil {
            for page in rows[index].previousPageBreaks {
                boundaries[page, default: []].append(index)
            }
        }
        let exchange = try PageExchange.resolve(
            rows: rows, previousRows: previousRows, accountID: accountID, history: history,
            previous: previous, current: current, existing: existing, checkCancellation: checkCancellation
        )
        // Прямая пара на стыке уже заняла прежнее имя. Повтор такой
        // строки не должен забирать её номер у соседнего проведения.
        result.fixedDescriptions = exchange.fixedDescriptions
        result.uncertain.formUnion(exchange.fixedDescriptions)
        result.disputedHolds = exchange.unverifiedHolds
        // Сохранённое решение по соседней строке не доказывает положение
        // разрыва на момент первого выбора. Проверяем, какие блокировки
        // были спорными до ответа. Учтённые дубли остаются на своих местах.
        var priorKeys = existing
        if !incomplete, hasHolds {
            let answers = try history.possibleAnswers(
                rows: rows, previousRows: previousRows, previous: previous, current: current,
                existing: existing, boundaries: boundaries, checkCancellation: checkCancellation
            )
            if !answers.isEmpty {
                priorKeys.subtract(answers)
                let prior = try PageExchange.resolve(
                    rows: rows, previousRows: previousRows, accountID: accountID, history: history.excluding(answers),
                    previous: previous, current: current, existing: priorKeys, checkCancellation: checkCancellation
                )
                for (index, candidates) in prior.unverifiedHolds where !rows[index].isPending {
                    result.disputedHolds[index, default: []].formUnion(candidates)
                }
            }
        }
        // Номер ожидающей операции мог поменяться ещё до текущей
        // выписки. Для проверки стыка нужен номер из исходной истории.
        for (index, group) in exchange.repeatKeys where rows[index].isPending {
            if let key = group[index] { previous[index] = "p" + key }
        }
        let currentExchange = exchange.current
        let exchanged = exchange.previous
        // Пользователь может решить спор о холде. Старое проведение или
        // пропуск суммы всё ещё означают риск двойной записи. Прямой дубль
        // не должен блокировать следующий номер покупки с тем же описанием.
        let manual = exchange.uncertain.filter { index in
            !incomplete && !rows[index].isPending && !rows[index].previouslySkippedAmount
                && !priorKeys.contains(previous[index]) && result.disputedHolds[index] != nil
        }
        let ambiguousExchange = exchange.uncertain.subtracting(manual)
        result.uncertain.formUnion(ambiguousExchange)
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
        let saved = accountHistory == nil ? nil : history.saved
        let currentIndex = Dictionary(zip(current, rows.indices), uniquingKeysWith: { first, _ in first })
        // Новая выписка может быть полной, хотя прежний парсер пропустил
        // соседнюю строку с разбитой суммой. Одного старого описания мало
        // для подтверждения дубля. В плане откладываем спорную строку,
        // пока проверка всей границы не подтвердит её соответствие.
        if accountHistory != nil {
            for index in rows.indices where rows[index].previousPageDescription != nil {
                let key = previous[index]
                let alternate = rows[index].isPending ? String(key.dropFirst()) : "p" + key
                let otherStatus = saved?[alternate].map { compatible(rows[index], $0) } == true
                if existing.contains(key) || otherStatus || exchanged[index] != nil,
                   currentIndex[key] == nil, !existing.contains(current[index]) {
                    result.uncertain.insert(index)
                }
            }
        }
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
        // При повторной загрузке часть стыка может быть из старого
        // импорта, а часть — из нового. Требуем сохранённую операцию
        // с совпадающими реквизитами, одного отпечатка соседа недостаточно.
        func priorIsRecorded(at peer: Int, includingSameStatus: Bool) -> Bool {
            if includingSameStatus, let item = history.saved[previous[peer]], compatible(rows[peer], item) {
                return true
            }
            // При новом курсе у холда была другая сумма в валюте счёта.
            // Его исходный ключ уже найден по сумме в валюте покупки.
            let old = exchanged[peer] ?? previous[peer]
            let opposite = rows[peer].isPending ? String(old.dropFirst()) : "p" + old
            return history.saved[opposite].map { compatible(rows[peer], $0) } == true
        }
        let activeHolds = history.saved.values.filter(\.isPending)
        for indices in boundaries.values where indices.count >= 2 {
            try checkCancellation?()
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
                if existing.contains(key) || existing.contains(alternate) { return true }
                // Отдельное предупреждение (например, о заблокированных
                // суммах) не отменяет проверку двух прочитанных строк.
                // Снятие и замена холдов по-прежнему запрещены в HoldMatcher
                // до получения полной выписки.
                if rows[index].previouslySkippedAmount {
                    return indices.contains { peer in
                        peer != index && !rows[peer].previouslySkippedAmount
                            && priorIsRecorded(at: peer, includingSameStatus: true)
                    }
                }
                guard !incomplete, let neighbor = history.saved[current[index]], compatible(rows[index], neighbor) else {
                    return false
                }
                // Уже записанный сосед подтверждает пропущенный перенос.
                // Но после частичного ответа его появление не должно
                // вытеснить спор о холде с текущим именем покупки.
                return indices.contains { peer in
                    guard peer != index, priorIsRecorded(at: peer, includingSameStatus: false) else { return false }
                    if priorKeys.contains(current[index]) || rows[peer].isPending { return true }
                    let posted = rows[peer].holdCandidate(accountID: accountID, fingerprint: current[peer])
                    return !activeHolds.contains { HoldMatcher.sameDetails(hold: $0, posted: posted) }
                }
            }) else { continue }
            for index in indices {
                let key = previous[index]
                // Если сначала провели соседнюю покупку, она могла занять
                // прежний ключ этой строки. Не забираем у неё точный дубль,
                // пока по старому ключу ещё есть отдельный действующий холд.
                if let group = exchange.repeatKeys[index] {
                    repeatKeys.merge(group) { first, _ in first }
                }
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
        var corrected = try ordered(selected)
        // После замены холда одна строка пары уже записана с новым описанием,
        // соседняя — со старым. Проверяем всю серию повторов в обоих вариантах.
        let mixed = paired.filter { existing.contains(current[$0]) && current[$0] != previous[$0] }
        if !mixed.isEmpty {
            var preferred = selected
            for index in mixed { preferred[index] = rows[index] }
            let candidate = try ordered(preferred)
            // Независимые покупки на разных стыках могли быть сохранены
            // разными версиями приложения. Не сравниваем всю выписку одним числом.
            for group in try repeatGroups(
                containing: Set(mixed), in: rows, accountID: accountID, checkCancellation: checkCancellation
            ) {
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
        for (index, key) in repeatKeys where rows[index].isPending {
            corrected[index] = "p" + key
        }
        // Не теряем точные совпадения. Полностью актуальная история
        // проверена до сверки со старыми описаниями.
        guard paired.allSatisfy({ existing.contains(corrected[$0]) }),
              existing.intersection(corrected).count >= existing.intersection(current).count else { return current }
        for index in paired { result.restored[index] = selected[index] }
        result.uncertain.subtract(paired)
        result.uncertain.subtract(changedStatus)
        guard !changedStatus.isEmpty || !repeatKeys.isEmpty else { return corrected }
        let active = saved.map { Set($0.keys) }
        var comparison = selected
        if let active {
            try reservePendingRepeats(
                rows: selected, previous: previousRows, changed: changedStatus, accountID: accountID,
                existing: existing, active: active, corrected: &corrected, checkCancellation: checkCancellation
            )
        }
        // При смене порядка и курса положение в строке больше не определяет
        // номер холда. Занимаем только подтверждённые в истории номера.
        for (index, key) in repeatKeys where rows[index].isPending {
            corrected[index] = "p" + key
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
        var confirmed: Set<Int> = []
        for index in changedStatus.sorted() {
            let old = exchanged[index] ?? previous[index]
            let other = rows[index].isPending ? String(old.dropFirst()) : "p" + old
            guard active?.contains(other) != false else { continue }
            let key = corrected[index]
            let alternate = rows[index].isPending ? String(key.dropFirst()) : "p" + key
            // Если второй холд всё ещё есть в выписке, HoldMatcher не будет
            // проводить его. Для первой покупки свободный номер не нужен.
            let resolved = exchange.repeatKeys[index]?[index] != nil
            if existing.contains(key) || (!resolved && active?.contains(alternate) == true && !shown.contains(alternate)) {
                // Текущий номер мог занять и второй холд. Сопоставляем старый
                // только при наличии отдельной строки для каждого из двух.
                let base = fingerprint(for: selected[index], accountID: accountID, occurrence: 0)
                guard let available = free[base]?.popLast() else { continue }
                corrected.swapAt(index, available)
            }
            comparison[index] = previousRows[index]
            if exchanged[index] != nil { confirmed.insert(index) }
        }
        // Перенумеровываем и соседние одинаковые покупки. Иначе при подмене
        // одного описания две строки могут получить один отпечаток холда.
        var comparisonKeys = try fingerprints(for: comparison, accountID: accountID, checkCancellation: checkCancellation)
        var reserved = exchange.comparisonKeys(for: confirmed)
        for (index, key) in repeatKeys where !rows[index].isPending {
            reserved[index] = key
        }
        for (index, key) in reserved { comparisonKeys[index] = key }
        for index in rows.indices where comparisonKeys[index] != corrected[index] {
            // Отпечаток игнорирует пробелы. В сохранённой строке название
            // канала могло быть целым, хотя оба разбора PDF разбили слово.
            let prior = comparisonKeys[index]
            let opposite = rows[index].isPending ? String(prior.dropFirst()) : "p" + prior
            if HoldMatcher.isChannel(rows[index].holdCandidate(accountID: accountID))
                || HoldMatcher.isChannel(previousRows[index].holdCandidate(accountID: accountID))
                || saved?[opposite].map({ HoldMatcher.isChannel($0) }) == true {
                result.uncertain.insert(index)
                continue
            }
            // Повтор с тем же описанием мог только сменить номер. Для него
            // сохраняем штатный поиск по времени, валюте, сумме и продавцу.
            result.previousStatus[corrected[index]] = (
                comparisonKeys[index], comparison[index].description, changedStatus.contains(index) || reserved[index] != nil
            )
        }
        return corrected
    }

    /// Два одинаковых холда могли иметь номера 0 и 1. После проведения первого
    /// второй снова получает номер 0. Возвращаем его прежний номер только если
    /// в истории есть вся группа, а оставшиеся холды ещё действуют.
    private static func reservePendingRepeats(
        rows: [ParsedRow], previous: [ParsedRow], changed: Set<Int>, accountID: Account.ID,
        existing: Set<String>, active: Set<String>, corrected: inout [String],
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows {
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
            try checkCancellation?()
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
