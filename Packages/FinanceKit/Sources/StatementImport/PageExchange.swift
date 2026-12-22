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
    /// Откладываем только саму строку с недостаточным подтверждением.
    /// Сходство с холдом не должно заблокировать соседнюю покупку на стыке.
    /// Каждая строка помнит своих кандидатов. У других холдов с похожими
    /// реквизитами уже могут быть собственные точные проведения.
    private(set) var unverifiedHolds: [Int: Set<FinanceTransaction.ID>] = [:]
    /// Прежнее имя этих спорных строк занято прямой парой. При отсрочке
    /// их объединяют с повторами текущего имени, но не с занятой парой.
    private(set) var fixedDescriptions: Set<Int> = []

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
        var sameTime: Bool
        var sameCode: Bool
    }

    /// Возможный дубль связывает строку выписки и сохранённую операцию,
    /// но сам по себе не даёт разрешения на перенос решения. Обе стороны
    /// участвуют в проверке и при восстановлении номеров повторов.
    private struct Doubts {
        private var byRow: [Int: Set<String>] = [:]
        private var differentCodes: [Int: Set<String>] = [:]

        mutating func record(
            _ key: String, at index: Int, row: ParsedRow, saved: FinanceTransaction, previousOnly: Bool = false
        ) {
            if let code = row.mcc, let other = saved.mcc, code != other {
                // При сверке только по старому отпечатку соседнюю покупку
                // в валюте счёта отличает MCC. Номер вместо имени и совпавшая
                // сумма в исходной валюте не позволяют снять риск дубля.
                if previousOnly, row.originalAmount == nil || saved.originalAmount == nil,
                   RuleMerchantDescription(saved).hasHoldName { return }
                differentCodes[index, default: []].insert(key)
            } else {
                byRow[index, default: []].insert(key)
            }
        }

        /// Совпадение MCC снимает только спор о коде и только у выбранной
        /// пары. Список возможных пар ещё не говорит, кому достанется холд.
        func permits(_ option: Option, at index: Int, disputed: Set<String>, conflicting: Set<String>) -> Bool {
            if option.exact && !option.legacy { return true }
            guard byRow[index] == nil, !disputed.contains(option.key) else { return false }
            return option.sameCode || (differentCodes[index] == nil && !conflicting.contains(option.key))
        }

        var disputed: Set<String> { Set(byRow.values.joined()) }
        var conflicting: Set<String> { Set(differentCodes.values.joined()) }
        var unresolved: [Int: Set<String>] { byRow.merging(differentCodes) { $0.union($1) } }

        mutating func remove(rows: Set<Int>, keys: Set<String>) {
            func remaining(_ edges: [Int: Set<String>]) -> [Int: Set<String>] {
                edges.filter { !rows.contains($0.key) }.compactMapValues { values in
                    let rest = values.subtracting(keys)
                    return rest.isEmpty ? nil : rest
                }
            }
            byRow = remaining(byRow)
            differentCodes = remaining(differentCodes)
        }
    }

    /// Для сверки нужны сразу две части одной истории. Живая операция
    /// может заменить холд. Уже заменённый холд служит только подтверждением
    /// старого описания или MCC для проведения из той же партии.
    struct History {
        private(set) var saved: [String: FinanceTransaction]
        var archived: [UUID: [FinanceTransaction]] = [:]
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
                } else if item.supersededByBatchID == nil, existing.contains(key) {
                    deleted[key] = item
                }
            }
            saved = active
        }

        /// Прямые повторы могли появиться при частичном ответе, даже если банк
        /// выпустил другой файл. Временно исключаем их для повторной проверки
        /// спора. Сами дубли и номера новых строк при этом не меняются.
        func possibleAnswers(
            rows: [ParsedRow], previousRows: [ParsedRow], previous: [String], current: [String],
            existing: Set<String>, boundaries: [Int: [Int]], checkCancellation: (() throws -> Void)?
        ) rethrows -> Set<String> {
            var answers = Set<String>()
            for index in rows.indices {
                if index.isMultiple(of: 64) { try checkCancellation?() }
                let key = current[index]
                guard !rows[index].isPending, existing.contains(key) else { continue }
                if let item = saved[key], let batch = item.importBatchID, let holds = archived[batch] {
                    var old = item
                    old.merchantRaw = previousRows[index].description
                    old.bookedAt = previousRows[index].bookedAt
                    old.fingerprint = previous[index]
                    // Уже заменённый холд подтверждает именно своё проведение.
                    // Отмена постороннего холда той же партией ничего не доказывает.
                    let settled = try holds.contains { hold in
                        try checkCancellation?()
                        return HoldMatcher.matches(hold: hold, posted: item)
                            || HoldMatcher.matches(hold: hold, posted: old)
                    }
                    if settled { continue }
                }
                answers.insert(key)
            }
            // На уже сохранённой границе одна из старых строк может
            // совпасть с новым описанием соседа. Если обе прежние строки
            // есть в истории, а одной нет среди текущих, сохраняем
            // подтверждение прежнего переноса.
            let shown = Set(current)
            for pair in boundaries.values where pair.count >= 2 {
                guard pair.allSatisfy({ existing.contains(previous[$0]) }),
                      pair.contains(where: { !shown.contains(previous[$0]) }) else { continue }
                for index in pair { answers.remove(previous[index]) }
            }
            return answers
        }

        /// Убираем только прямые повторы проведений из этого файла.
        /// Архив снятых холдов по другим строкам по-прежнему нужен.
        func excluding(_ posted: Set<String>) -> History {
            var prior = self
            for key in posted { prior.saved.removeValue(forKey: key) }
            return prior
        }

        /// Отпечаток проведения не включает MCC и сумму в валюте покупки.
        /// Если банк указал их в обеих выписках, проверяем и эти реквизиты.
        func posted(_ row: ParsedRow, at key: String) -> FinanceTransaction? {
            guard !row.isPending, let item = saved[key], !item.isPending,
                  row.mcc == nil || item.mcc == nil || row.mcc == item.mcc,
                  row.originalAmount == nil || item.originalAmount == nil || row.originalAmount == item.originalAmount
            else { return nil }
            return item
        }

        /// На повторе сначала сверяем фактическую пару из одной партии.
        /// Только на самом стыке допустима дополнительная проверка прежнего
        /// описания. Архив подтверждает дубль, но не участвует в подборе холдов.
        func confirmsPosting(_ row: ParsedRow, at key: String, previous: (row: ParsedRow, key: String)? = nil) -> Bool {
            guard var item = posted(row, at: key), let batch = item.importBatchID,
                  let prior = archived[batch] else { return false }
            item.mcc = row.mcc ?? item.mcc
            item.originalAmount = row.originalAmount ?? item.originalAmount
            let pending = "p" + key
            if prior.contains(where: { $0.fingerprint == pending && HoldMatcher.relation(hold: $0, posted: item) == .exact }) {
                return true
            }
            guard let previous else { return false }
            item.merchantRaw = previous.row.description
            item.bookedAt = previous.row.bookedAt
            item.fingerprint = previous.key
            return prior.contains { HoldMatcher.matches(hold: $0, posted: item) }
        }

        /// При частичном проведении сосед уже может быть записан. Простой
        /// дубль не доказывает, что в исходной серии было два холда. Ищем
        /// единственный подходящий холд из партии, которая его заменила.
        func previousHold(for key: String) -> FinanceTransaction? {
            guard let item = saved[key], !item.isPending,
                  let batch = item.importBatchID, let prior = archived[batch] else { return nil }
            let matches = prior.filter {
                $0.bookedAt == item.bookedAt && $0.amount == item.amount
                    && HoldMatcher.matches(hold: $0, posted: item)
            }
            return matches.count == 1 ? matches.first : nil
        }
    }

    /// В отпечатке различаются номера торговых точек, но не регистр и пробелы.
    private static func merchant(_ name: String) -> String {
        name.lowercased().filter { !$0.isWhitespace }
    }

    /// Прежнее описание могло случайно совпасть с нынешним именем соседа.
    /// Прямая пара соседа занимает свой номер до восстановления старых имён.
    /// Сравниваем серии с нулевого номера, чтобы порядок строк не менял итог.
    /// При наличии отдельного кандидата нужна общая сверка повторов.
    private mutating func reserveNeighbors(
        rows: [ParsedRow], previousRows: [ParsedRow], current: [String], shown: Set<String>,
        accountID: Account.ID, history: History, existing: Set<String>, checkCancellation: (() throws -> Void)?
    ) rethrows {
        var overlaps: [Int: String] = [:]
        for index in rows.indices where rows[index].previousPageDescription != nil && rows[index].bankReference == nil {
            try checkCancellation?()
            let base = ImportDeduplicator.fingerprint(for: previousRows[index], accountID: accountID, occurrence: 0)
            guard shown.contains(base),
                  base != ImportDeduplicator.fingerprint(for: rows[index], accountID: accountID, occurrence: 0)
            else { continue }
            overlaps[index] = base
        }
        guard !overlaps.isEmpty else { return }
        let affected = Set(overlaps.values)
        var occupied = Set<FinanceTransaction.ID>()
        var exact: [Int: String] = [:]
        for (index, row) in rows.enumerated() where row.bankReference == nil {
            try checkCancellation?()
            let key = current[index]
            let opposite = row.isPending ? String(key.dropFirst()) : "p" + key
            guard !shown.contains(opposite), existing.contains(opposite) else { continue }
            let base = ImportDeduplicator.fingerprint(for: row, accountID: accountID, occurrence: 0)
            guard affected.contains(base) || overlaps[index] != nil else { continue }
            if existing.contains(key) {
                guard history.confirmsPosting(row, at: key) else { continue }
            } else {
                guard let item = history.saved[opposite], item.isPending != row.isPending else { continue }
                let candidate = row.holdCandidate(accountID: accountID, fingerprint: key)
                let relation = HoldMatcher.relation(
                    hold: row.isPending ? candidate : item, posted: row.isPending ? item : candidate
                )
                guard relation == .exact else { continue }
                occupied.insert(item.id)
            }
            exact[index] = base
        }
        let series = Set(exact.values)
        guard !series.isDisjoint(with: affected) else { return }
        var remaining: [String: [FinanceTransaction]] = [:]
        for item in history.saved.values where !occupied.contains(item.id) {
            try checkCancellation?()
            remaining[Self.merchant(item.merchantRaw), default: []].append(item)
        }
        for (index, base) in overlaps where series.contains(base) {
            // Если у обеих строк есть свои точные пары, третий похожий
            // платёж не может ни занять их, ни отправить на сверку.
            if exact[index] != nil {
                self.current.insert(index)
                continue
            }
            let old = previousRows[index]
            let candidate = old.holdCandidate(accountID: accountID, fingerprint: base)
            let hasAlternative = try (remaining[Self.merchant(old.description)] ?? []).contains { item in
                try checkCancellation?()
                guard item.isPending != old.isPending else { return false }
                return HoldMatcher.relation(
                    hold: old.isPending ? candidate : item, posted: old.isPending ? item : candidate
                ) != .independent
            }
            if hasAlternative {
                fixedDescriptions.insert(index)
            } else {
                self.current.insert(index)
            }
        }
    }

    /// На стыке сверяем канал в обеих версиях PDF и в самой истории.
    /// Пробелы могут менять ключ, хотя отпечаток их игнорирует. Для канала
    /// только прямое совпадение по текущей строке разрешает заменить холд.
    static func resolve(
        rows: [ParsedRow], previousRows: [ParsedRow], accountID: Account.ID, history: History,
        previous: [String], current: [String], existing: Set<String>,
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> Self {
        var result = Self()
        let keys = Set(current)
        let shown = Set(previous).union(keys)
        let saved = history.saved
        try result.reserveNeighbors(
            rows: rows, previousRows: previousRows, current: current, shown: keys,
            accountID: accountID, history: history, existing: existing, checkCancellation: checkCancellation
        )
        result.repeatKeys = try repeatedHolds(
            rows: rows, previousRows: previousRows, previous: previous, current: current,
            protected: result.current, contested: result.fixedDescriptions,
            shown: shown, history: history, existing: existing, accountID: accountID,
            checkCancellation: checkCancellation
        )
        // Если целая серия не подтвердила перенумерацию, не отдаём
        // спорной строке занятый номер и не откладываем его настоящего владельца.
        result.fixedDescriptions.subtract(result.repeatKeys.keys)
        result.current.formUnion(result.fixedDescriptions)
        for (index, group) in result.repeatKeys where !rows[index].isPending {
            if let key = group[index], key != current[index] {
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
        let recorded = Dictionary(grouping: saved.values.filter {
            $0.originalAmount != nil && $0.fingerprint.map(keys.contains) == true
        }, by: \.amount)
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
        var reviewOnly = Set<Int>()
        let boundaries = rows.indices.filter { index in
            guard rows[index].previousPageDescription != nil, !result.current.contains(index),
                  result.repeatKeys[index] == nil else { return false }
            let key = previous[index]
            let opposite = alternate(index)
            let row = rows[index]
            if history.confirmsPosting(row, at: current[index], previous: (previousRows[index], key)) {
                result.current.insert(index)
                return false
            }
            // Устойчивые номера сверяются обычным путём. Удалённый холд
            // не даёт разрешения выбрать вместо него другой.
            if existing.contains(opposite) {
                guard saved[opposite] != nil, reordered.contains(groupKey(index)) else { return false }
            }
            guard !existing.contains(key) || keys.contains(key) else { return false }
            // При повторе банк может опустить валютную сумму или поменять
            // порядок одинаковых покупок. Сверяем всю группу сохранённых строк.
            if recorded[row.amount]?.contains(where: { item in
                item.isPending == row.isPending && item.bookedAt == row.bookedAt
                    && (item.mcc == nil || row.mcc == nil || item.mcc == row.mcc)
                    && (row.originalAmount == nil || row.originalAmount == item.originalAmount)
                    && item.merchantRaw.lowercased().filter { !$0.isWhitespace }
                        == row.description.lowercased().filter { !$0.isWhitespace }
            }) == true {
                result.current.insert(index)
            }
            // Без исходной валютной суммы не расширяем подбор по времени.
            // Проверку риска дубля выполняем и для обычных платежей в валюте счёта.
            if row.originalAmount == nil, !result.current.contains(index), saved[opposite] == nil {
                if !saved.isEmpty { reviewOnly.insert(index) }
                return false
            }
            return true
        }
        guard !boundaries.isEmpty || !reviewOnly.isEmpty else { return result }
        let originals = Set(boundaries.compactMap { rows[$0].originalAmount })
        let amounts = Set(boundaries.map { rows[$0].amount }).union(reviewOnly.map { rows[$0].amount })
        let targets = saved.values.filter { item in
            guard let key = item.fingerprint, existing.contains(key), !shown.contains(key) else { return false }
            return amounts.contains(item.amount) || item.originalAmount.map(originals.contains) == true
        }
        let byOriginal = Dictionary(grouping: targets, by: \.originalAmount)
        let byAmount = Dictionary(grouping: targets, by: \.amount)
        let boundary = Set(boundaries)
        var options: [Int: [Option]] = [:]
        var doubts = Doubts()
        for (index, row) in rows.enumerated() {
            try checkCancellation?()
            let atBreak = boundary.contains(index)
            let onlyReview = reviewOnly.contains(index)
            guard atBreak || onlyReview || (row.previousPageDescription == nil && !existing.contains(current[index]))
            else { continue }
            var group = byAmount[row.amount] ?? []
            if let amount = row.originalAmount {
                group += (byOriginal[amount] ?? []).filter { $0.amount != row.amount }
            }
            guard !group.isEmpty else { continue }
            let fresh = row.holdCandidate(accountID: accountID, fingerprint: current[index])
            let old = previousRows[index].holdCandidate(accountID: accountID, fingerprint: previous[index])
            let channel = atBreak && (HoldMatcher.isChannel(fresh) || HoldMatcher.isChannel(old))
            // При двух похожих платежах канала слабый кандидат не должен затмить
            // точное совпадение. Строку с тем же номером повтора проверяем по
            // исходному ключу до перебора соседей, в обоих порядках импорта.
            if atBreak {
                let key = row.isPending ? String(current[index].dropFirst()) : "p" + current[index]
                if let exact = saved[key], !shown.contains(key), existing.contains(key),
                   exact.isPending != row.isPending, channel || HoldMatcher.isChannel(exact),
                   HoldMatcher.matches(hold: row.isPending ? fresh : exact, posted: row.isPending ? exact : fresh) {
                    result.current.insert(index)
                    continue
                }
            }
            for item in group where item.isPending != row.isPending {
                try checkCancellation?()
                guard let fingerprint = item.fingerprint else { continue }
                func relation(_ candidate: FinanceTransaction) -> HoldMatcher.Relation {
                    HoldMatcher.relation(hold: row.isPending ? candidate : item, posted: row.isPending ? item : candidate)
                }
                let key = row.isPending ? "p" + fingerprint : String(fingerprint.dropFirst())
                // При переоценке в валюте счёта меняется отпечаток. Если старое
                // или новое описание указывает на канал, недостаточно совпадения
                // в исходной валюте. Оставляем платёж на проверку без второй записи.
                if atBreak, channel || HoldMatcher.isChannel(item) {
                    func sameDetails(_ candidate: FinanceTransaction) -> Bool {
                        HoldMatcher.sameDetails(
                            hold: row.isPending ? candidate : item, posted: row.isPending ? item : candidate
                        )
                    }
                    if sameDetails(old) || sameDetails(fresh) {
                        result.unverifiedHolds[index, default: []].insert(item.id)
                    }
                    continue
                }
                let direct = relation(fresh)
                let legacy = !direct.canReplace
                if legacy {
                    let prior = atBreak || onlyReview ? relation(old) : direct
                    guard atBreak, prior.canReplace, canRestore(previousRows[index], from: item) else {
                        // Прежний номер может уже принадлежать проведению
                        // из старого PDF. Соседа с тем же именем и другой датой
                        // тогда сверит HoldMatcher по его собственному описанию.
                        let alreadyPosted = onlyReview && history.posted(row, at: previous[index]) != nil
                        let unclaimed = prior.canReplace && saved[alternate(index)] == nil && !alreadyPosted
                        if unclaimed || prior == .review || direct == .review {
                            doubts.record(
                                key, at: index, row: row, saved: item,
                                previousOnly: direct == .independent && fingerprint == alternate(index)
                            )
                        }
                        continue
                    }
                }
                // Без валютной суммы не восстанавливаем пару по сдвигу
                // времени. Прямой отпечаток с совместимыми реквизитами
                // участвует в общем распределении и снимает спор этой строки.
                guard !onlyReview || direct == .exact else { continue }
                let candidate = legacy ? old : fresh
                options[index, default: []].append(Option(
                    key: key, legacy: legacy, exact: key == candidate.fingerprint,
                    sameTime: item.bookedAt == candidate.bookedAt, sameCode: row.mcc != nil && row.mcc == item.mcc
                ))
            }
        }
        result.candidates = options.mapValues { $0.map(\.key) }
        result.assigned = try assign(&options, doubts: &doubts, checkCancellation: checkCancellation)
        let doubtful = doubts.unresolved
        // Только спор о строке на стыке относится к восстановлению описания.
        // Сходство вне стыка по той же сумме проверит сам HoldMatcher.
        var unresolved = Set(boundaries.flatMap { options[$0]?.map(\.key) ?? [] })
        for (index, keys) in doubtful where rows[index].previousPageDescription != nil && result.assigned[index] == nil {
            unresolved.formUnion(keys)
        }
        // Прямое совпадение снимает спор. В остальных случаях откладываем
        // всех претендентов на тот же холд, иначе оставшаяся строка займёт
        // его при повторной сверке уже без конкурентов.
        unresolved.subtract(result.assigned.values.filter { $0.exact && !$0.legacy }.map(\.key))
        func record(_ key: String, at index: Int) {
            let other = rows[index].isPending ? String(key.dropFirst()) : "p" + key
            if unresolved.contains(key), let item = saved[other] {
                result.unverifiedHolds[index, default: []].insert(item.id)
            }
        }
        for (index, choices) in options {
            for option in choices { record(option.key, at: index) }
        }
        for (index, keys) in doubtful where result.assigned[index] == nil {
            for key in keys { record(key, at: index) }
        }
        for index in reviewOnly where result.assigned[index] != nil {
            result.current.insert(index)
        }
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

    /// Достаточно ли одной совместимой пары для восстановления старого
    /// описания. При сдвиге времени без общей исходной суммы нужны
    /// независимые признаки перенумерации в группе повторов.
    private static func canRestore(_ row: ParsedRow, from item: FinanceTransaction) -> Bool {
        row.bookedAt == item.bookedAt || (row.originalAmount != nil && row.originalAmount == item.originalAmount)
    }

    /// После частичного проведения банк нумерует оставшиеся холды с нуля.
    /// Сопоставляем их одновременно с проведениями по доступным MCC
    /// и исходным суммам. Если нет единственного распределения, оставляем обычную сверку.
    private static func repeatedHolds(
        rows: [ParsedRow], previousRows: [ParsedRow], previous: [String], current: [String],
        protected: Set<Int>, contested: Set<Int>, shown: Set<String>,
        history: History, existing: Set<String>, accountID: Account.ID,
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [Int: [Int: String]] {
        // Банк может сдвинуть время проведения. Проверяем его в окне
        // HoldMatcher только после подбора операций с одним описанием.
        let indices = previousRows.indices.filter { previousRows[$0].bankReference == nil && !protected.contains($0) }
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
        let saved = history.saved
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
                rows[index].isPending || saved[current[index]] == nil
                    || history.posted(rows[index], at: current[index]) != nil
            }) else { continue }
            var options: [Int: [Option]] = [:]
            var doubts = Doubts()
            for index in remaining {
                try checkCancellation?()
                let row = previousRows[index]
                // У изменённого описания может быть своя пара или спорный
                // кандидат. Учитываем их до восстановления номеров, как и для
                // одиночной строки на стыке. У соседа без переноса мог измениться
                // только номер повтора, его сверяем по всей прежней группе.
                let currentName = merchant(rows[index].description)
                let oldName = merchant(row.description)
                if !row.isPending, rows[index].previousPageDescription != nil {
                    let fresh = rows[index].holdCandidate(accountID: accountID, fingerprint: current[index])
                    for item in holds[currentName] ?? [] {
                        try checkCancellation?()
                        guard let key = item.fingerprint, existing.contains(key), !shown.contains(key),
                              currentName != oldName || key == "p" + current[index] else { continue }
                        let relation = HoldMatcher.relation(hold: item, posted: fresh)
                        switch relation {
                        case .independent: continue
                        case .review:
                            doubts.record(key, at: index, row: row, saved: item)
                        case .compatible, .exact:
                            options[index, default: []].append(Option(
                                key: key, legacy: false, exact: relation == .exact,
                                sameTime: item.bookedAt == fresh.bookedAt,
                                sameCode: row.mcc != nil && row.mcc == item.mcc
                            ))
                        }
                    }
                }
                // Для старого описания нет подтверждённого отпечатка.
                if rows[index].description != row.description,
                   HoldMatcher.isChannel(rows[index].holdCandidate(accountID: accountID)) { continue }
                let posted = row.holdCandidate(accountID: accountID)
                for item in holds[oldName] ?? [] {
                    try checkCancellation?()
                    guard let key = item.fingerprint, key.hasPrefix("ph:"), existing.contains(key),
                          currentName != oldName || options[index]?.first?.key != key,
                          !row.isPending || (row.amount == item.amount && row.bookedAt == item.bookedAt)
                    else { continue }
                    // Номер повтора нельзя восстановить по единственной удобной
                    // строке, если на этот же холд претендует спорное проведение.
                    switch HoldMatcher.relation(hold: item, posted: posted) {
                    case .review:
                        doubts.record(key, at: index, row: row, saved: item)
                    case .independent: continue
                    case .compatible, .exact:
                        options[index, default: []].append(Option(
                            key: key, legacy: true, exact: false, sameTime: false,
                            sameCode: row.mcc != nil && row.mcc == item.mcc
                        ))
                    }
                }
            }
            // Отдельная новая покупка у того же продавца без подходящих
            // холдов не должна мешать сверке прежних покупок.
            let count = options.count
            guard count > 0, Set(options.values.flatMap { $0.map(\.key) }).count == count else { continue }
            // При полном наборе холдов банк мог пропустить MCC одного
            // проведения. Для спорного имени принимаем прежний номер, только
            // если MCC подтверждает его однозначно с обеих сторон. Ни одно
            // соответствие не вступает в силу без проверки остальных пар.
            if !contested.isDisjoint(with: options.keys) {
                // На повторе одна из прямых пар уже в архиве. Пропущенный
                // код не позволяет отличить два холда и перенести выбор
                // или заметку на другое имя. Когда переносить нечего,
                // сохраняем обычную сверку полного набора по суммам и MCC.
                let pending = Set(options.values.joined().map(\.key)).compactMap { saved[$0] }
                let settled = indices.compactMap { history.previousHold(for: current[$0]) }
                let peers = pending + settled
                if peers.contains(where: { $0.mcc == nil }), peers.contains(where: {
                    $0.hasUserCategoryDecision || !$0.note.isEmpty || $0.kind == .transfer || $0.transferDeclined
                }) { continue }
            }
            if count > 1, !contested.isDisjoint(with: options.keys) {
                let coded = options.mapValues { $0.filter(\.sameCode) }
                let owners = Dictionary(grouping: coded.values.joined(), by: \.key)
                for index in indices where contested.contains(index) {
                    guard let choices = coded[index], choices.count == 1, let match = choices.first,
                          match.legacy, match.key == "p" + previous[index], owners[match.key]?.count == 1,
                          options[index]?.allSatisfy(\.legacy) == true else { continue }
                    options[index] = [match]
                }
            }
            let pairs = try assign(&options, doubts: &doubts, checkCancellation: checkCancellation)
            // Неточное совпадение с нынешним именем проверит обычная
            // сверка. Не превращаем его в точный номер старой группы.
            guard pairs.count == count, pairs.values.allSatisfy({ $0.legacy || $0.exact }) else { continue }
            // Имя объединяет возможные повторы для поиска, но само по себе
            // не доказывает перенумерацию. При сдвиге без исходной суммы
            // восстанавливаем номер лишь у двух различимых по MCC холдов
            // одной суммы и с общим временем до или после проведения. Банк
            // может опустить MCC у одной строки, но не у обеих.
            let supported = try pairs.allSatisfy { index, pair in
                try checkCancellation?()
                guard pair.legacy, rows[index].previousPageDescription != nil else { return true }
                let row = previousRows[index]
                guard let hold = saved[pair.key] else { return false }
                if canRestore(row, from: hold) { return true }
                guard let code = hold.mcc else { return false }
                return try indices.contains { peer in
                    try checkCancellation?()
                    let otherRow = previousRows[peer]
                    guard peer != index, otherRow.amount == row.amount,
                          otherRow.bookedAt == hold.bookedAt || otherRow.bookedAt == row.bookedAt,
                          merchant(otherRow.description) == merchant(row.description)
                            || merchant(rows[peer].description) == merchant(rows[index].description)
                    else { return false }
                    let matched = pairs[peer].flatMap { saved[$0.key] }
                    guard let other = matched ?? history.previousHold(for: current[peer]),
                          other.amount == row.amount, other.bookedAt == otherRow.bookedAt,
                          let otherCode = other.mcc, code != otherCode,
                          otherRow.mcc == nil || otherRow.mcc == otherCode else { return false }
                    return pair.sameCode || otherRow.mcc == otherCode
                }
            }
            guard supported else { continue }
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
    /// холд не может достаться двум строкам. При переоценке банк может
    /// сохранить исходное время. Среди нескольких сдвинутых строк ближайшая
    /// не имеет преимущества. Слабый кандидат уступает только прямому отпечатку.
    private static func assign(
        _ options: inout [Int: [Option]], doubts: inout Doubts, checkCancellation: (() throws -> Void)?
    ) rethrows -> [Int: Option] {
        var result: [Int: Option] = [:]
        while !options.isEmpty {
            try checkCancellation?()
            let disputed = doubts.disputed
            let conflicting = doubts.conflicting
            let singles = options.compactMapValues { $0.count == 1 ? $0.first : nil }
            // Если один платёж подходит только одному холду, сохраняем его
            // раньше точного совпадения соседа с несколькими альтернативами.
            // Когда альтернативы есть у обоих, точный отпечаток разрешает выбор.
            // Не занимаем номер единственным вариантом, пока другой MCC
            // или слабое совпадение запрещают саму пару. Иначе эта заявка
            // заблокирует прямой отпечаток и отложит даже независимого соседа.
            let reserved = Set(singles.compactMap { index, option in
                doubts.permits(option, at: index, disputed: disputed, conflicting: conflicting) ? option.key : nil
            })
            var proposals = singles
            for (index, choices) in options where choices.count > 1 {
                let exact = choices.first { $0.exact && !$0.legacy } ?? choices.first(where: \.exact)
                if let exact, !reserved.contains(exact.key) {
                    proposals[index] = exact
                }
            }
            let groups = Dictionary(grouping: proposals, by: { $0.value.key })
            var used: Set<String> = []
            for (key, group) in groups {
                let exact = group.filter { $0.value.exact }
                let choices = exact.isEmpty ? group : exact
                let matches = choices.count == 1 ? choices : choices.filter { $0.value.sameTime }
                guard matches.count == 1, let winner = matches.first else { continue }
                // Спор возможен в обе стороны: два проведения одного холда
                // или два холда одного проведения. Восстановленный отпечаток
                // не должен становиться собственным доказательством.
                guard doubts.permits(winner.value, at: winner.key, disputed: disputed, conflicting: conflicting)
                else { continue }
                result[winner.key] = winner.value
                options[winner.key] = nil
                used.insert(key)
            }
            guard !used.isEmpty else { break }
            doubts.remove(rows: Set(result.keys), keys: used)
            options = options.compactMapValues { choices in
                let remaining = choices.filter { !used.contains($0.key) }
                return remaining.isEmpty ? nil : remaining
            }
        }
        return result
    }
}
