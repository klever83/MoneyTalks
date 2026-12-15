import Domain
import Foundation

/// При другой длине периода банк может напечатать прежний стык внутри листа.
/// Старая версия относила конец одной детали к началу следующей. Для проверки
/// нужны обе сохранённые строки одной партии, тот же счёт и тот же фрагмент.
/// Сумма и время только сужают поиск. Сами по себе они не доказывают повтор.
enum ReflowedStatement {
    private struct Position: Hashable {
        var date: Date
        var amount: Money
    }

    private struct Entry {
        let item: FinanceTransaction
        let key: String
        let batch: UUID
        var repeated = false
    }

    private struct Pair: Equatable {
        let left: Int
        let right: Int
        let oldLeft: String
        let oldRight: String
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

        let reserved = Set(initial)
        // Архивный холд подтверждает старое описание только вместе с
        // проведённой строкой именно той партии, которая его заменила.
        var posted: [String: UUID] = [:]
        for item in history where item.deletedAt == nil && !item.isPending && item.accountID == accountID {
            try checkCancellation?()
            if let key = item.fingerprint, reserved.contains(key), existing.contains(key),
               item.source == .imported, let batch = item.importBatchID {
                posted[key] = batch
            }
        }
        var saved: [Position: [String: Entry]] = [:]
        for item in history {
            try checkCancellation?()
            guard item.source == .imported, item.accountID == accountID,
                  item.deletedAt == nil || (item.isPending && item.supersededByBatchID != nil),
                  let batch = item.importBatchID, let key = item.fingerprint,
                  existing.contains(key), !reserved.contains(key) else { continue }
            let point = Position(date: item.bookedAt, amount: item.originalAmount ?? item.amount)
            let name = normalized(item.merchantRaw)
            if saved[point]?[name] == nil {
                saved[point, default: [:]][name] = Entry(item: item, key: key, batch: batch)
            } else {
                saved[point]?[name]?.repeated = true
            }
        }
        guard !saved.isEmpty else { return rows }

        var matches: [Int: Pair] = [:]
        func consider(_ left: Int, _ right: Int) throws {
            let from = rows[left]
            let to = rows[right]
            guard from.previousPageDescription == nil, to.previousPageDescription == nil,
                  from.bankReference == nil, to.bankReference == nil,
                  let source = from.pageDetail, let target = to.pageDetail,
                  !existing.contains(initial[left]) || !existing.contains(initial[right]),
                  let before = saved[Position(date: from.bookedAt, amount: from.originalAmount ?? from.amount)],
                  let after = saved[Position(date: to.bookedAt, amount: to.originalAmount ?? to.amount)]
            else { return }
            let first = normalized(from.description)
            let second = normalized(to.description)
            let sourceDetail = normalized(source)
            let targetDetail = normalized(target)
            guard !targetDetail.isEmpty, first.hasSuffix(sourceDetail), second.hasSuffix(targetDetail) else { return }
            let prefix = second.dropLast(targetDetail.count)
            // Перемещение целой части по границе слов, без нечёткого поиска.
            let start = first.index(first.endIndex, offsetBy: -sourceDetail.count)
            for space in first[start...].indices where first[space] == " " {
                try checkCancellation?()
                let a = String(first[..<space])
                guard let original = before[a] else { continue }
                let tail = first[first.index(after: space)...]
                let b = "\(prefix)\(tail) \(targetDetail)"
                guard let neighbor = after[b], neighbor.key != original.key else { continue }
                let pair = Pair(left: left, right: right, oldLeft: a, oldRight: b)
                guard original.batch == neighbor.batch, !original.repeated, !neighbor.repeated,
                      verifies(original, from, posted: posted[initial[left]]),
                      verifies(neighbor, to, posted: posted[initial[right]]),
                      matches[left].map({ $0 == pair }) ?? true, matches[right].map({ $0 == pair }) ?? true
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
            try consider(index, index + 1)
            try consider(index + 1, index)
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
            result[pair.left].previousPageBreaks = [boundary]
            result[pair.left].previousPageDescription = pair.oldLeft
            result[pair.right].previousPageBreaks = [boundary]
            result[pair.right].previousPageDescription = pair.oldRight
        }
        return result
    }

    private static func normalized(_ value: String) -> String {
        value.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// После ручной правки отпечаток может относиться к прежним данным.
    /// Подтверждаем исходное описание, время и сумму, включая валюту покупки.
    private static func verifies(_ entry: Entry, _ row: ParsedRow, posted: UUID?) -> Bool {
        let saved = entry.item
        if saved.deletedAt != nil, posted == nil || saved.supersededByBatchID != posted { return false }
        guard saved.amount == row.amount, saved.originalAmount == row.originalAmount,
              saved.postedAt == row.postedAt, saved.mcc == row.mcc else { return false }
        var copy = row
        copy.description = saved.merchantRaw
        copy.isPending = saved.isPending
        return ImportDeduplicator.fingerprint(for: copy, accountID: saved.accountID, occurrence: 0) == entry.key
    }
}
