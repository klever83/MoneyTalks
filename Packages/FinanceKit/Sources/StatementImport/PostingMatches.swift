import Domain
import Foundation

/// Сверка пересекающихся выписок. Подсказки считаются по каждой партии,
/// а пары для решения пользователя — по всем партиям выбранного счёта вместе.
package struct PostingMatches: Sendable, Identifiable {
    /// Одна сумма со знаком в один день проведения. Порядок строк выписки
    /// сохраняется, в том числе у двух внешне одинаковых покупок.
    package struct Group: Sendable, Identifiable {
        package let id: PostingKey
        package let incoming: [FinanceTransaction]
        package let saved: [FinanceTransaction]
        package var isSinglePair: Bool { incoming.count == 1 && saved.count == 1 }
    }

    /// Отложенная команда из диалога относится только к видимой версии сравнения.
    package let id = UUID()
    package let reviewed: Set<FinanceTransaction>
    package let counts: [UUID: Int]
    package let groups: [Group]

    /// Верхняя граница числа повторов для выбранного счёта. В отличие от суммы
    /// подсказок по партиям, каждая сторона пары учитывается не более одного раза.
    package var possibleCount: Int {
        groups.reduce(0) { $0 + min($1.incoming.count, $1.saved.count) }
    }

    /// Строка, уже зачтённая в текущем файле по точному или подтверждённому
    /// отпечатку, не покрывает ещё одну покупку той же суммы. В следующем
    /// файле платёж можно предложить заново, если его описание изменилось.
    /// - Parameter checkCancellation: останавливает сверку без публикации неполных групп.
    package init(
        incoming: [FinanceTransaction], saved: [FinanceTransaction], accounts: [UUID: Account.ID],
        target: Account.ID?, statementFingerprints: Set<String>, usedPostingIDs: Set<FinanceTransaction.ID> = [],
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows {
        var rows: [PostingKey: [FinanceTransaction]] = [:]
        var order: [PostingKey] = []
        for row in incoming {
            try checkCancellation?()
            guard let key = PostingKey(row) else { continue }
            if rows[key] == nil { order.append(key) }
            rows[key, default: []].append(row)
        }
        var used: [UUID: [PostingKey: Int]] = [:]
        var counts: [UUID: Int] = [:]
        var history: [PostingKey: [FinanceTransaction]] = [:]
        var reviewed = Set<FinanceTransaction>()
        reviewed.reserveCapacity(saved.count)
        for row in saved {
            try checkCancellation?()
            reviewed.insert(row)
            guard let id = row.importBatchID, accounts[id] == row.accountID,
                  let key = PostingKey(row), let limit = rows[key]?.count else { continue }
            if row.accountID == target {
                if usedPostingIDs.contains(row.id) { continue }
                if let fingerprint = row.fingerprint, statementFingerprints.contains(fingerprint) { continue }
                history[key, default: []].append(row)
            }
            if (used[id]?[key] ?? 0) < limit {
                used[id, default: [:]][key, default: 0] += 1
                counts[id, default: 0] += 1
            }
        }
        self.reviewed = reviewed
        self.counts = counts
        groups = try order.compactMap { key in
            try checkCancellation?()
            guard let incoming = rows[key], let saved = history[key] else { return nil }
            return Group(id: key, incoming: incoming, saved: try saved.sorted {
                try checkCancellation?()
                if $0.bookedAt != $1.bookedAt { return $0.bookedAt > $1.bookedAt }
                return $0.id.description < $1.id.description
            })
        }
    }

    /// Оценка до выбора счёта. Нельзя складывать результаты по партиям:
    /// один новый платёж может совпадать сразу с несколькими выписками.
    package static func counts(
        incoming: [FinanceTransaction], saved: [FinanceTransaction], accounts: [UUID: Account.ID]
    ) -> [UUID: Int] {
        PostingMatches(incoming: incoming, saved: saved, accounts: accounts, target: nil, statementFingerprints: []).counts
    }
}
