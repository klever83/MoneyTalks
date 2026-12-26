import Domain
import Foundation

/// При другой длине периода банк может напечатать прежний стык внутри листа.
/// Старая версия относила конец одной детали к началу следующей. Для проверки
/// нужны обе сохранённые строки одной партии, тот же счёт и тот же фрагмент.
/// Сумма и время только сужают поиск. Сами по себе они не доказывают повтор.
enum ReflowedStatement {
    /// Кроме точных сумм нужен отдельный поиск для смены курса. Его ключ
    /// соединяет только разные статусы с пропуском суммы ровно с одной стороны.
    private enum AmountKey: Hashable {
        case exact(Money)
        case exchange(currency: Currency, negative: Bool, pending: Bool, missing: Bool)

        static func keys(
            _ amount: Money, original: Money?, pending: Bool, lookup: Bool
        ) -> [AmountKey] {
            var keys: [AmountKey] = [.exact(amount)]
            if let original, original != amount { keys.append(.exact(original)) }
            if original?.currency != amount.currency {
                // Ключ описывает сохранённую сторону. Из выписки ищем обратную.
                let missing = original == nil
                keys.append(.exchange(
                    currency: amount.currency, negative: amount.isNegative,
                    pending: lookup ? !pending : pending, missing: lookup ? !missing : missing
                ))
            }
            return keys
        }
    }

    /// Отпечаток устойчив к лишнему пробелу внутри напечатанного слова.
    /// Сами границы переноса ищем в исходной строке, до удаления пробелов.
    private struct Position: Hashable {
        let compactName: String
        let amount: AmountKey
    }

    /// Та же группа, что у обычной нумерации повторов. Сохранённое описание
    /// могло измениться после импорта, поэтому сверяем ключ каждой записи.
    private struct Identity: Hashable {
        let name: String
        let second: Int64
        let amount: Money
        let pending: Bool

        init(_ item: FinanceTransaction) {
            name = compact(item.merchantRaw)
            second = Int64(item.bookedAt.timeIntervalSince1970)
            amount = item.amount
            pending = item.isPending
        }
    }

    private struct Entry {
        let item: FinanceTransaction
        let key: String
        let batch: UUID
        var directIndex: Int?
        var reserved: Bool { directIndex != nil }
    }

    /// Отдельный платёж на ту же сумму не становится проведением, если
    /// документ по-прежнему содержит сам холд. Учитываем и другие страницы.
    private struct Status: Hashable {
        let name: String
        let date: Date
        let amount: Money
        let mcc: Int?
        let pending: Bool
        var postedAt: Date?
        var original: Money?

        init(_ row: ParsedRow, as saved: FinanceTransaction? = nil) {
            name = compact(row.description)
            date = saved?.bookedAt ?? row.bookedAt
            amount = saved?.amount ?? row.amount
            mcc = saved == nil ? row.mcc : saved?.mcc
            pending = saved?.isPending ?? row.isPending
            postedAt = saved == nil ? row.postedAt : saved?.postedAt
            original = saved == nil ? row.originalAmount : saved?.originalAmount
        }

        // В группе повторов сравниваем исходные суммы отдельно. При сверке
        // холда с проведением дата проведения тоже может измениться.
        func group(forSettlement: Bool = false) -> Self {
            var key = self
            key.original = nil
            if forSettlement { key.postedAt = nil }
            return key
        }
    }

    /// Проведение из партии, заменившей холд. Название берём по новой
    /// разметке, цену при смене курса — в валюте покупки.
    private struct Posting: Hashable {
        let batch: UUID
        let name: String
        let price: Money
        let mcc: Int?
    }

    /// Отдельный вариант нужен Альфе. Пока маркер покупки был разделён,
    /// дата в начале колонки оставалась частью текста.
    private struct Detail: Hashable {
        let text: String
        let date: Date
        let prefix: String
        let cuts: [String.Index]
        let inferred: Bool
        let checkWhole: Bool

        init(
            text: String, date: Date, prefix: String, heads: Set<String>,
            inferred: Bool = false, originalCard: Bool = false
        ) {
            self.inferred = inferred
            // Исходный текст с датой тоже мог быть сохранён целиком,
            // если в старом PDF строка разрывалась внутри маркера.
            self.checkWhole = inferred || originalCard
            self.text = text
            self.date = date
            self.prefix = prefix
            // PDF иногда склеивает слова. Дополнительную границу допускаем
            // только после целого фрагмента прежней строки. Она помогает
            // заметить риск дубля, но не разрешает связывать платежи.
            var cuts: [String.Index] = []
            var head = ""
            let lead = compact(prefix)
            // В старой строке могло остаться одно название операции.
            // Перенос всей колонки, как и склейку слов, учитываем только для предупреждения.
            if !text.isEmpty, !lead.isEmpty, heads.contains(lead) { cuts.append(text.startIndex) }
            for index in text.indices {
                if text[index] == " " {
                    cuts.append(index)
                } else {
                    if index != text.startIndex, text[text.index(before: index)] != " ",
                       heads.contains(head) || (!lead.isEmpty && heads.contains(lead + head)) {
                        cuts.append(index)
                    }
                    head.append(text[index])
                }
            }
            self.cuts = cuts
        }

        /// Пробелы внутри типа могли сдвинуться в любом из двух PDF.
        /// Между колонками типа и детали старый парсер всегда ставил пробел.
        func displacedText(in start: Substring) -> String? {
            var rest = start
            for character in prefix where character != " " {
                if rest.first == " " { rest.removeFirst() }
                guard rest.popFirst() == character else { return nil }
            }
            guard prefix.isEmpty || rest.popFirst() == " " else { return nil }
            return compact(String(rest))
        }

        func tail(_ cut: String.Index) -> String {
            String(text[(text[cut] == " " ? text.index(after: cut) : cut)...])
        }
    }

    private struct Continuation: Hashable {
        let index: Int
        let tail: String
        let detail: Detail
    }

    /// Строка участвует в двух переносах, если деталь начиналась на одном листе,
    /// а заканчивалась на следующем. В этом случае подтверждаем всю цепочку.
    private struct Line: Equatable {
        let index: Int
        let name: String
        let date: Date
        let key: String?
        let batch: UUID?
        let reserved: Bool

        let changesStatus: Bool
        var inferred = false

        init(_ index: Int, name: String, date: Date, pending: Bool, match: Entry?, reserved: Bool) {
            self.index = index
            self.name = match?.item.merchantRaw ?? name
            self.date = match?.item.bookedAt ?? date
            key = match?.key
            batch = match?.batch
            self.reserved = reserved
            changesStatus = match.map { $0.item.deletedAt == nil && $0.item.isPending != pending } ?? false
        }
    }

    /// Подставляем прежние описания только для сверки. Правила нумерации
    /// повторов, выбора холдов и приоритета точных отпечатков остаются общими
    /// с обычным случаем, когда разрыв страницы виден в новом документе.
    static func comparison(
        _ rows: [ParsedRow], accountID: Account.ID, existing: Set<String>, initial: [String],
        history: [FinanceTransaction]?, uncertain: inout Set<Int>,
        checkCancellation: (() throws -> Void)?
    ) rethrows -> [ParsedRow] {
        // Даже у единственной операции возможен разрыв названия или маркера.
        guard rows.count > 1 || rows.first?.unassignedPageTail != nil
                || rows.first?.pageOptionalPrefix != nil || rows.first?.pageCard != nil,
              !existing.isEmpty, let history, !history.isEmpty,
              rows.contains(where: { $0.pageDetail != nil }), !initial.allSatisfy(existing.contains)
        else { return rows }

        let direct = Dictionary(zip(initial, rows.indices), uniquingKeysWith: { first, _ in first })
        var groups: [Identity: [Entry]] = [:]
        var replacements: [Int: UUID] = [:]
        var archivedBatches = Set<UUID>()
        var observed = rows
        var directIndices = Set<Int>()
        for item in history {
            try checkCancellation?()
            guard item.source == .imported, item.accountID == accountID,
                  let batch = item.importBatchID, let key = item.fingerprint, existing.contains(key)
            else { continue }
            let entry = Entry(item: item, key: key, batch: batch, directIndex: nil)
            groups[Identity(item), default: []].append(entry)
            if let replacement = item.supersededByBatchID { archivedBatches.insert(replacement) }
        }
        guard !groups.isEmpty else { return rows }
        var verified = Set<FinanceTransaction.ID>()
        var shownHolds: [String: Int] = [:]
        var postings: [Posting: [Date]] = [:]
        for (identity, var entries) in groups {
            guard let item = entries.first?.item else { continue }
            let copy = ParsedRow(bookedAt: item.bookedAt, amount: item.amount,
                                 description: item.merchantRaw, isPending: item.isPending)
            let keys = try Set(entries.indices.map { number in
                try checkCancellation?()
                return ImportDeduplicator.fingerprint(for: copy, accountID: accountID, occurrence: number)
            })
            // До восстановления описаний в выписке может быть меньше повторов,
            // чем в истории. Сначала резервируем точные реквизиты по всей
            // группе, затем допускаем пропуск реквизитов у исходного номера.
            // После частичного проведения банк нумерует оставшиеся холды
            // заново. Архивный номер не конкурирует с ещё видимым холдом
            // ни при точном совпадении, ни при пропущенном MCC.
            let active = entries.indices.filter { entries[$0].item.supersededByBatchID == nil }
            if entries.count > 1 {
                let slots = entries.indices.filter { keys.contains(entries[$0].key) }
                let incoming = slots.compactMap { direct[entries[$0].key] }
                let byRow = Dictionary(grouping: incoming) { Status(rows[$0]) }
                let current = active.filter { keys.contains(entries[$0].key) }
                let byItem = Dictionary(grouping: current) { Status(copy, as: entries[$0].item) }
                for (status, indices) in byRow where indices.count == 1 {
                    guard let numbers = byItem[status], numbers.count == 1 else { continue }
                    entries[numbers[0]].directIndex = indices[0]
                    directIndices.insert(indices[0])
                }
            }
            for slot in active where !entries[slot].reserved {
                guard let index = direct[entries[slot].key], !directIndices.contains(index),
                      compatible(entries[slot].item, rows[index]) else { continue }
                entries[slot].directIndex = index
                directIndices.insert(index)
            }
            if entries.contains(where: \.reserved) { groups[identity] = entries }
            for entry in entries where keys.contains(entry.key) {
                verified.insert(entry.item.id)
                // При повторе банк может опустить исходную сумму уже проведённой
                // покупки. Берём её только из того же прямого совпадения. Даже
                // удалённое вручную проведение подтверждает защиту от дубля.
                let saved = entry.item
                guard let index = entry.directIndex,
                      compact(rows[index].description) == compact(saved.merchantRaw),
                      rows[index].bookedAt == saved.bookedAt, rows[index].isPending == saved.isPending
                else { continue }
                if !saved.isPending {
                    replacements[index] = entry.batch
                    if archivedBatches.contains(entry.batch) {
                        let key = Posting(batch: entry.batch, name: compact(saved.merchantRaw),
                                          price: saved.originalAmount ?? saved.amount, mcc: saved.mcc)
                        postings[key, default: []].append(saved.bookedAt)
                    }
                } else if saved.deletedAt == nil {
                    shownHolds[entry.key] = index
                }
                // Переиспользуем только отсутствующие реквизиты. Противоречащие
                // MCC и суммы не получили резерв при проверке совместимости.
                if observed[index].originalAmount == nil { observed[index].originalAmount = saved.originalAmount }
                if observed[index].mcc == nil { observed[index].mcc = saved.mcc }
            }
        }
        // Не создаём в истории группы для переоценки всех обычных платежей.
        // Для каждой суммы нужен только тот ключ, который встречается в запросе.
        var requested = Set<AmountKey>()
        var optionalPrefixes = Set<String>()
        let amounts = try observed.map { row in
            try checkCancellation?()
            if let type = row.pageOptionalPrefix { optionalPrefixes.insert(type) }
            let keys = AmountKey.keys(row.amount, original: row.originalAmount, pending: row.isPending, lookup: true)
            requested.formUnion(keys)
            return keys
        }
        var saved: [Position: [Entry]] = [:]
        var pendingByAmount: [Position: [(Int, FinanceTransaction)]] = [:]
        var heads = Set<String>()
        for (identity, entries) in groups {
            try checkCancellation?()
            for entry in entries {
                let item = entry.item
                try checkCancellation?()
                let keys = AmountKey.keys(
                    item.amount, original: item.originalAmount, pending: item.isPending, lookup: false
                )
                for amount in keys where requested.contains(amount) {
                    let position = Position(compactName: identity.name, amount: amount)
                    saved[position, default: []].append(entry)
                    // Два холда могут конкурировать и без смены курса.
                    if let index = shownHolds[entry.key] {
                        pendingByAmount[position, default: []].append((index, item))
                    }
                }
            }
            for name in Set(entries.map({ normalized($0.item.merchantRaw) })) {
                heads.insert(compact(name))
                // У средней строки цепочки перед собственным названием уже
                // стояло окончание предыдущей. Учитываем её целые суффиксы.
                for space in name.indices where name[space] == " " {
                    heads.insert(compact(String(name[name.index(after: space)...])))
                }
            }
        }
        guard !saved.isEmpty else { return rows }
        func stored(_ name: String, at index: Int) -> [Entry]? {
            let label = compact(name)
            var result: [Entry]?
            for amount in amounts[index] {
                guard let group = saved[Position(compactName: label, amount: amount)] else { continue }
                // Разные ключи могут указывать на одну и ту же покупку.
                if let prior = result {
                    let known = Set(prior.map(\.key))
                    result = prior + group.filter { !known.contains($0.key) }
                } else {
                    result = group
                }
            }
            return result
        }

        var statuses: [Status: Set<Money?>] = [:]
        var competing: [Int: Set<Int>] = [:]
        var available: [Status: Set<Money?>] = [:]
        for (index, row) in observed.enumerated() {
            try checkCancellation?()
            let status = Status(row)
            statuses[status.group(forSettlement: true), default: []].insert(row.originalAmount)
            guard !existing.contains(initial[index]) else { continue }
            if row.bankReference == nil, row.pageDetail != nil {
                available[status.group(), default: []].insert(row.originalAmount)
            }
            // Проверяем, не претендует ли на показанный холд ещё и проведение.
            guard !pendingByAmount.isEmpty, !row.isPending, row.bankReference == nil else { continue }
            for amount in amounts[index] {
                let position = Position(compactName: status.name, amount: amount)
                guard let holds = pendingByAmount[position] else { continue }
                for (other, hold) in holds {
                    try checkCancellation?()
                    guard row.mcc == nil || hold.mcc == nil || row.mcc == hold.mcc,
                          settlement(hold, row, at: row.bookedAt) != nil else { continue }
                    competing[other, default: []].insert(index)
                }
            }
        }
        var matches: [Int: [Line]] = [:]
        var owners: [String: Int] = [:]
        var transitions = Set<Int>()
        var protected = Set<Int>()
        // У БНБ один скрываемый тип покупки на всю выписку. Если в истории
        // его нигде нет, не удваиваем число вариантов для каждого магазина.
        let printed = try optionalPrefixes.filter { type in
            let prefix = compact(type)
            return try groups.keys.contains { identity in
                try checkCancellation?()
                return identity.name.hasPrefix(prefix)
            }
        }
        let options = try rows.map { row in
            try checkCancellation?()
            return details(row, heads: heads, printed: printed)
        }
        func lookup(_ index: Int, _ name: String, _ date: Date, deferOnly: Bool) throws -> Line? {
            var row = observed[index]
            // Заимствованная валюта не должна скрыть второй старый холд.
            if competing[index] != nil { row.originalAmount = rows[index].originalAmount }
            guard let entries = stored(name, at: index) else { return nil }
            guard let found = try candidates(
                entries, row: row, date: date, direct: directIndices.contains(index),
                posted: replacements[index], postings: postings, statuses: statuses, verified: verified,
                deferOnly: deferOnly, checkCancellation: checkCancellation
            ) else { return nil }
            if !deferOnly {
                let current = Status(row)
                let originals = available[current.group()]
                if let match = found.unique, match.item.isPending == row.isPending {
                    if directIndices.contains(index), originals?.contains(row.originalAmount) == true { return nil }
                    if !match.reserved, match.item.originalAmount != row.originalAmount, let originals {
                        if originals.contains(match.item.originalAmount) { return nil }
                        // При пропуске суммы несколько разных цен одинаково
                        // возможны. Оставляем весь стык на сверку.
                        if match.item.originalAmount == nil, originals.count > 1 {
                            return Line(index, name: name, date: date, pending: row.isPending,
                                        match: nil, reserved: false)
                        }
                    }
                }
                // Слабое совпадение не оспаривает свободную строку с точными
                // реквизитами. Пробелы и разметка листов не меняют её номер.
                if found.reserved || found.unique == nil {
                    var exactElsewhere = false
                    for entry in entries where !entry.reserved && verified.contains(entry.item.id) {
                        try checkCancellation?()
                        let item = entry.item
                        guard item.isPending == row.isPending, item.bookedAt == date,
                              item.amount == row.amount, item.postedAt == row.postedAt,
                              item.supersededByBatchID == nil else { continue }
                        // Несколько подходящих номеров по-прежнему требуют сверки.
                        if compatible(item, row) {
                            exactElsewhere = false
                            break
                        }
                        let exact = Status(row, as: item)
                        if available[exact.group()]?.contains(exact.original) == true { exactElsewhere = true }
                    }
                    if exactElsewhere { return nil }
                }
            }
            return Line(index, name: name, date: date, pending: row.isPending,
                        match: found.unique, reserved: found.reserved)
        }

        // Разные соседи запрашивают одну и ту же строку. Проверяем историю
        // для каждого варианта один раз, включая отсутствие совпадения.
        struct Lookup: Hashable {
            let index: Int
            let name: String
            let date: Date
            let deferOnly: Bool
        }
        var cache: [Lookup: Line?] = [:]
        func line(_ index: Int, _ name: String, _ date: Date, deferOnly: Bool = false) throws -> Line? {
            let key = Lookup(index: index, name: name, date: date, deferOnly: deferOnly)
            if let cached = cache[key] { return cached }
            let value = try lookup(index, name, date, deferOnly: deferOnly)
            cache[key] = .some(value)
            return value
        }

        func record(_ lines: [Line]) {
            guard lines.contains(where: { !existing.contains(initial[$0.index]) }) else { return }
            if lines.contains(where: \.reserved) {
                // На видимом стыке второй проход тоже не должен присвоить
                // защищённый номер другому платежу.
                for part in lines {
                    if let legacy = rows[part.index].previousPageDescription, compact(legacy) == compact(part.name) {
                        protected.insert(part.index)
                    }
                }
                guard !lines.allSatisfy(\.reserved) else { return }
            }
            // Если исходный PDF уже показывает тот же стык, сохраняем
            // его номер и порядок строк при сопоставлении одинаковых холдов.
            if !lines.contains(where: \.reserved),
               let page = rows[lines[0].index].previousPageBreaks.first, page >= 0,
               lines.allSatisfy({ part in
                   let row = rows[part.index]
                   return row.previousPageBreaks == [page]
                       && row.previousPageDescription.map(compact) == compact(part.name)
                       && (row.previousPageDate ?? row.bookedAt) == part.date
               }) { return }
            // Одна часть уже занята точным дублем. Не забираем его номер
            // и не импортируем вторую часть как заведомо новую покупку.
            guard !lines.contains(where: { $0.reserved || $0.inferred }), let batch = lines[0].batch,
                  lines.allSatisfy({ $0.batch == batch }),
                  Set(lines.compactMap(\.key)).count == lines.count,
                  lines.allSatisfy({ matches[$0.index].map { $0 == lines } ?? true }) else {
                uncertain.formUnion(lines.map(\.index))
                return
            }
            // Только целый стык одной партии подтверждает альтернативу
            // прямому холду. До сверки не снимаем ни одну из блокировок.
            if lines.contains(where: { !$0.changesStatus && competing[$0.index] != nil }) {
                uncertain.formUnion(lines.map(\.index))
                for part in lines where !part.changesStatus {
                    if let payments = competing[part.index] { uncertain.formUnion(payments) }
                }
                return
            }
            // Сверяем номера и между независимыми стыками. При конфликте
            // ни один из двух переносов не подтверждён.
            for part in lines {
                matches[part.index] = lines
                if let key = part.key, let owner = owners.updateValue(part.index, forKey: key),
                   owner != part.index, let previous = matches[owner] {
                    uncertain.formUnion(previous.map(\.index))
                    uncertain.formUnion(lines.map(\.index))
                }
            }
            if lines.contains(where: \.changesStatus) {
                transitions.formUnion(lines.map(\.index))
            }
        }

        let byTail = try targetsByTail(
            amounts: amounts, options: options, saved: saved, checkCancellation: checkCancellation
        )
        func consider(_ left: Int, _ right: Int, _ source: Detail, _ target: Detail) throws {
            // Первые две строки могли уже получить прямые ключи при проведении
            // холдов. Их старые описания подтверждают третью строку цепочки.
            guard !existing.contains(initial[left]) || !existing.contains(initial[right])
                || !target.cuts.isEmpty else { return }
            let direction = (right - left).signum()
            // Принимаем совпадение только по границам слов. Если PDF
            // склеил слова, проверяем тот же путь лишь для предупреждения.
            // Каждую промежуточную строку собираем из начала и предыдущего хвоста.
            var pending: [(lines: [Line], tail: String, index: Int, detail: Detail)] = []
            for space in source.cuts {
                try checkCancellation?()
                let a = source.prefix + String(source.text[..<space])
                guard var first = try line(left, a, source.date) else { continue }
                let tail = source.tail(space)
                // Неизменившуюся пару проверит сам видимый стык. Одного
                // совпадения первой строки мало, если у второй менялся тип.
                if source.inferred, first.key == initial[left],
                   let page = rows[left].previousPageBreaks.last, rows[right].previousPageBreaks.contains(page),
                   let previous = rows[right].previousPageDescription,
                   compact(previous) == compact(target.prefix + tail + target.text) {
                    continue
                }
                first.inferred = source.inferred || source.text[space] != " "
                pending.append(([first], tail, right, target))
            }
            var visited = Set<Continuation>()
            while let (parts, tail, index, detail) = pending.popLast() {
                try checkCancellation?()
                // Разные разбиения привели к одному продолжению. Проверка
                // оставшейся части уже выполнена, а начало теперь спорное.
                guard visited.insert(Continuation(index: index, tail: tail, detail: detail)).inserted else {
                    uncertain.formUnion(parts.map(\.index))
                    continue
                }
                let name = detail.prefix + tail + (detail.text.isEmpty ? "" : " ")
                if var last = try line(index, name + detail.text, detail.date) {
                    // Если вся старая подпись состояла из чужого фрагмента,
                    // разрешена только отсрочка, даже при совпадении сумм.
                    last.inferred = detail.inferred || (detail.text.isEmpty && detail.prefix.isEmpty)
                    record(parts + [last])
                }
                for space in detail.cuts {
                    try checkCancellation?()
                    let head = name + String(detail.text[..<space])
                    guard var part = try line(index, head, detail.date) else { continue }
                    part.inferred = detail.inferred || detail.text[space] != " "
                    let rest = detail.tail(space)
                    // И внутри цепочки между страницами могли добавиться
                    // покупки. Идём только в исходном направлении выписки.
                    guard let next = byTail[compact(rest)] else { continue }
                    for (other, option) in next where (other - index).signum() == direction {
                        try checkCancellation?()
                        pending.append((parts + [part], rest, other, option))
                    }
                }
            }
        }
        // В БНБ без шапки фрагмент мог войти в начало следующей покупки.
        // Перемещаем только напечатанный над датой текст и требуем оба
        // проверенных ключа. Такой стык не даёт права на автосверку.
        func checkPrefix(_ left: Int, _ right: Int) throws {
            guard let raw = rows[left].nextPagePrefix, rows[right].leadingPagePrefix == raw else { return }
            let prefix = normalized(raw)
            for source in options[left] where source.text != "-" {
                let head = source.text.isEmpty ? "" : source.text + " "
                for target in options[right] where target.text == prefix || target.text.hasPrefix(prefix + " ") {
                    let limit = target.text.index(target.text.startIndex, offsetBy: prefix.count)
                    for end in target.cuts + [target.text.endIndex] where end > target.text.startIndex {
                        try checkCancellation?()
                        guard end <= limit else { break }
                        let name = source.prefix + head + String(target.text[..<end])
                        guard var first = try line(left, name, source.date, deferOnly: true) else { continue }
                        let rest = end == target.text.endIndex ? "" : target.tail(end)
                        // Прочерк сам по себе скрывался. С фрагментом перед
                        // ним он оставался частью старого названия.
                        let other = rest == "-" || rest.isEmpty
                            ? rows[right].pageOptionalPrefix ?? target.prefix : target.prefix + rest
                        guard let next = try line(right, other, target.date, deferOnly: true) else { continue }
                        first.inferred = true
                        record([first, next])
                    }
                }
            }
        }
        for index in rows.indices.dropLast() {
            try checkCancellation?()
            try checkPrefix(index, index + 1)
            try checkPrefix(index + 1, index)
            for left in options[index] {
                for right in options[index + 1] {
                    try consider(index, index + 1, left, right)
                    try consider(index + 1, index, right, left)
                }
            }
        }
        // Соседство само по себе не даёт права перенести заметку на одно
        // из нескольких возможных проведений. Ищем конкурентов и за пределами
        // соседней страницы, в том числе после вставки нового платежа.
        for (left, variants) in options.enumerated() where matches[left] == nil || transitions.contains(left) {
            try checkCancellation?()
            // Укороченная строка могла первой получить точный номер.
            // Проверяем полное название и тогда, когда этот номер уже занят.
            let checkRepeat = rows[left].unassignedPageTail != nil || rows[left].pageCard != nil
            for source in variants {
                // Только свободный проверенный ключ оставляет остаток группы
                // на сверке. Прямые номера и действующий холд сохраняются.
                if source.checkWhole, checkRepeat || !existing.contains(initial[left]),
                   let whole = try line(left, source.prefix + source.text, source.date, deferOnly: true),
                   !whole.reserved {
                    uncertain.insert(left)
                }
                for space in source.cuts {
                    let tail = source.tail(space)
                    guard let group = byTail[compact(tail)] else { continue }
                    let name = source.prefix + String(source.text[..<space])
                    guard try line(left, name, source.date) != nil else { continue }
                    for (right, target) in group where abs(right - left) > 1 {
                        try checkCancellation?()
                        guard matches[right] == nil || transitions.contains(right) else { continue }
                        try consider(left, right, source, target)
                    }
                }
            }
        }
        var result = rows
        for position in protected.union(uncertain) {
            result[position].previousPageDescription = nil
            result[position].previousPageBreaks = []
            result[position].previousPageDate = nil
        }
        for (index, parts) in matches where parts.first?.index == index {
            try checkCancellation?()
            if parts.contains(where: { uncertain.contains($0.index) }) {
                uncertain.formUnion(parts.map(\.index))
                continue
            }
            // Номера настоящих листов неотрицательны. Восстановленный
            // фрагмент сверяем целиком, не смешивая с видимыми границами.
            let boundary = -(index + 1)
            for part in parts {
                result[part.index].previousPageBreaks = [boundary]
                result[part.index].previousPageDescription = part.name
                result[part.index].previousPageDate = part.date
                result[part.index].previouslySkippedAmount = false
            }
        }
        return result
    }

    /// Между двумя операциями старой выписки банк мог добавить новую.
    /// Сопоставляем отрезанный хвост с точным началом старой детали второй
    /// строки. Индекс по границам слов исключает полный перебор пар.
    private static func targetsByTail(
        amounts: [[AmountKey]], options: [[Detail]], saved: [Position: [Entry]],
        checkCancellation: (() throws -> Void)?
    ) rethrows -> [String: [(Int, Detail)]] {
        var targets: [Position: [(Int, Detail)]] = [:]
        var empty: [Position: [(Int, Detail)]] = [:]
        let hasEmpty = options.contains { $0.contains { $0.text.isEmpty } }
        var tails = Set<String>()
        for (index, variants) in options.enumerated() {
            try checkCancellation?()
            for option in variants {
                // Без собственной детали строка может только завершать цепочку.
                // Ищем её по неизменной части названия перед старым фрагментом.
                if option.text.isEmpty {
                    let prefix = compact(option.prefix)
                    for amount in amounts[index] {
                        empty[Position(compactName: prefix, amount: amount), default: []].append((index, option))
                    }
                    continue
                }
                // Промежуточная строка сама может заканчиваться переносом.
                // Индексируем каждую границу целых слов, включая конец строки.
                for end in option.cuts + [option.text.endIndex] {
                    try checkCancellation?()
                    // Не связываем пустые ячейки со всеми старыми платежами
                    // на ту же сумму. Сначала требуем фрагмент из новой выписки.
                    if hasEmpty, end != option.text.endIndex { tails.insert(compact(option.tail(end))) }
                    guard end != option.text.startIndex else { continue }
                    let prefix = compact(String(option.text[..<end]))
                    for amount in amounts[index] {
                        targets[Position(compactName: prefix, amount: amount), default: []].append((index, option))
                    }
                }
            }
        }
        var byTail: [String: [(Int, Detail)]] = [:]
        var indexed = Set<Continuation>()
        func add(_ index: Int, _ detail: Detail, tail: String) {
            // Поиск в двух валютах может вывести на одну строку.
            let target = Continuation(index: index, tail: tail, detail: detail)
            if indexed.insert(target).inserted {
                byTail[tail, default: []].append((index, detail))
            }
        }
        func addEmpty(prefix: String, tail: String, amount: AmountKey) throws {
            let key = Position(compactName: compact(prefix), amount: amount)
            guard let group = empty[key] else { return }
            for (index, detail) in group {
                try checkCancellation?()
                add(index, detail, tail: tail)
            }
        }
        for (point, entries) in saved {
            try checkCancellation?()
            if tails.contains(point.compactName) {
                try addEmpty(prefix: "", tail: point.compactName, amount: point.amount)
            }
            for name in Set(entries.map({ normalized($0.item.merchantRaw) })) {
                for space in name.indices where name[space] == " " {
                    let prefix = name[..<space]
                    let suffix = compact(String(name[name.index(after: space)...]))
                    if tails.contains(suffix) {
                        try addEmpty(prefix: String(prefix), tail: suffix, amount: point.amount)
                    }
                    let key = Position(compactName: suffix, amount: point.amount)
                    guard let group = targets[key] else { continue }
                    for (index, detail) in group {
                        try checkCancellation?()
                        if let tail = detail.displacedText(in: prefix) { add(index, detail, tail: tail) }
                    }
                }
            }
        }
        return byTail
    }

    /// Отрицательные номера помечают только восстановленные стыки.
    static func hasReconstructedBoundary(_ row: ParsedRow) -> Bool {
        row.previousPageBreaks.contains { $0 < 0 }
    }

    static func compact(_ value: String) -> String {
        value.lowercased().filter { !$0.isWhitespace }
    }

    private static func normalized(_ value: String) -> String {
        value.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func details(_ row: ParsedRow, heads: Set<String>, printed: Set<String>) -> [Detail] {
        guard row.bankReference == nil, let detail = row.pageDetail else { return [] }
        let text = normalized(detail)
        let prefix: String
        if let type = row.pageDetailPrefix {
            prefix = type.isEmpty ? "" : normalized(type) + " "
        } else {
            let description = normalized(row.description)
            guard !text.isEmpty, description.hasSuffix(text) else { return [] }
            prefix = String(description.dropLast(text.count))
        }
        // Пустая ячейка и прочерк сами не дают начала для переноса.
        let starts = row.pageDetailPrefix == nil ? heads : []
        var result = [Detail(text: text, date: row.bookedAt, prefix: prefix, heads: starts)]
        if let type = row.pageOptionalPrefix, !prefix.isEmpty || printed.contains(type) {
            let other = prefix.isEmpty ? normalized(type) + " " : ""
            result.append(Detail(text: text, date: row.bookedAt, prefix: other, heads: starts, inferred: true))
        }
        if case let .original(raw, date) = row.pageCard {
            result.append(Detail(text: normalized(raw), date: date, prefix: "", heads: heads, originalCard: true))
        }
        if let tail = row.unassignedPageTail, text != "-" {
            // Старая граница могла проходить до или после новой. Если вся
            // колонка ушла на другой лист, начало описания будет пустым.
            let continuation = normalized(tail)
            result += result.map {
                let full = $0.text.isEmpty ? continuation : $0.text + " " + continuation
                return Detail(text: full, date: $0.date, prefix: $0.prefix, heads: heads, inferred: true)
            }
        }
        if case let .completed(note, date) = row.pageCard {
            // Вариант уже содержит окончание. Его достаточно лишь для предупреждения.
            result.append(Detail(text: normalized(note), date: date, prefix: "", heads: heads, inferred: true))
        }
        return result
    }

    /// Совпадение отпечатка уже фиксирует дату, сумму и текст. Противоречие
    /// двух известных кодов или сумм покупки отличает другой платёж того же дня.
    static func compatible(_ saved: FinanceTransaction, _ row: ParsedRow) -> Bool {
        guard saved.amount == row.amount else { return false }
        if let a = saved.mcc, let b = row.mcc, a != b { return false }
        if let a = saved.originalAmount, let b = row.originalAmount, a != b { return false }
        return true
    }

    /// Смена статуса без совпадения сумм допустима для предупреждения,
    /// только если хотя бы один документ подтверждает валютную покупку.
    private enum Settlement { case compatible, missingOriginal }

    private static func settlement(_ saved: FinanceTransaction, _ row: ParsedRow, at date: Date) -> Settlement? {
        guard saved.isPending != row.isPending,
              saved.amount.currency == row.amount.currency, saved.amount.isNegative == row.amount.isNegative,
              HoldMatcher.withinWindow(hold: saved.isPending ? saved.bookedAt : date,
                                       posted: saved.isPending ? date : saved.bookedAt) else { return nil }
        if let old = saved.originalAmount, let new = row.originalAmount {
            return old == new ? .compatible : nil
        }
        if saved.amount == row.amount { return .compatible }
        guard let original = saved.originalAmount ?? row.originalAmount, original.currency != row.amount.currency,
              saved.mcc == nil || row.mcc == nil || saved.mcc == row.mcc else { return nil }
        return .missingOriginal
    }

    /// Время может сдвинуться только между холдом и проведением. Старую дату
    /// передаём для вычисления ключа, новая остаётся в выписке. Архивный холд
    /// учитывается только в паре с проведением заменившей его партии.
    private static func candidates(
        _ entries: [Entry], row: ParsedRow, date: Date, direct: Bool,
        posted: UUID?, postings: [Posting: [Date]], statuses: [Status: Set<Money?>],
        verified: Set<FinanceTransaction.ID>, deferOnly: Bool,
        checkCancellation: (() throws -> Void)?
    ) rethrows -> (unique: Entry?, reserved: Bool)? {
        var found: Entry?
        var present = false
        var onlyReserved = true
        for entry in entries {
            try checkCancellation?()
            let saved = entry.item
            // Прямое совпадение уже определяет статус. Подтвердить прежнее
            // описание при смене статуса может лишь архивный холд, снятый
            // именно той партией, в которой записано это проведение.
            let confirmsPosting = saved.isPending && saved.deletedAt != nil
                && posted != nil && saved.supersededByBatchID == posted
            if direct, saved.isPending != row.isPending, !confirmsPosting { continue }
            let shifted = saved.bookedAt != date || saved.amount != row.amount
            let payment = shifted ? settlement(saved, row, at: date) : .compatible
            guard let payment else { continue }
            // Архивный холд не оспаривает соседнюю покупку, когда его
            // проведение уже подтверждено прямым отпечатком в этой выписке.
            if !row.isPending, let batch = saved.supersededByBatchID, posted != batch {
                let key = Posting(batch: batch, name: compact(row.description),
                                  price: saved.originalAmount ?? saved.amount, mcc: saved.mcc)
                if let dates = postings[key], dates.count == 1,
                   HoldMatcher.withinWindow(hold: saved.bookedAt, posted: dates[0]) { continue }
            }
            // Показанный в файле холд может быть самостоятельным. Он не
            // отменяет уже подтверждённую связь архивной записи с проведением.
            if !confirmsPosting, saved.isPending != row.isPending,
               let originals = statuses[Status(row, as: saved).group(forSettlement: true)] {
                if originals.contains(saved.originalAmount) { continue }
                if saved.originalAmount == nil || originals.contains(nil) {
                    // Банк не напечатал исходную сумму. Остатка в BYN недостаточно
                    // для выбора между двумя холдами в разных валютах.
                    present = true
                    onlyReserved = false
                    continue
                }
            }
            // Без исходной суммы при смене курса можно только предупредить.
            present = true
            // Время и сумма подходят, но MCC может принадлежать другой покупке.
            // Занятый прямым повтором номер остаётся занятым и при таком
            // расхождении. Сам ключ несовместимой строке не передаём.
            if !entry.reserved || !verified.contains(saved.id) { onlyReserved = false }
            guard payment != .missingOriginal || deferOnly else { continue }
            if saved.deletedAt != nil, !confirmsPosting {
                // Удаление вручную сохраняет исходный отпечаток. Он
                // подтверждает повтор, но не разрешает менять статус.
                guard saved.supersededByBatchID == nil, saved.isPending == row.isPending else { continue }
            }
            // Пропуск MCC допустим для предупреждения по полному названию
            // или при прямом подтверждении архивного холда. Заменять активный
            // холд по такому предположению нельзя. Разные известные коды исключены.
            let missingCode = saved.mcc == nil || row.mcc == nil
            guard saved.mcc == row.mcc || (missingCode && (deferOnly || confirmsPosting)),
                  saved.postedAt == row.postedAt,
                  saved.originalAmount == nil || row.originalAmount == nil || saved.originalAmount == row.originalAmount
            else { continue }
            guard verified.contains(saved.id) else { continue }
            // Прямые повторы уже заняли свои номера. При отсутствии свободных
            // сохраняем один занятый номер только для проверки неоднозначности.
            if let previous = found {
                if entry.reserved { continue }
                // Два проверенных ключа оставляют соседа на сверку,
                // даже когда для текущей строки есть прямой отпечаток.
                if !previous.reserved { return (nil, false) }
            }
            found = entry
        }
        // Слабое сходство с другой операцией (например, при разном MCC)
        // не оспаривает прямое совпадение и не доказывает принадлежность
        // фрагмента без второй строки. Несколько проверенных ключей учтены выше.
        if let found { return (found, found.reserved) }
        guard present, !direct, !deferOnly else { return nil }
        return (nil, onlyReserved)
    }
}
