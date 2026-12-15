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
        /// Новые строки для сверки. Они не влияют на остаток и не получают
        /// отметку дубля, чтобы следующая выписка могла уточнить соответствие.
        package var deferred: Set<FinanceTransaction.ID> = []

        /// Переносит решения только на сопоставленное проведение. У холда перевод
        /// без пары и отказ от него всегда явные. Ответ анкеты остаётся со своим
        /// снимком даже после удаления правила. Автоназначения проверятся заново
        /// с учётом MCC проведения. Исходные описание и код ограничивают
        /// перенос под именем холда, даже если проведение сменило границы слов.
        /// Собственный ответ и заметка проведения имеют приоритет.
        func applyDecisions(to posted: inout FinanceTransaction) {
            guard let hold = replaced[posted.id] else { return }
            posted.retainChannel(from: hold)
            guard !posted.hasUserCategoryDecision, posted.kind != .transfer, posted.transferPairID == nil else { return }
            if posted.note.isEmpty { posted.note = hold.note }
            posted.transferDeclined = posted.transferDeclined || hold.transferDeclined
            if hold.kind == .transfer, hold.transferPairID == nil, !posted.transferDeclined {
                posted.confirmOwnTransfer()
            } else if hold.categoryLocked {
                posted.categoryID = hold.categoryID
                posted.categoryLocked = true
            } else if let evidence = hold.categoryEvidence, evidence.userConfirmed == true {
                posted = posted.applying(evidence)
            }
            if hold.hasUserCategoryDecision {
                posted.retainHoldMCC(hold.mcc, merchantRaw: hold.merchantRaw)
            }
        }
    }

    /// Общая проверка для холдов и обеих версий описания на стыке страниц.
    /// Сверяем также канал за пометкой комиссии, хотя сама комиссия не обучает правило.
    /// Для перевода и снятия наличных ключ обучения пуст. Если ключ уже вычислен,
    /// передаём именно результат MerchantNormalizer.key для исходного описания.
    static func isChannel(_ item: FinanceTransaction, key: String? = nil) -> Bool {
        if case .channel = RuleMerchantDescription(item).identity(for: .holdMatching, originalKey: key) { return true }
        return false
    }

    /// Общие реквизиты ограничивают круг кандидатов. У канала этих данных
    /// недостаточно даже для отсрочки соседнего платежа на ту же сумму.
    static func sameDetails(hold: FinanceTransaction, posted: FinanceTransaction) -> Bool {
        guard hold.accountID == posted.accountID,
              hold.amount.isNegative == posted.amount.isNegative
        else { return false }
        let offset = posted.bookedAt.timeIntervalSince(hold.bookedAt)
        guard offset >= -86_400, offset <= window else { return false }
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

    /// Сходство без права автоматической замены остаётся поводом для сверки.
    /// Независимые платежи не участвуют ни в подборе пар, ни в отсрочке.
    enum Relation {
        case independent, review, compatible, exact

        var canReplace: Bool { self == .exact || self == .compatible }
    }

    /// Проверка автоматической пары для сверки разных версий строки на стыке страниц.
    static func matches(
        hold: FinanceTransaction, posted: FinanceTransaction, exactOnly: Set<FinanceTransaction.ID> = []
    ) -> Bool {
        relation(hold: hold, posted: posted, exactOnly: exactOnly).canReplace
    }

    /// Старое описание страницы тоже может указать на возможное повторное
    /// списание. Для автоматической пары и для предупреждения нужны разные ответы.
    static func relation(
        hold: FinanceTransaction, posted: FinanceTransaction, exactOnly: Set<FinanceTransaction.ID> = []
    ) -> Relation {
        guard sameDetails(hold: hold, posted: posted) else { return .independent }
        // Отпечаток учитывает номер повтора даже у канала или числового названия.
        if let fingerprint = posted.fingerprint, !fingerprint.isEmpty, hold.fingerprint == "p" + fingerprint {
            return .exact
        }
        // Для прежнего описания на стыке листов соседний холд не подходит
        // ни для замены, ни для отсрочки проведения в неполной выписке.
        guard !exactOnly.contains(hold.id), !exactOnly.contains(posted.id) else { return .independent }

        // Разные пробелы могут дать разные ключи при одинаковом описании выше.
        // У канала MCC 6010/6011 не позволяет отличить два платежа на одну сумму.
        let key = MerchantNormalizer.key(hold.merchantRaw)
        // Даже при одинаковом тексте у сохранённого проведения может быть
        // собственный снимок исходного канала. Переиспользуем только ключ.
        let postedKey = hold.merchantRaw == posted.merchantRaw ? key : nil
        let holdChannel = isChannel(hold, key: key)
        let postedChannel = isChannel(posted, key: postedKey)
        if holdChannel || postedChannel {
            // Два платежа одного канала часто равны. Изменение самого признака
            // канала или переоценка той же валютной суммы требуют сверки.
            return holdChannel != postedChannel || hold.amount != posted.amount ? .review : .independent
        }
        let protectsDecision = hold.hasUserCategoryDecision || posted.hasUserCategoryDecision
            || hold.kind == .transfer || hold.transferDeclined || !hold.note.isEmpty
        if protectsDecision || !key.isEmpty {
            let words = hold.merchantRaw.lowercased().split(whereSeparator: \.isWhitespace)
            guard words == posted.merchantRaw.lowercased().split(whereSeparator: \.isWhitespace),
                  CashWithdrawals.isCashOperation(hold) == CashWithdrawals.isCashOperation(posted),
                  OwnTransfers.matches(hold) == OwnTransfers.matches(posted) else { return .review }
        }
        return !key.isEmpty || CashWithdrawals.isCashOperation(hold) ? .compatible : .independent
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
        var unresolved = Set<FinanceTransaction.ID>()
        let selected = try pairs(
            holds, posted, exactOnly: exactOnly, incomplete: incomplete,
            onReview: { hold, posting in
                unresolved.insert(hold.id)
                resolution.deferred.insert(posting.id)
            }, checkCancellation: checkCancellation
        )
        for (hold, transaction) in selected { resolution.replaced[transaction.id] = hold }

        let replacedIDs = Set(resolution.replaced.values.map(\.id))
        if !incomplete, let period {
            resolution.cancelled = holds.filter { hold in
                !replacedIDs.contains(hold.id) && !unresolved.contains(hold.id)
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
            onReview: { hold, _ in resolution.deferred.insert(hold.id) },
            checkCancellation: checkCancellation
        )
        resolution.alreadyPosted = Set(prior.map(\.hold.id))
        return resolution
    }

    /// Точное совпадение отпечатков (без признака холда) учитывает кратность
    /// одинаковых покупок. Затем берём ближайшие по времени пары. При равном
    /// расстоянии не переносим данные на произвольно выбранную строку.
    /// Уже занятый точной парой холд не задерживает другие покупки той же суммы.
    /// При пропусках в документе даже точное проведение откладываем до сверки.
    /// Отмену проверяем и для неподходящих кандидатов, пока список пар ещё пуст.
    static func pairs(
        _ holds: [FinanceTransaction], _ posted: [FinanceTransaction],
        exactOnly: Set<FinanceTransaction.ID> = [], incomplete: Bool = false,
        onReview: (FinanceTransaction, FinanceTransaction) -> Void = { _, _ in },
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [(hold: FinanceTransaction, posted: FinanceTransaction)] {
        struct Edge {
            var hold: Int
            var posted: Int
            var distance: TimeInterval
            var relation: Relation
        }
        var edges: [Edge] = []
        for (h, hold) in holds.enumerated() {
            for (p, transaction) in posted.enumerated() {
                if p.isMultiple(of: 64) { try checkCancellation?() }
                let match = relation(hold: hold, posted: transaction, exactOnly: exactOnly)
                guard match != .independent else { continue }
                let distance = match == .exact ? -1 : abs(transaction.bookedAt.timeIntervalSince(hold.bookedAt))
                edges.append(Edge(hold: h, posted: p, distance: distance, relation: match))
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
                let hold = holds[edge.hold]
                let posting = posted[edge.posted]
                if !incomplete, edge.relation.canReplace,
                   left[edge.hold]?.count == 1, right[edge.posted]?.count == 1 {
                    result.append((hold, posting))
                } else {
                    onReview(hold, posting)
                }
            }
        }
        return result
    }
}

extension ParsedRow {
    /// Кандидат для сверки до создания операции. Описание, знак и MCC берём
    /// из той же версии строки. Без отпечатка нельзя подтвердить платёж канала.
    func holdCandidate(accountID: Account.ID, fingerprint: String? = nil) -> FinanceTransaction {
        FinanceTransaction(
            accountID: accountID, bookedAt: bookedAt, amount: amount, originalAmount: originalAmount,
            merchantRaw: description, mcc: mcc, source: .imported, fingerprint: fingerprint, isPending: isPending
        )
    }
}
