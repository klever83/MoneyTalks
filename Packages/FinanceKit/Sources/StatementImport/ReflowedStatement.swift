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
    }

    /// Отдельный вариант нужен Альфе. Пока маркер покупки был разделён,
    /// дата в начале колонки оставалась частью текста.
    private struct Detail {
        let text: String
        let date: Date
        let prefix: String
    }

    private struct Pair: Equatable {
        let left: Int
        let right: Int
        let oldLeft: String
        let oldRight: String
        let leftDate: Date
        let rightDate: Date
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
        var posted: [Posting: Set<UUID>] = [:]
        func batches(_ row: ParsedRow) -> Set<UUID> {
            guard !row.isPending else { return [] }
            let key = Posting(
                name: normalized(row.description), date: row.bookedAt, amount: row.amount,
                original: row.originalAmount, mcc: row.mcc
            )
            return posted[key] ?? []
        }
        var saved: [Position: [Entry]] = [:]
        for item in history {
            try checkCancellation?()
            guard item.source == .imported, item.accountID == accountID,
                  item.deletedAt == nil || (item.isPending && item.supersededByBatchID != nil),
                  let batch = item.importBatchID, let key = item.fingerprint, existing.contains(key)
            else { continue }
            if item.deletedAt == nil && !item.isPending && direct[key] != nil {
                // Порядковый номер ещё не выровнен по MCC. Учитываем все
                // подтверждённые операции группы с совпавшими реквизитами.
                let details = Posting(
                    name: normalized(item.merchantRaw), date: item.bookedAt, amount: item.amount,
                    original: item.originalAmount, mcc: item.mcc
                )
                posted[details, default: []].insert(batch)
            }
            // Номер с совместимыми реквизитами уже принадлежит конкретному
            // платежу. Нельзя заменить его другой строкой, даже когда число
            // дублей и остаток при такой подмене случайно не изменятся.
            if let index = direct[key], item.deletedAt == nil, compatible(item, rows[index]) { continue }
            let name = normalized(item.merchantRaw)
            let entry = Entry(item: item, key: key, batch: batch)
            saved[Position(name: name, amount: item.amount), default: []].append(entry)
            if let original = item.originalAmount, original != item.amount {
                saved[Position(name: name, amount: original), default: []].append(entry)
            }
        }
        // Сумма в валюте счёта остаётся в обоих документах даже тогда, когда
        // банк не повторил валюту покупки. Второй ключ нужен при смене курса.
        func stored(_ name: String, for row: ParsedRow) -> [Entry]? {
            if let same = saved[Position(name: name, amount: row.amount)] { return same }
            guard let foreign = row.originalAmount else { return nil }
            return saved[Position(name: name, amount: foreign)]
        }
        guard !saved.isEmpty else { return rows }

        var matches: [Int: Pair] = [:]
        let options = try rows.map { row in
            try checkCancellation?()
            return details(row)
        }
        func consider(_ left: Int, _ right: Int, _ source: Detail, _ target: Detail) throws {
            let from = rows[left]
            let to = rows[right]
            guard !existing.contains(initial[left]) || !existing.contains(initial[right]) else { return }
            // Перемещение целой части по границе слов, без нечёткого поиска.
            for space in source.text.indices where source.text[space] == " " {
                try checkCancellation?()
                let a = source.prefix + source.text[..<space]
                guard let before = stored(a, for: from) else { continue }
                let tail = source.text[source.text.index(after: space)...]
                let b = "\(target.prefix)\(tail) \(target.text)"
                guard let after = stored(b, for: to) else { continue }

                let leftItems = try candidates(
                    before, row: from, date: source.date, posted: batches(from), checkCancellation: checkCancellation
                )
                guard leftItems.present else { continue }
                let rightItems = try candidates(
                    after, row: to, date: target.date, posted: batches(to), checkCancellation: checkCancellation
                )
                guard rightItems.present else { continue }
                guard let original = leftItems.unique, let neighbor = rightItems.unique,
                      original.batch == neighbor.batch, neighbor.key != original.key else {
                    uncertain.formUnion([left, right])
                    continue
                }
                let pair = Pair(
                    left: left, right: right, oldLeft: a, oldRight: b,
                    leftDate: original.item.bookedAt, rightDate: neighbor.item.bookedAt
                )
                guard matches[left].map({ $0 == pair }) ?? true, matches[right].map({ $0 == pair }) ?? true
                else {
                    uncertain.formUnion([left, right])
                    continue
                }
                matches[left] = pair
                matches[right] = pair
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
        for (left, variants) in options.enumerated() where matches[left] == nil {
            try checkCancellation?()
            for source in variants {
                for space in source.text.indices where source.text[space] == " " {
                    let name = source.prefix + source.text[..<space]
                    guard stored(name, for: rows[left]) != nil else { continue }
                    let tail = String(source.text[source.text.index(after: space)...])
                    guard let group = byTail[tail] else { continue }
                    for (right, target) in group where abs(right - left) > 1 {
                        try checkCancellation?()
                        guard matches[right] == nil else { continue }
                        try consider(left, right, source, target)
                    }
                }
            }
        }
        var result = rows
        for (index, pair) in matches where pair.left == index {
            if uncertain.contains(pair.left) || uncertain.contains(pair.right) {
                uncertain.formUnion([pair.left, pair.right])
                continue
            }
            // Настоящие номера листов неотрицательны. Для каждой восстановленной
            // пары нужна собственная граница, даже если в PDF были и обычные.
            let boundary = -(index + 1)
            for (position, name, date) in [
                (pair.left, pair.oldLeft, pair.leftDate), (pair.right, pair.oldRight, pair.rightDate)
            ] {
                result[position].previousPageBreaks = [boundary]
                result[position].previousPageDescription = name
                result[position].previousPageDate = date
                result[position].previouslySkippedAmount = false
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
        for point in saved.keys {
            try checkCancellation?()
            let name = point.name
            for space in name.indices where name[space] == " " {
                let suffix = String(name[name.index(after: space)...])
                let key = Position(name: suffix, amount: point.amount)
                guard let group = targets[key] else { continue }
                let prefix = name[..<space]
                for (index, detail) in group where prefix.hasPrefix(detail.prefix) {
                    try checkCancellation?()
                    let tail = String(prefix.dropFirst(detail.prefix.count))
                    byTail[tail, default: []].append((index, detail))
                }
            }
        }
        return byTail
    }

    /// Отрицательные номера помечают только восстановленные стыки.
    static func hasReconstructedBoundary(_ row: ParsedRow) -> Bool {
        row.previousPageBreaks.contains { $0 < 0 }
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
        _ entries: [Entry], row: ParsedRow, date: Date, posted: Set<UUID>,
        checkCancellation: (() throws -> Void)?
    ) rethrows -> (present: Bool, unique: Entry?) {
        var found: Entry?
        var present = false
        for entry in entries {
            try checkCancellation?()
            let saved = entry.item
            if saved.bookedAt != date {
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
            if saved.deletedAt != nil, saved.supersededByBatchID.map(posted.contains) != true { continue }
            // Для восстановления текста требуется тот же MCC, даже если
            // одна из сторон не сообщает его. На прямой повтор это не влияет.
            guard compatible(saved, row), saved.mcc == row.mcc, saved.postedAt == row.postedAt else { continue }
            // После ручной правки отпечаток может относиться к прежним данным.
            // Проверяем его заново. Номер для реальных повторов выделяется далее.
            var copy = row
            copy.description = saved.merchantRaw
            copy.bookedAt = saved.bookedAt
            copy.isPending = saved.isPending
            guard ImportDeduplicator.fingerprint(for: copy, accountID: saved.accountID, occurrence: 0) == entry.key
            else { continue }
            guard found == nil else { return (true, nil) }
            found = entry
        }
        return (present, found)
    }
}
