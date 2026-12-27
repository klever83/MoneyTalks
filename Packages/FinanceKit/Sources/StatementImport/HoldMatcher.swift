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
        /// Новые строки, для которых из-за пропусков или конкуренции нельзя подтвердить пару.
        package var deferred: Set<FinanceTransaction.ID> = []

        /// Пропущенная строка не должна занимать первый свободный номер повтора.
        /// Иначе более короткая выписка получит для той же покупки другой отпечаток.
        /// Берём номера только из новых строк той же группы, не меняя сохранённые.
        mutating func removeSkipped(
            from items: inout [FinanceTransaction], rows: ImportDeduplicator.Match, ordered: [String],
            checkCancellation: (() throws -> Void)?
        ) rethrows {
            // Уже проведённый холд занимает свой номер. Без него в старой
            // выписке две одинаковые строки канала станут тремя при повторе.
            guard !deferred.isEmpty else {
                items.removeAll { alreadyPosted.contains($0.id) }
                return
            }
            let candidates = items.indices.filter { !alreadyPosted.contains(items[$0].id) }
            let groups = try Dictionary(grouping: candidates) { index in
                try checkCancellation?()
                return ImportDeduplicator.fingerprint(
                    for: rows.new[index].row, accountID: items[index].accountID, occurrence: 0
                )
            }
            let original = items
            let removed = Set(candidates.filter { deferred.contains(items[$0].id) })
            // Сверка с историей могла уже переставить ключи. Номера слотов
            // берём по исходным отпечаткам, а не по позиции покупки в файле.
            let position = Dictionary(ordered.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
            func order(_ i: Int) -> Int { position[rows.new[i].fingerprint] ?? Int.max }
            for group in groups.values where group.count > 1 && group.contains(where: removed.contains) {
                let slots = group.sorted { order($0) < order($1) }
                let kept = slots.filter { !removed.contains($0) }
                for (index, slot) in zip(kept, slots) where index != slot {
                    // ID превью зависит от отпечатка. Пару с холдом переносим вместе с ним.
                    let oldID = items[index].id
                    items[index].id = original[slot].id
                    items[index].fingerprint = original[slot].fingerprint
                    replaced[items[index].id] = replaced.removeValue(forKey: oldID)
                }
            }
            items = candidates.compactMap { removed.contains($0) ? nil : items[$0] }
        }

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
        var disputedHolds = Set<FinanceTransaction.ID>()
        if incomplete {
            // Отсутствующая строка может изменить состав кандидатов.
            // Отложим все возможные проведения, не выбирая победителя.
            for item in posted {
                let possible = try holds.contains { hold in
                    try checkCancellation?()
                    return matches(hold: hold, posted: item, exactOnly: exactOnly)
                }
                if possible { resolution.deferred.insert(item.id) }
            }
        } else {
            let selected = try pairs(
                holds, posted, exactOnly: exactOnly,
                onAmbiguity: { hold, transaction in
                    disputedHolds.insert(hold.id)
                    resolution.deferred.insert(transaction.id)
                },
                checkCancellation: checkCancellation
            )
            for (hold, transaction) in selected {
                resolution.replaced[transaction.id] = hold
            }
        }

        let replacedIDs = Set(resolution.replaced.values.map(\.id))
        if !incomplete, let period {
            resolution.cancelled = holds.filter { hold in
                !replacedIDs.contains(hold.id) && !disputedHolds.contains(hold.id)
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
        let prior = try pairs(
            newHolds, savedPosted, exactOnly: exactOnly,
            onAmbiguity: { hold, _ in resolution.deferred.insert(hold.id) },
            checkCancellation: checkCancellation
        )
        resolution.alreadyPosted = Set(prior.map(\.hold.id))
        return resolution
    }

    /// Сначала закрепляем однозначные пары по отпечатку с номером повтора.
    /// Среди оставшихся строк нужна единственная пара с обеих сторон. Близость
    /// дат не исключает других кандидатов, поэтому откладываем всех участников спора.
    /// Отмену проверяем и для неподходящих кандидатов, пока список пар ещё пуст.
    static func pairs(
        _ holds: [FinanceTransaction], _ posted: [FinanceTransaction],
        exactOnly: Set<FinanceTransaction.ID> = [],
        onAmbiguity: (FinanceTransaction, FinanceTransaction) -> Void = { _, _ in },
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [(hold: FinanceTransaction, posted: FinanceTransaction)] {
        enum MatchRank: Int, CaseIterable {
            case fingerprint, sameFieldsAndMCC, other
        }
        struct Edge {
            let hold: Int
            let posted: Int
            let rank: MatchRank
        }
        var edges: [Edge] = []
        for (h, hold) in holds.enumerated() {
            for (p, transaction) in posted.enumerated() {
                if p.isMultiple(of: 64) { try checkCancellation?() }
                guard matches(hold: hold, posted: transaction, exactOnly: exactOnly) else { continue }
                let exact = transaction.fingerprint.map { hold.fingerprint == "p" + $0 } ?? false
                // Порядковый номер среди одинаковых строк не учитывает MCC.
                // Банк может поменять соседей местами. После точных пар сверяем
                // все поля хешируемого ключа и явный MCC без номера повтора.
                let samePurchase = hold.fingerprint?.hasPrefix("ph:") == true
                    && transaction.fingerprint?.hasPrefix("h:") == true
                    && hold.bookedAt == transaction.bookedAt && hold.amount == transaction.amount
                    && hold.mcc != nil && hold.mcc == transaction.mcc
                let rank: MatchRank = exact ? .fingerprint : (samePurchase ? .sameFieldsAndMCC : .other)
                edges.append(Edge(hold: h, posted: p, rank: rank))
            }
        }
        var usedHolds = Set<Int>()
        var usedPosted = Set<Int>()
        var result: [(FinanceTransaction, FinanceTransaction)] = []
        for rank in MatchRank.allCases {
            try checkCancellation?()
            let available = edges.filter {
                $0.rank.rawValue <= rank.rawValue && !usedHolds.contains($0.hold) && !usedPosted.contains($0.posted)
            }
            var holdCounts = Array(repeating: 0, count: holds.count)
            var postedCounts = Array(repeating: 0, count: posted.count)
            for edge in available {
                holdCounts[edge.hold] += 1
                postedCounts[edge.posted] += 1
            }
            for (index, edge) in available.enumerated() {
                if index.isMultiple(of: 64) { try checkCancellation?() }
                if holdCounts[edge.hold] == 1, postedCounts[edge.posted] == 1 {
                    usedHolds.insert(edge.hold)
                    usedPosted.insert(edge.posted)
                    result.append((holds[edge.hold], posted[edge.posted]))
                } else if rank == .other {
                    onAmbiguity(holds[edge.hold], posted[edge.posted])
                }
            }
        }
        return result
    }
}
