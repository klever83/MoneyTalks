import Domain
import Foundation

/// Операции в обработке (холды) при импорте.
///
/// Холд импортируется как обычная операция с отметкой `isPending` и сразу входит в остаток счёта:
/// так остаток в приложении совпадает с банковским, который холды уже учитывает. Когда операция
/// проведена, следующая выписка приносит её проведённой, иногда с другой суммой в валюте счёта
/// (пересчёт курса), и холд заменяется ею, а не дублируется. Холд, которого нет в выписке спустя
/// `expiry`, банк отменил: он тоже снимается.
public enum HoldMatcher {
    /// Проведённая операция приходит не раньше дня до холда и не позже этого срока после него.
    public static let window: TimeInterval = 14 * 86_400
    /// Холд, который выписка за его дату не содержит ни в каком виде и с даты которого прошёл
    /// этот срок, считается отменённым банком.
    static let expiry = FinanceTransaction.holdExpiry

    public struct Resolution: Sendable, Equatable {
        /// Сохранённые холды, которые провелись в этой выписке: проведённая операция → холд.
        public var replaced: [FinanceTransaction.ID: FinanceTransaction] = [:]
        /// Сохранённые холды, отменённые банком.
        public var cancelled: [FinanceTransaction] = []
        /// Новые холды, которые уже сохранены проведёнными (выписка старше уже загруженной).
        public var alreadyPosted: Set<FinanceTransaction.ID> = []
        /// Возможные проведения в неполном документе, включая неоднозначные пары.
        package var deferred: Set<FinanceTransaction.ID> = []

        /// Переносит решения только на проведение, найденное при сопоставлении.
        /// Автоматические правила не делают холд переводом. Перевод без пары у холда
        /// означает явный выбор пользователя. Отказ от него тоже сохраняется.
        func applyDecisions(to posted: inout FinanceTransaction) {
            guard let hold = replaced[posted.id] else { return }
            posted.note = hold.note
            posted.transferDeclined = hold.transferDeclined
            if hold.kind == .transfer, hold.transferPairID == nil, !hold.transferDeclined {
                posted.confirmOwnTransfer()
            } else if hold.categoryLocked {
                posted.categoryID = hold.categoryID
                posted.categoryLocked = true
            }
        }
    }

    /// У канала одна подпись обслуживает разных получателей. Когда разбор
    /// переноса изменил имя или номер повтора, восстановленный ключ не является
    /// доказательством того, что это одно и то же поручение.
    static func isChannel(_ name: String, key: String? = nil) -> Bool {
        MerchantNormalizer.channelKeys.contains(key ?? MerchantNormalizer.key(name))
    }

    /// То же окно используем при проверке риска повтора без исходной суммы.
    static func withinWindow(hold: Date, posted: Date) -> Bool {
        let offset = posted.timeIntervalSince(hold)
        return offset >= -86_400 && offset <= window
    }

    /// Эти признаки достаточны, чтобы отложить возможный дубль.
    /// Для замены холда дополнительно нужен положительный результат `matches`.
    static func sameDetails(hold: FinanceTransaction, posted: FinanceTransaction) -> Bool {
        guard hold.accountID == posted.accountID,
              hold.amount.isNegative == posted.amount.isNegative
        else { return false }
        guard withinWindow(hold: hold.bookedAt, posted: posted.bookedAt) else { return false }
        guard hold.amount.currency == posted.amount.currency else { return false }
        if let a = hold.originalAmount, let b = posted.originalAmount {
            guard a == b else { return false }
        } else if hold.amount != posted.amount { return false }
        if let a = hold.mcc, let b = posted.mcc, a != b { return false }
        // Ключ для правил удаляет номера магазинов. Для переноса личной заметки
        // оставляем их и игнорируем только регистр и пробелы между словами.
        func description(_ row: FinanceTransaction) -> String {
            row.merchantRaw.lowercased().filter { !$0.isWhitespace }
        }
        let merchant = description(hold)
        return !merchant.isEmpty && merchant == description(posted)
    }

    /// Проверяет счёт, знак, сумму в валюте счёта или покупки, дату в пределах окна
    /// и описание. Два известных MCC должны совпадать.
    /// Если хотя бы одна строка относится к банковскому каналу, нужен точный отпечаток
    /// без префикса холда. Это требование действует и при MCC наличных, и без кода.
    /// Для строк из `exactOnly` после переноса между страницами также нужен точный отпечаток.
    static func matches(
        hold: FinanceTransaction, posted: FinanceTransaction, exactOnly: Set<FinanceTransaction.ID> = []
    ) -> Bool {
        guard sameDetails(hold: hold, posted: posted) else { return false }
        // Отпечаток учитывает номер повтора даже у канала или числового названия.
        if let fingerprint = posted.fingerprint, hold.fingerprint == "p" + fingerprint { return true }
        // Для прежнего описания на стыке листов соседний холд не подходит
        // ни для замены, ни для отсрочки проведения в неполной выписке.
        guard !exactOnly.contains(hold.id), !exactOnly.contains(posted.id) else { return false }

        // Разные пробелы могут дать разные ключи при одинаковом описании выше.
        // У канала MCC 6010/6011 не позволяет отличить два платежа на одну сумму.
        let key = MerchantNormalizer.key(hold.merchantRaw)
        guard !isChannel(hold.merchantRaw, key: key),
              hold.merchantRaw == posted.merchantRaw || !isChannel(posted.merchantRaw) else { return false }
        return !key.isEmpty || CashWithdrawals.isCashOperation(hold)
    }

    /// В обоих порядках импорта и при отложенной сверке неполной выписки
    /// связывает банковский канал только по точному отпечатку.
    /// - Parameters:
    ///   - new: новые операции выписки (после отсева дублей).
    ///   - existing: сохранённые неудалённые операции счёта вокруг дат выписки (с запасом `window`).
    ///   - statementFingerprints: отпечатки всех строк выписки, включая дубли: холд, который
    ///     выписка всё ещё показывает в обработке, не отменён.
    ///   - period: период выписки.
    ///   - incomplete: отложить возможные проведения при пропусках в выписке.
    ///   - exactOnly: строки на стыках листов, которые нельзя связать с соседним холдом по близости дат.
    ///   - checkCancellation: прерывает сверку в обоих направлениях без частичного результата.
    public static func resolve(
        new: [FinanceTransaction],
        existing: [FinanceTransaction],
        statementFingerprints: Set<String>,
        period: DateInterval?,
        incomplete: Bool = false,
        exactOnly: Set<FinanceTransaction.ID> = [],
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> Resolution {
        var resolution = Resolution()
        // Одна выписка не показывает одну операцию дважды: холд, который она всё ещё показывает
        // в обработке, не проведён её же строками (соседняя поездка в метро на ту же сумму — другая операция).
        let inStatement = { (transaction: FinanceTransaction) in
            transaction.fingerprint.map(statementFingerprints.contains) ?? false
        }
        let holds = existing.filter { $0.isPending && $0.deletedAt == nil && !inStatement($0) }
        let posted = new.filter { !$0.isPending }
        if incomplete {
            // Отсутствующая строка может изменить выбор ближайшей пары.
            // Отложим все возможные проведения, не выбирая победителя.
            for item in posted {
                let possible = try holds.contains { hold in
                    try checkCancellation?()
                    return matches(hold: hold, posted: item, exactOnly: exactOnly)
                }
                if possible { resolution.deferred.insert(item.id) }
            }
        } else {
            for (hold, transaction) in try pairs(holds, posted, exactOnly: exactOnly, checkCancellation: checkCancellation) {
                resolution.replaced[transaction.id] = hold
            }
        }

        let replacedIDs = Set(resolution.replaced.values.map(\.id))
        if !incomplete, let period {
            resolution.cancelled = holds.filter { hold in
                !replacedIDs.contains(hold.id)
                    && period.contains(hold.bookedAt)
                    && period.end.timeIntervalSince(hold.bookedAt) >= expiry
            }
        }

        // Выписка старше уже загруженной: её холды давно проведены и сохранены. Проведённая операция,
        // которую показывает эта же выписка, — не версия её холда, а другая операция.
        let savedPosted = existing.filter {
            !$0.isPending && $0.deletedAt == nil && $0.source == .imported && !inStatement($0)
        }
        let newHolds = new.filter(\.isPending)
        let prior = try pairs(newHolds, savedPosted, exactOnly: exactOnly, checkCancellation: checkCancellation)
        resolution.alreadyPosted = Set(prior.map(\.hold.id))
        return resolution
    }

    /// Точное совпадение отпечатков (без признака холда) учитывает кратность
    /// одинаковых покупок. Затем берём ближайшие по времени пары. При равном
    /// расстоянии не переносим данные на произвольно выбранную строку.
    /// Отмену проверяем и для неподходящих кандидатов, пока список пар ещё пуст.
    static func pairs(
        _ holds: [FinanceTransaction], _ posted: [FinanceTransaction],
        exactOnly: Set<FinanceTransaction.ID> = [],
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [(hold: FinanceTransaction, posted: FinanceTransaction)] {
        struct Edge {
            var hold: Int
            var posted: Int
            var distance: TimeInterval
        }
        var edges: [Edge] = []
        for (h, hold) in holds.enumerated() {
            for (p, transaction) in posted.enumerated() {
                if p.isMultiple(of: 64) { try checkCancellation?() }
                guard matches(hold: hold, posted: transaction, exactOnly: exactOnly) else { continue }
                let exact = transaction.fingerprint.map { hold.fingerprint == "p" + $0 } ?? false
                let distance = exact ? -1 : abs(transaction.bookedAt.timeIntervalSince(hold.bookedAt))
                edges.append(Edge(hold: h, posted: p, distance: distance))
            }
        }
        var usedHolds = Set<Int>()
        var usedPosted = Set<Int>()
        var result: [(FinanceTransaction, FinanceTransaction)] = []
        try checkCancellation?()
        let groups = Dictionary(grouping: edges, by: \.distance)
        for distance in groups.keys.sorted() {
            try checkCancellation?()
            let available = (groups[distance] ?? []).filter {
                !usedHolds.contains($0.hold) && !usedPosted.contains($0.posted)
            }
            let left = Dictionary(grouping: available, by: \.hold)
            let right = Dictionary(grouping: available, by: \.posted)
            for edge in available {
                usedHolds.insert(edge.hold)
                usedPosted.insert(edge.posted)
                if left[edge.hold]?.count == 1, right[edge.posted]?.count == 1 {
                    result.append((holds[edge.hold], posted[edge.posted]))
                }
            }
        }
        return result
    }
}
