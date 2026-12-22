import Domain
import Foundation

/// Решение по одному проведению из текущей выписки. Отсутствие решения
/// оставляет строку для следующей сверки, без записи или снятия холда.
public enum HoldDecision: Equatable, Sendable {
    /// Банк окончательно провёл конкретную операцию в обработке.
    case same(FinanceTransaction.ID)
    /// Это самостоятельная операция. Существующий холд остаётся в истории.
    case separate
}

/// Сравнение строится до применения решений пользователя. Поэтому в превью
/// всегда можно передумать, а выбор одной пары не решает участь остальных.
package struct HoldReview: Sendable {
    package struct Row: Identifiable, Sendable {
        package var id: FinanceTransaction.ID { posted.id }
        package let posted: FinanceTransaction
        package let candidates: [FinanceTransaction]
        /// Номер из полной выписки, включая уже учтённые платежи.
        package let position: Int
    }

    /// Отложенная команда из прежнего превью не действует в новом.
    package let id = UUID()
    package let rows: [Row]
    package let choices: [FinanceTransaction.ID: HoldDecision]
    private let owner: [FinanceTransaction.ID: FinanceTransaction.ID]
    /// Если один холд нужен нескольким строкам, его нельзя снять, пока одна
    /// из них ещё отложена. При повторе это могло бы сделать её новой покупкой
    /// или автоматически связать с единственным оставшимся холдом.
    package let needsMoreChoices: Bool

    package func canUse(hold: FinanceTransaction.ID, for posting: FinanceTransaction.ID) -> Bool {
        guard owner[hold] == nil || owner[hold] == posting else { return false }
        return candidates[posting]?.contains(hold) == true
    }

    /// Состав связей сравниваем по идентификаторам. Версии самих холдов
    /// сверяются с единым снимком в HoldWindow. Открытие очередной карточки
    /// не должно заново перебирать каждый список возможных платежей.
    package let candidates: [FinanceTransaction.ID: Set<FinanceTransaction.ID>]

    /// Отпечаток может остаться тем же при перестановке одинаковых покупок.
    /// При пересчёте сверяем и номер строки в открытом документе.
    package var positions: [FinanceTransaction.ID: Int] {
        Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.position) })
    }

    /// Исходные операции для экрана берём из выписки. Для технической проверки
    /// разрыва страницы у той же строки может быть восстановленное описание.
    init?(
        imported: [FinanceTransaction], positions: [Int],
        choices requested: [FinanceTransaction.ID: HoldDecision], resolution: inout HoldMatcher.Resolution,
        checkCancellation: (() throws -> Void)?
    ) rethrows {
        guard !resolution.review.isEmpty, imported.count == positions.count else { return nil }
        var entries: [Row] = []
        var seen = Set<FinanceTransaction.ID>()
        var applied: [FinanceTransaction.ID: HoldDecision] = [:]
        var owners: [FinanceTransaction.ID: FinanceTransaction.ID] = [:]
        var replacements: [FinanceTransaction.ID: FinanceTransaction] = [:]
        for (item, position) in zip(imported, positions) {
            try checkCancellation?()
            guard let matches = resolution.review[item.id], !matches.isEmpty else { continue }
            // При совпавших идентификаторах невозможно адресовать ответ одной
            // строке. Оставляем весь спор отложенным до записи каких-либо решений.
            guard seen.insert(item.id).inserted else { return nil }
            let candidates = matches.sorted {
                if $0.bookedAt != $1.bookedAt { return $0.bookedAt < $1.bookedAt }
                return $0.id.rawValue.uuidString < $1.id.rawValue.uuidString
            }
            entries.append(Row(posted: item, candidates: candidates, position: position))
            guard let choice = requested[item.id] else { continue }
            if case let .same(id) = choice {
                guard owners[id] == nil, let hold = candidates.first(where: { $0.id == id }) else { continue }
                owners[id] = item.id
                replacements[item.id] = hold
            }
            applied[item.id] = choice
        }
        // Применяем запрос целиком. Изменение состава не должно тихо оставить
        // только первую из двух команд по уже занятому холду.
        if applied != requested {
            applied.removeAll()
            owners.removeAll()
            replacements.removeAll()
        }
        for (id, hold) in replacements { resolution.replaced[id] = hold }
        resolution.deferred.subtract(applied.keys)
        rows = entries
        candidates = try Dictionary(uniqueKeysWithValues: entries.map { row in
            try checkCancellation?()
            return (row.id, Set(row.candidates.map(\.id)))
        })
        choices = applied
        owner = owners
        needsMoreChoices = entries.contains { row in
            applied[row.id] == nil && row.candidates.contains { owners[$0.id] != nil }
        }
    }
}
