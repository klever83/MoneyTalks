import Domain
import Foundation

/// При другой длине периода банк может напечатать прежний стык внутри листа.
/// Старая версия относила конец одной детали к началу следующей. Для проверки
/// нужны обе сохранённые строки одной партии, тот же счёт и тот же фрагмент.
/// Сумма и время только сужают поиск. Сами по себе они не доказывают повтор.
enum ReflowedStatement {
    private struct Position: Hashable {
        let name: String
        let amount: Money

        init(name: String, amount: Money) {
            // Отпечаток устойчив к лишнему пробелу внутри напечатанного слова.
            // Сами границы переноса ищем в исходной строке, до удаления пробелов.
            self.name = compact(name)
            self.amount = amount
        }
    }

    private struct Posting: Hashable {
        let name: String
        let date: Date
        let amount: Money
        let original: Money?
        let mcc: Int?
    }

    private struct Entry {
        let item: FinanceTransaction
        let key: String
        let batch: UUID
        let reserved: Bool
    }

    /// Отдельный платёж на ту же сумму не становится проведением, если
    /// документ по-прежнему содержит сам холд. Учитываем и другие страницы.
    private struct Status: Hashable {
        let name: String
        let date: Date
        let amount: Money
        let mcc: Int?
        let pending: Bool

        init(_ row: ParsedRow, as saved: FinanceTransaction? = nil) {
            name = compact(row.description)
            date = saved?.bookedAt ?? row.bookedAt
            amount = saved?.amount ?? row.amount
            mcc = saved == nil ? row.mcc : saved?.mcc
            pending = saved?.isPending ?? row.isPending
        }
    }

    /// Отдельный вариант нужен Альфе. Пока маркер покупки был разделён,
    /// дата в начале колонки оставалась частью текста.
    private struct Detail: Hashable {
        let text: String
        let date: Date
        let prefix: String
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

        init(_ index: Int, name: String, date: Date, pending: Bool, match: Entry?) {
            self.index = index
            self.name = match?.item.merchantRaw ?? name
            self.date = match?.item.bookedAt ?? date
            key = match?.key
            batch = match?.batch
            reserved = match?.reserved == true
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
        guard rows.count >= 2, !existing.isEmpty, let history, !history.isEmpty,
              rows.contains(where: { $0.pageDetail != nil }), !initial.allSatisfy(existing.contains)
        else { return rows }

        let direct = Dictionary(zip(initial, rows.indices), uniquingKeysWith: { first, _ in first })
        let statuses = Set(try rows.map { row in
            try checkCancellation?()
            return Status(row)
        })
        var posted: [Posting: Set<UUID>] = [:]
        func batches(_ row: ParsedRow) -> Set<UUID> {
            guard !row.isPending else { return [] }
            let key = Posting(
                name: normalized(row.description), date: row.bookedAt, amount: row.amount,
                original: row.originalAmount, mcc: row.mcc
            )
            return posted[key] ?? []
        }
        var directIndices = Set<Int>()
        var saved: [Position: [Entry]] = [:]
        for item in history {
            try checkCancellation?()
            guard item.source == .imported, item.accountID == accountID,
                  let batch = item.importBatchID, let key = item.fingerprint, existing.contains(key)
            else { continue }
            if item.deletedAt == nil && !item.isPending && direct[key] != nil {
                // Архивный холд подтверждает только его собственная замена
                // с теми же реквизитами и исходным номером повтора.
                let details = Posting(
                    name: normalized(item.merchantRaw), date: item.bookedAt, amount: item.amount,
                    original: item.originalAmount, mcc: item.mcc
                )
                posted[details, default: []].insert(batch)
            }
            // Номер с совместимыми реквизитами уже принадлежит конкретному
            // платежу. Нельзя заменить его другой строкой, даже когда число
            // дублей и остаток при такой подмене случайно не изменятся.
            // Одно прямое совпадение может оставить вторую строку без
            // объяснения. Учитываем эту пару при поиске неоднозначности.
            let reserved = direct[key].map { compatible(item, rows[$0]) } == true
            if reserved, let index = direct[key] { directIndices.insert(index) }
            let name = normalized(item.merchantRaw)
            let entry = Entry(item: item, key: key, batch: batch, reserved: reserved)
            saved[Position(name: name, amount: item.amount), default: []].append(entry)
            if let original = item.originalAmount, original != item.amount {
                saved[Position(name: name, amount: original), default: []].append(entry)
            }
        }
        // Сумма в валюте счёта остаётся в обоих документах даже тогда, когда
        // банк не повторил валюту покупки. Второй ключ нужен при смене курса.
        func stored(_ name: String, for row: ParsedRow) -> [Entry]? {
            let same = saved[Position(name: name, amount: row.amount)]
            guard let foreign = row.originalAmount, foreign != row.amount,
                  let other = saved[Position(name: name, amount: foreign)] else { return same }
            guard let same else { return other }
            // Совпадение по сумме счёта в другой день не исключает изменение
            // курса по холду. Каждую операцию проверяем только один раз.
            let known = Set(same.map(\.key))
            return same + other.filter { !known.contains($0.key) }
        }
        guard !saved.isEmpty else { return rows }

        var matches: [Int: [Line]] = [:]
        var transitions = Set<Int>()
        var protected = Set<Int>()
        let options = try rows.map { row in
            try checkCancellation?()
            return details(row)
        }
        func line(_ index: Int, _ name: String, _ date: Date) throws -> Line? {
            let row = rows[index]
            guard let entries = stored(name, for: row) else { return nil }
            let found = try candidates(
                entries, row: row, date: date, posted: batches(row), statuses: statuses,
                checkCancellation: checkCancellation
            )
            guard found.present else { return nil }
            return Line(index, name: name, date: date, pending: row.isPending, match: found.unique)
        }

        func record(_ lines: [Line]) {
            // Отдельная покупка с собственным прямым отпечатком и другим
            // MCC не оспаривает проведение подтверждённого холда.
            if lines.contains(where: { $0.key == nil && directIndices.contains($0.index) }) { return }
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
            // Одна часть уже занята точным дублем. Не забираем его номер
            // и не импортируем вторую часть как заведомо новую покупку.
            guard !lines.contains(where: \.reserved), let batch = lines[0].batch,
                  lines.allSatisfy({ $0.batch == batch }),
                  Set(lines.compactMap(\.key)).count == lines.count,
                  lines.allSatisfy({ matches[$0.index].map { $0 == lines } ?? true }) else {
                uncertain.formUnion(lines.map(\.index))
                return
            }
            for part in lines { matches[part.index] = lines }
            if lines.contains(where: \.changesStatus) {
                transitions.formUnion(lines.map(\.index))
            }
        }

        func consider(_ left: Int, _ right: Int, _ source: Detail, _ target: Detail) throws {
            guard !existing.contains(initial[left]) || !existing.contains(initial[right]) else { return }
            let step = right - left
            // Отрезать можно только целые слова из переносимой колонки.
            // Продолжаем цепочку, пока каждую промежуточную строку можно
            // собрать целиком из её собственного начала и предыдущего хвоста.
            var pending: [(lines: [Line], tail: String, index: Int, detail: Detail)] = []
            for space in source.text.indices where source.text[space] == " " {
                try checkCancellation?()
                let a = source.prefix + source.text[..<space]
                guard let first = try line(left, a, source.date) else { continue }
                let tail = String(source.text[source.text.index(after: space)...])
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
                let name = detail.prefix + tail + " "
                if let last = try line(index, name + detail.text, detail.date) {
                    record(parts + [last])
                }
                let next = index + step
                guard abs(step) == 1, rows.indices.contains(next), !options[next].isEmpty else { continue }
                for space in detail.text.indices where detail.text[space] == " " {
                    try checkCancellation?()
                    let head = name + detail.text[..<space]
                    guard let part = try line(index, head, detail.date) else { continue }
                    let rest = String(detail.text[detail.text.index(after: space)...])
                    for option in options[next] { pending.append((parts + [part], rest, next, option)) }
                }
            }
        }
        for index in rows.indices.dropLast() {
            try checkCancellation?()
            for left in options[index] {
                for right in options[index + 1] {
                    try consider(index, index + 1, left, right)
                    try consider(index + 1, index, right, left)
                }
            }
        }
        let byTail = try targetsByTail(
            rows: rows, options: options, saved: saved, checkCancellation: checkCancellation
        )
        // Соседство само по себе не даёт права перенести заметку на одно
        // из нескольких возможных проведений. Ищем конкурентов и за пределами
        // соседней страницы, в том числе после вставки нового платежа.
        for (left, variants) in options.enumerated() where matches[left] == nil || transitions.contains(left) {
            try checkCancellation?()
            for source in variants {
                for space in source.text.indices where source.text[space] == " " {
                    let name = source.prefix + source.text[..<space]
                    guard stored(name, for: rows[left]) != nil else { continue }
                    let tail = String(source.text[source.text.index(after: space)...])
                    guard let group = byTail[compact(tail)] else { continue }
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
        rows: [ParsedRow], options: [[Detail]], saved: [Position: [Entry]],
        checkCancellation: (() throws -> Void)?
    ) rethrows -> [String: [(Int, Detail)]] {
        var targets: [Position: [(Int, Detail)]] = [:]
        for (index, variants) in options.enumerated() {
            try checkCancellation?()
            let row = rows[index]
            for option in variants {
                let key = Position(name: option.text, amount: row.amount)
                targets[key, default: []].append((index, option))
                if let original = row.originalAmount, original != row.amount {
                    let foreign = Position(name: option.text, amount: original)
                    targets[foreign, default: []].append((index, option))
                }
            }
        }
        var byTail: [String: [(Int, Detail)]] = [:]
        for (point, entries) in saved {
            try checkCancellation?()
            for name in Set(entries.map({ normalized($0.item.merchantRaw) })) {
                for space in name.indices where name[space] == " " {
                    let suffix = String(name[name.index(after: space)...])
                    let key = Position(name: suffix, amount: point.amount)
                    guard let group = targets[key] else { continue }
                    let prefix = name[..<space]
                    for (index, detail) in group where prefix.hasPrefix(detail.prefix) {
                        try checkCancellation?()
                        let tail = String(prefix.dropFirst(detail.prefix.count))
                        byTail[compact(tail), default: []].append((index, detail))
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

    private static func compact(_ value: String) -> String {
        value.lowercased().filter { !$0.isWhitespace }
    }

    private static func normalized(_ value: String) -> String {
        value.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func details(_ row: ParsedRow) -> [Detail] {
        guard row.bankReference == nil, let detail = row.pageDetail else { return [] }
        let text = normalized(detail)
        let description = normalized(row.description)
        guard !text.isEmpty, description.hasSuffix(text) else { return [] }
        let prefix = String(description.dropLast(text.count))
        var result = [Detail(text: text, date: row.bookedAt, prefix: prefix)]
        if let card = row.pageCard {
            result.append(Detail(text: normalized(card.raw), date: card.date, prefix: ""))
        }
        return result
    }

    /// Совпадение отпечатка уже фиксирует дату, сумму и текст. Противоречие
    /// двух известных кодов или сумм покупки отличает другой платёж того же дня.
    private static func compatible(_ saved: FinanceTransaction, _ row: ParsedRow) -> Bool {
        guard saved.amount == row.amount else { return false }
        if let a = saved.mcc, let b = row.mcc, a != b { return false }
        if let a = saved.originalAmount, let b = row.originalAmount, a != b { return false }
        return true
    }

    /// Время может сдвинуться только между холдом и проведением. Старую дату
    /// передаём для вычисления ключа, новая остаётся в выписке. Архивный холд
    /// учитывается только в паре с проведением заменившей его партии.
    private static func candidates(
        _ entries: [Entry], row: ParsedRow, date: Date, posted: Set<UUID>, statuses: Set<Status>,
        checkCancellation: (() throws -> Void)?
    ) rethrows -> (present: Bool, unique: Entry?) {
        var found: Entry?
        var present = false
        for entry in entries {
            try checkCancellation?()
            let saved = entry.item
            if saved.isPending != row.isPending, statuses.contains(Status(row, as: saved)) { continue }
            if saved.bookedAt != date || saved.amount != row.amount {
                guard saved.isPending != row.isPending else { continue }
                var new = saved
                new.bookedAt = date
                new.amount = row.amount
                new.originalAmount = row.originalAmount
                new.isPending = row.isPending
                // Изменение кода при проведении ещё не разрешает пропустить
                // предупреждение. Окончательно проверяем MCC ниже.
                new.mcc = nil
                new.fingerprint = nil
                guard HoldMatcher.sameDetails(hold: row.isPending ? new : saved, posted: row.isPending ? saved : new)
                else { continue }
            }
            present = true
            if saved.deletedAt != nil {
                if let replacement = saved.supersededByBatchID {
                    guard saved.isPending, posted.contains(replacement) else { continue }
                } else {
                    // Удаление вручную сохраняет исходный отпечаток. Он
                    // подтверждает повтор, но не разрешает менять статус.
                    guard saved.isPending == row.isPending else { continue }
                }
            }
            // Для восстановления текста требуется тот же MCC, даже если
            // одна из сторон не сообщает его. На прямой повтор это не влияет.
            guard saved.mcc == row.mcc, saved.postedAt == row.postedAt,
                  saved.originalAmount == nil || row.originalAmount == nil || saved.originalAmount == row.originalAmount
            else { continue }
            // После ручной правки отпечаток может относиться к прежним данным.
            // Проверяем его заново. Номер для реальных повторов выделяется далее.
            var copy = row
            copy.description = saved.merchantRaw
            copy.bookedAt = saved.bookedAt
            copy.amount = saved.amount
            copy.isPending = saved.isPending
            guard ImportDeduplicator.fingerprint(for: copy, accountID: saved.accountID, occurrence: 0) == entry.key
            else { continue }
            guard found == nil else { return (true, nil) }
            found = entry
        }
        return (present, found)
    }
}
