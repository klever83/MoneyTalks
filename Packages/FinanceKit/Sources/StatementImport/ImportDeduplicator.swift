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
    /// `initial` содержит исходные отпечатки тех же строк в том же порядке и для того же счёта.
    /// При отсутствии предварительного расчёта вычисляем их один раз перед сверкой.
    static func resolve(
        _ rows: [ParsedRow], accountID: Account.ID, existing: Set<String>, incomplete: Bool = false,
        accountHistory: [FinanceTransaction]? = nil, initial: [String]? = nil,
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> Match {
        var keys = try initial ?? fingerprints(for: rows, accountID: accountID, checkCancellation: checkCancellation)
        // Выделяем точные совпадения до поиска старых переносов. При перестановке
        // одинаковых покупок номер 0 может оказаться у строки с другим MCC.
        // В этом случае прямой повтор может занимать второе место в документе.
        // Номер холда может принадлежать архиву. Даже при полном совпадении
        // ключей сверяем смешанные статусы, чтобы не отменить видимый холд.
        let mixed = rows.contains(where: \.isPending) && rows.contains { !$0.isPending }
        if !existing.isEmpty, mixed || !keys.allSatisfy(existing.contains),
           let accountHistory, rows.contains(where: { $0.pageDetail != nil }) {
            keys = try alignRepeats(
                rows, keys: keys, accountID: accountID, existing: existing,
                history: PageExchange.History(accountHistory, accountID: accountID, existing: existing),
                checkCancellation: checkCancellation
            )
        }
        var result = Match()
        let comparison = try ReflowedStatement.comparison(
            rows, accountID: accountID, existing: existing, initial: keys,
            history: accountHistory, uncertain: &result.uncertain, checkCancellation: checkCancellation
        )
        var matched = try matchingFingerprints(
            comparison, accountID: accountID, existing: existing, incomplete: incomplete,
            accountHistory: accountHistory, initial: keys, result: &result, checkCancellation: checkCancellation
        )
        if !result.uncertain.isEmpty {
            for group in try repeatGroups(
                containing: result.uncertain, in: rows, accountID: accountID, checkCancellation: checkCancellation
            ) {
                // Номер повтора не учитывает MCC. При неполном названии
                // отделяем только заведомо другие покупки той же группы.
                // Стыки с заменой ключа и неизвестные коды остаются целиком
                // на проверке, как и прежде.
                let seeds = group.filter(result.uncertain.contains)
                guard group.count > 1, seeds.allSatisfy({ rows[$0].unassignedPageTail != nil }),
                      group.allSatisfy({ i in
                          let row = rows[i]
                          return row.pageDetail != nil && row.mcc != nil && matched[i] == keys[i]
                              && (row.previousPageDescription == nil || row.previousPageDescription == row.description)
                              && (row.previousPageDate == nil || row.previousPageDate == row.bookedAt)
                      }) else {
                    result.uncertain.formUnion(group)
                    continue
                }
                let codes = Set(seeds.map { rows[$0].mcc })
                let free = group.filter { !existing.contains(matched[$0]) }.sorted()
                let deferred = free.filter { codes.contains(rows[$0].mcc) }
                result.uncertain.formUnion(deferred)
                // Записываемые покупки идут первыми среди свободных номеров.
                // Иначе отсрочка оставит пропуск перед новым отпечатком.
                guard !deferred.isEmpty, deferred.count < free.count else { continue }
                let independent = free.filter { !result.uncertain.contains($0) }
                let slots = free.map { matched[$0] }
                for (i, key) in zip(independent + deferred, slots) { matched[i] = key }
            }
        }
        // Если фрагмент не перешёл к соседу, проверяем потерю строки
        // отдельно, сохраняя уже подтверждённые стыки и решения по холдам.
        let review = try PageDescriptionReview.deferred(
            rows, accountID: accountID, initial: keys, matched: &matched, existing: existing,
            history: accountHistory, checkCancellation: checkCancellation
        )
        for (index, fingerprint) in matched.enumerated() {
            if index.isMultiple(of: 64) { try checkCancellation?() }
            if review.contains(index) {
                result.deferredCount += 1
            } else if existing.contains(fingerprint) {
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
        containing seeds: Set<Int>, in rows: [ParsedRow], accountID: Account.ID,
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [[Int]] {
        guard !seeds.isEmpty else { return [] }
        var groups: [String: [Int]] = [:]
        let keys = try rows.enumerated().map { index, row in
            try checkCancellation?()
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

    // В отпечатке нет пробелов. Банк может склеить MOBILE BANK в MOBILEBANK,
    // а при проведении разделить слова. Нормализатор удаляет отдельное слово BANK.
    private static let compactChannels = MerchantNormalizer.channelKeys.map { key in
        key.filter { !$0.isWhitespace }
    }

    /// После исправления переноса две разные покупки могут получить одно
    /// описание. Если банк поменял их местами, уже проведённая покупка
    /// сохраняет номер, подтверждённый MCC и валютной суммой. Переставляем
    /// номера внутри одной группы, учитывая оба статуса, не меняя сами операции.
    private static func alignRepeats(
        _ rows: [ParsedRow], keys: [String], accountID: Account.ID,
        existing: Set<String>, history: PageExchange.History,
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [String] {
        let live = history.saved
        guard !live.isEmpty || !history.deleted.isEmpty else { return keys }
        let groups = try Dictionary(grouping: rows.indices) { index in
            try checkCancellation?()
            return fingerprint(for: rows[index], accountID: accountID, occurrence: 0)
        }
        var result = keys
        let shown = Set(keys)
        // Чтобы определить, какие проведения уже сохранены, сначала выравниваем
        // их номера. Порядок обхода словаря не должен влиять на остаток по счёту.
        let postedGroups = groups.values.filter { $0.count > 1 && !rows[$0[0]].isPending }
        let pendingGroups = groups.values.filter { rows[$0[0]].isPending }
        // Дополнительная покупка при занятом номере хранит исходный ключ
        // группы и суффикс повтора. Даже после отката всей предыдущей партии
        // для сверки не нужны отредактированная дата и число прежних строк.
        var extraHolds: [String: [String]] = [:]
        if !pendingGroups.isEmpty {
            for source in [live, history.archivedByKey, history.deleted] {
                for key in source.keys {
                    try checkCancellation?()
                    guard key.hasPrefix("ph:"), let marker = key.firstIndex(of: "#") else { continue }
                    extraHolds[String(key[..<marker]), default: []].append(key)
                }
            }
        }
        for indices in postedGroups + pendingGroups {
            guard indices.contains(where: { rows[$0].previousPageDescription != nil || rows[$0].pageDetail != nil })
            else { continue }
            var available = Set(indices)
            var remaining = Set(indices)
            // При новом экспорте банк может убрать MCC или исходную сумму.
            // Отсутствие значения допустимо, конфликт известных значений — нет.
            func match(_ item: FinanceTransaction, code: Int?) -> Int? {
                var matches = remaining.filter { index in
                    let row = rows[index]
                    return (row.mcc == nil || code == nil || row.mcc == code) && row.amount == item.amount &&
                        (row.originalAmount == nil || item.originalAmount == nil || row.originalAmount == item.originalAmount)
                }
                // Две одинаковые подходящие покупки не дают права отдать номер
                // третьей с иным MCC. Из равнозначных выбираем первую прямую
                // строку, оставляя следующие номера восстановленным описаниям.
                if matches.count > 1 {
                    let exact = matches.filter { rows[$0].mcc == code }
                    if !exact.isEmpty { matches = exact }
                    let original = matches.filter { rows[$0].originalAmount == item.originalAmount }
                    if !original.isEmpty { matches = original }
                    let direct = matches.filter { rows[$0].previousPageDescription == nil }
                    if !direct.isEmpty { matches = direct }
                }
                guard let winner = matches.min(), matches.allSatisfy({
                    rows[$0].mcc == rows[winner].mcc && rows[$0].originalAmount == rows[winner].originalAmount
                }) else { return nil }
                return winner
            }

            // Сначала возвращаем номера сохранённым повторам. Среди остальных
            // учитываем номер подходящего холда (в обратном порядке — проведения).
            // Иначе при перестановке строк его может занять покупка с другим MCC.
            let first = indices[0]
            let pending = keys[first].hasPrefix("ph:")
            let posted = pending ? groups[String(keys[first].dropFirst())] : nil
            // В смешанной группе прежний номер холда важнее номера соседнего
            // проведения. Это относится и к отмене банком, и к ручному удалению.
            func knownItem(_ key: String) -> FinanceTransaction? {
                live[key] ?? history.deleted[key] ?? (pending ? history.archivedByKey[key] : nil)
            }
            let known = indices.filter { knownItem(keys[$0]) != nil }
            let free = indices.filter { knownItem(keys[$0]) == nil }
            for slot in known + free {
                try checkCancellation?()
                let key = keys[slot]
                let other = rows[slot].isPending ? String(key.dropFirst()) : "p" + key
                let counterpart = shown.contains(other) || rows[slot].bankReference != nil ? nil : live[other]
                guard let item = knownItem(key) ?? counterpart else { continue }
                // MCC в проведении может появиться позже. Если холд и
                // его замена в этой партии однозначны, для сверки можно
                // взять код холда. Само проведение и его MCC не меняются.
                var code = item.mcc
                if code == nil, item.deletedAt == nil, !item.isPending, let batch = item.importBatchID,
                   let holds = history.archived[batch],
                   indices.filter({ live[keys[$0]]?.importBatchID == batch }).count == 1 {
                    // В одной партии могут быть и другие проведения.
                    // Они не меняют число подходящих холдов этой покупки.
                    let candidates = try holds.filter { hold in
                        try checkCancellation?()
                        return indices.contains { index in
                            let old = previousRow(rows[index])
                            var candidate = item
                            candidate.merchantRaw = old.description
                            candidate.bookedAt = old.bookedAt
                            return HoldMatcher.matches(hold: hold, posted: candidate)
                        }
                    }
                    if candidates.count == 1 { code = candidates.first?.mcc }
                }
                guard let winner = match(item, code: code) else { continue }
                if history.archivedByKey[key] != nil, code == nil || rows[winner].mcc != code { continue }
                result[winner] = key
                remaining.remove(winner)
                available.remove(slot)
            }
            // При частичном проведении номера холдов начинаются с нуля заново.
            if !remaining.isEmpty, pending {
                // Отсутствие MCC у архивной строки не мешает вернуть видимому
                // холду его собственный номер. Для новой покупки ниже нужен код.
                var displaced = available.sorted()
                // Старые номера сохраняются и после отмены. Если они заняты,
                // просматриваем группу до конца, даже когда в новой выписке
                // банк оставил только одно проведение и один холд.
                var candidates = Set(extraHolds[keys[first], default: []])
                var offset = 0
                while true {
                    try checkCancellation?()
                    let original = fingerprint(for: rows[first], accountID: accountID,
                                               occurrence: indices.count + offset)
                    if knownItem(original) != nil { candidates.insert(original) }
                    else if !existing.contains(original), offset >= (posted?.count ?? 0) { break }
                    offset += 1
                }
                let later = candidates.sorted { left, right in
                    if (live[left] == nil) != (live[right] == nil) { return live[left] != nil }
                    return left < right
                }
                // Возвращая холду прежний номер, сначала убираем из списка
                // занятое место. Свободное остаётся для независимой покупки.
                displaced.sort { !existing.contains(keys[$0]) && existing.contains(keys[$1]) }
                for key in later {
                    guard !displaced.isEmpty else { break }
                    try checkCancellation?()
                    guard let hold = knownItem(key), let index = match(hold, code: hold.mcc) else { continue }
                    if live[key] == nil, hold.mcc == nil || rows[index].mcc != hold.mcc { continue }
                    result[index] = key
                    remaining.remove(index)
                    available.remove(displaced.removeLast())
                }
                // Если у всех обычных номеров есть владельцы, новой покупке
                // выделяем отдельный ключ. Ключи сохранённых строк не меняются.
                var next = 1
                for slot in displaced where existing.contains(keys[slot]) {
                    guard let posted, let index = remaining.min() else { break }
                    // В более ранней выписке уже сохранённое проведение может
                    // быть холдом. Сокращение числа проведений не доказывает
                    // появление ещё одной покупки.
                    let following = postedFingerprint(for: rows[first], accountID: accountID, occurrence: posted.count)
                    guard live[following] == nil else { break }
                    guard let previous = knownItem(keys[slot]), let code = previous.mcc,
                          remaining.allSatisfy({ rows[$0].mcc != nil && rows[$0].mcc != code })
                    else { continue }
                    // У канала или пустого ключа заменить холд можно только
                    // по точному номеру. Дополнительный номер такому описанию
                    // не выдаём, иначе проведение оставит второе списание.
                    let name = rows[index].description
                    let merchant = MerchantNormalizer.key(name)
                    let compact = name.lowercased().filter { !$0.isWhitespace }
                    guard !merchant.isEmpty, !HoldMatcher.isChannel(name, key: merchant),
                          !compactChannels.contains(where: { compact.contains($0) }) else { break }
                    var key: String
                    repeat {
                        try checkCancellation?()
                        key = keys[first] + "#" + String(next)
                        next += 1
                    } while existing.contains(key) || knownItem(key) != nil
                    result[index] = key
                    remaining.remove(index)
                    available.remove(slot)
                }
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
    private static func matchingFingerprints(
        _ rows: [ParsedRow], accountID: Account.ID, existing: Set<String>, incomplete: Bool,
        accountHistory: [FinanceTransaction]?, initial: [String], result: inout Match,
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [String] {
        guard !existing.isEmpty, rows.contains(where: { $0.previousPageDescription != nil }),
              !initial.allSatisfy(existing.contains) else { return initial }
        let history = PageExchange.History(accountHistory ?? [], accountID: accountID, existing: existing)
        func ordered(_ items: [ParsedRow], keys: [String]? = nil) throws -> [String] {
            let keys = try keys ?? fingerprints(for: items, accountID: accountID, checkCancellation: checkCancellation)
            return try alignRepeats(
                items, keys: keys, accountID: accountID, existing: existing,
                history: history, checkCancellation: checkCancellation
            )
        }
        let current = try ordered(rows, keys: initial)
        let previousRows = rows.map(previousRow)
        var previous = try fingerprints(for: previousRows, accountID: accountID, checkCancellation: checkCancellation)
        if rows.contains(where: ReflowedStatement.hasReconstructedBoundary) {
            // Реальный новый платёж мог занять старый номер при смене порядка.
            previous = try ordered(previousRows, keys: previous)
        }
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
        // Подтверждённое соседство не разрешает заменить отпечаток канала.
        // В resolve прямой дубль по-прежнему имеет приоритет над отсрочкой.
        defer { result.uncertain.formUnion(exchange.unverifiedChannels) }
        // Номер ожидающей операции мог поменяться ещё до текущей
        // выписки. Для проверки стыка нужен номер из исходной истории.
        for (index, group) in exchange.repeatKeys where rows[index].isPending {
            if let key = group[index] { previous[index] = "p" + key }
        }
        let currentExchange = exchange.current
        let exchanged = exchange.previous
        let ambiguousExchange = exchange.uncertain
        result.uncertain.formUnion(ambiguousExchange)
        let currentIndex = Dictionary(zip(current, rows.indices), uniquingKeysWith: { first, _ in first })
        if incomplete {
            // Без соседней строки прежний отпечаток может относиться и к списанию,
            // и к холду. Не записываем спорную строку до проверки полной выписки.
            for index in rows.indices where previous[index] != current[index] {
                let key = previous[index]
                let alternate = rows[index].isPending ? String(key.dropFirst()) : "p" + key
                if existing.contains(alternate) || exchanged[index] != nil {
                    result.uncertain.insert(index)
                    continue
                }
                guard existing.contains(key) else { continue }
                // Если поменялся только номер короткого названия, чужой
                // прямой повтор не подтверждает ещё один платёж. Свободный
                // ключ полной строки проверен отдельно при сверке фрагмента.
                if rows[index].pageDetail != nil,
                   rows[index].description == previousRows[index].description,
                   rows[index].bookedAt == previousRows[index].bookedAt,
                   let other = currentIndex[key], let item = history.saved[key] ?? history.deleted[key],
                   compatible(rows[other], item) { continue }
                result.uncertain.insert(index)
            }
        }
        // Удалённая строка защищает от дублей, но не должна подменять
        // описание при поиске действующего холда.
        let saved = accountHistory == nil ? nil : history.saved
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
                return indices.contains { $0 != index && priorIsRecorded(at: $0, includingSameStatus: false) }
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
            // Если хотя бы одно описание обозначает банковский канал,
            // менять имя или номер повтора нельзя. Иначе HoldMatcher принял бы
            // реконструированный ключ за прямое совпадение и перенёс заметку.
            if HoldMatcher.isChannel(rows[index].description) || HoldMatcher.isChannel(comparison[index].description) {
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
