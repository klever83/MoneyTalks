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
        /// Только проведение из полной выписки и живые холды выбранного счёта.
        /// Откладываем старый входящий холд без предложения менять историю.
        var review: [FinanceTransaction.ID: [FinanceTransaction]] = [:]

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
            posted.retainDecisionContext(from: hold)
        }
    }

    /// Общая проверка для холдов и обеих версий описания на стыке страниц.
    /// Сверяем также канал за пометкой комиссии, хотя сама комиссия не обучает правило.
    /// Для перевода и снятия наличных ключ обучения пуст. Если ключ уже вычислен,
    /// передаём именно результат MerchantNormalizer.key для исходного описания.
    static func isChannel(_ item: FinanceTransaction, key: String? = nil) -> Bool {
        isChannel(RuleMerchantDescription(item), key: key)
    }

    private static func isChannel(_ description: RuleMerchantDescription, key: String?) -> Bool {
        if case .channel = description.identity(for: .holdMatching, originalKey: key) { return true }
        return false
    }

    /// Общие реквизиты ограничивают круг возможных повторов. Совпадение
    /// двух пустых описаний или суммы покупки при разных MCC допускает
    /// проверку риска, но не даёт разрешения связать операции.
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
        // Ключ для правил удаляет номера магазинов. Для переноса личной заметки
        // оставляем их и игнорируем только регистр и пробелы между словами.
        func description(_ row: FinanceTransaction) -> String {
            row.merchantRaw.lowercased().filter { !$0.isWhitespace }
        }
        return description(hold) == description(posted)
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
        let exact = posted.fingerprint.map { !$0.isEmpty && hold.fingerprint == "p" + $0 } ?? false
        // На подтверждённом стыке листов соседний холд не относится к этой строке.
        let reconstructed = exactOnly.contains(hold.id) || exactOnly.contains(posted.id)
        if reconstructed && !exact { return .independent }
        let sameOriginal = hold.originalAmount != nil && posted.originalAmount != nil
        guard !hold.merchantRaw.allSatisfy(\.isWhitespace) else { return .review }
        if let a = hold.mcc, let b = posted.mcc, a != b {
            // Старый ключ на стыке страниц восстановлен только для совместимой
            // пары. Противоречащий MCC указывает на соседнюю строку повторов.
            if reconstructed { return .independent }
            // Отпечаток не включает MCC. Разные коды помогают отделить соседнюю
            // покупку только при разном времени, без совпавшей исходной суммы
            // и при наличии имени. Номер сам по себе продавца не определяет.
            if exact || sameOriginal || hold.bookedAt == posted.bookedAt { return .review }
            return RuleMerchantDescription(hold).hasHoldName ? .independent : .review
        }
        // Отпечаток учитывает номер повтора даже у канала или числового названия.
        if exact { return .exact }

        // Разные пробелы могут дать разные ключи при одинаковом описании выше.
        // У канала MCC 6010/6011 не позволяет отличить два платежа на одну сумму.
        let key = MerchantNormalizer.key(hold.merchantRaw)
        // Даже при одинаковом тексте у сохранённого проведения может быть
        // собственный снимок исходного канала. Переиспользуем только ключ.
        let postedKey = hold.merchantRaw == posted.merchantRaw ? key : nil
        let description = RuleMerchantDescription(hold)
        let holdChannel = isChannel(description, key: key)
        let postedChannel = isChannel(posted, key: postedKey)
        if holdChannel || postedChannel {
            // Два платежа одного канала часто равны. Изменение самого признака
            // канала или переоценка той же валютной суммы требуют сверки.
            return holdChannel != postedChannel || hold.amount != posted.amount ? .review : .independent
        }
        let words = hold.merchantRaw.lowercased().split(whereSeparator: \.isWhitespace)
        guard words == posted.merchantRaw.lowercased().split(whereSeparator: \.isWhitespace),
              OwnTransfers.matches(hold) == OwnTransfers.matches(posted) else { return .review }
        let named = description.hasHoldName
        let cash = CashWithdrawals.isCashOperation(hold)
        if cash != CashWithdrawals.isCashOperation(posted) {
            // У снятия с номером вместо имени банк иногда опускает MCC.
            // Сохраняем это соответствие лишь без переоценки, личных данных
            // и встречного кода покупки. Текст «ATM» сам по себе слабее MCC.
            guard !named, cash, hold.mcc != nil, posted.mcc == nil, hold.amount == posted.amount,
                  !hold.hasUserCategoryDecision, !posted.hasUserCategoryDecision,
                  hold.kind != .transfer, !hold.transferDeclined, hold.note.isEmpty else { return .review }
        }
        // Если совпали сумма и числовое описание, отсутствие названия
        // исключает автоматическую пару, но не исключает двойное списание.
        return named || cash ? .compatible : .review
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
    ///   - hasDeferredRows: дедупликация отложила строки до поиска пар.
    ///     Круг затронутых холдов неизвестен, поэтому разрешены только прямые
    ///     точные пары и запрещена отмена по давности. При полном наборе строк
    ///     спор внутри этого метода защищает от отмены только его участников.
    ///   - exactOnly: строки на стыках листов, которые нельзя связать с соседним холдом по близости дат.
    ///   - checkCancellation: прерывает сверку в обоих направлениях без частичного результата.
    public static func resolve(
        new: [FinanceTransaction],
        existing: [FinanceTransaction],
        statementFingerprints: Set<String>,
        period: DateInterval?,
        incomplete: Bool = false,
        hasDeferredRows: Bool = false,
        exactOnly: Set<FinanceTransaction.ID> = [],
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> Resolution {
        try resolve(
            new: new, existing: existing, statementFingerprints: statementFingerprints,
            period: period, incomplete: incomplete, hasDeferredRows: hasDeferredRows, exactOnly: exactOnly,
            evidence: nil, checkCancellation: checkCancellation
        )
    }

    /// Отпечаток остаётся даже после правки или удаления операции. Связь со
    /// второй строкой проверяем по тексту самой выписки до переноса решений.
    struct StatementEvidence {
        var repeated: [(row: ParsedRow, fingerprint: String)] = []
        var batches: [String: UUID]?
        /// Претенденты каждой строки, включая дубли после частичного выбора.
        var disputed: [String: Set<FinanceTransaction.ID>] = [:]
        var atBoundary: Set<String> = []
    }

    static func resolve(
        new: [FinanceTransaction], existing: [FinanceTransaction], statementFingerprints: Set<String>,
        period: DateInterval?, incomplete: Bool, hasDeferredRows: Bool, exactOnly: Set<FinanceTransaction.ID>,
        evidence: StatementEvidence?, checkCancellation: (() throws -> Void)?
    ) rethrows -> Resolution {
        var resolution = Resolution()
        // Одна выписка не показывает одну операцию дважды: холд, который она всё ещё показывает
        // в обработке, не проведён её же строками (соседняя поездка в метро на ту же сумму — другая операция).
        let inStatement = { (transaction: FinanceTransaction) in
            transaction.fingerprint.map(statementFingerprints.contains) ?? false
        }
        let holds = existing.filter { $0.isPending && $0.deletedAt == nil && !inStatement($0) }
        var posted: [FinanceTransaction] = []
        var unresolved = Set<FinanceTransaction.ID>()
        func deferPair(_ hold: FinanceTransaction, _ posting: FinanceTransaction) {
            unresolved.insert(hold.id)
            resolution.deferred.insert(posting.id)
            if !incomplete, hold.source == .imported, hold.transferPairID == nil {
                resolution.review[posting.id, default: []].append(hold)
            }
        }
        // Потеря строки делает неполной всю выписку. Спор на стыке листов
        // ограничивает только связанные холды. Иначе после ответа по одному
        // продавцу повтор автоматически проводил отложенный платёж другого.
        for item in new where !item.isPending {
            try checkCancellation?()
            guard let key = item.fingerprint, let candidates = evidence?.disputed[key] else {
                posted.append(item)
                continue
            }
            resolution.deferred.insert(item.id)
            for hold in holds where candidates.contains(hold.id) {
                try checkCancellation?()
                deferPair(hold, item)
            }
        }
        // Подтверждённая отдельная покупка уже попала в дубли. Она всё
        // ещё участвует в споре за тот же холд, даже если его второе
        // проведение точно совпало с отпечатком банковского канала.
        if let evidence, !evidence.disputed.isEmpty {
            for (_, key) in evidence.repeated {
                try checkCancellation?()
                guard let candidates = evidence.disputed[key] else { continue }
                for hold in holds where candidates.contains(hold.id) {
                    if let batch = hold.importBatchID, batch == evidence.batches?[key] { continue }
                    unresolved.insert(hold.id)
                }
            }
        }
        let selected = try pairs(
            holds, posted, exactOnly: exactOnly, incomplete: incomplete, directOnly: hasDeferredRows,
            disputed: unresolved, onReview: deferPair, checkCancellation: checkCancellation
        )
        let repeated = try repeatedPostings(
            evidence: evidence, holds: holds, existing: existing, inStatement: inStatement,
            checkCancellation: checkCancellation
        )
        func hasCompetitor(_ hold: FinanceTransaction, for incoming: FinanceTransaction? = nil) throws -> Bool {
            try repeated.contains { record in
                let posting = record.current
                try checkCancellation?()
                // Если банк уже показал холд и проведение рядом в одной
                // партии, это разные покупки, например две поездки на метро.
                if let batch = hold.importBatchID, batch == posting.importBatchID { return false }
                // Две старые строки на подтверждённом стыке уже
                // сопоставлены. Их прежнее название могло совпасть
                // с именем следующей покупки.
                if let incoming {
                    if record.restored { return false }
                    if exactOnly.contains(incoming.id),
                       let a = hold.mcc, let b = posting.mcc, a != b { return false }
                }
                if relation(hold: hold, posted: posting) != .independent { return true }
                // На неразрешённом стыке сверяли обе версии строки, включая
                // канал с той же суммой. После ответа «Отдельная операция»
                // они по-прежнему защищают соседний платёж и отложенный холд.
                guard let old = record.previous else { return false }
                return sameDetails(hold: hold, posted: posting) || sameDetails(hold: hold, posted: old)
            }
        }
        for (hold, transaction) in selected {
            if relation(hold: hold, posted: transaction, exactOnly: exactOnly) != .exact,
               try hasCompetitor(hold, for: transaction) {
                deferPair(hold, transaction)
            } else {
                resolution.replaced[transaction.id] = hold
            }
        }

        let replacedIDs = Set(resolution.replaced.values.map(\.id))
        if !incomplete, !hasDeferredRows, let period {
            let expired = holds.filter { hold in
                !replacedIDs.contains(hold.id) && !unresolved.contains(hold.id)
                    && period.contains(hold.bookedAt)
                    && period.end.timeIntervalSince(hold.bookedAt) >= expiry
            }
            resolution.cancelled = try expired.filter { hold in
                try checkCancellation?()
                return try !hasCompetitor(hold)
            }
        }

        // Выписка старше уже загруженной: её холды давно проведены и сохранены. Проведённая операция,
        // которую показывает эта же выписка, — не версия её холда, а другая операция.
        let savedPosted = existing.filter {
            !$0.isPending && $0.deletedAt == nil && $0.source == .imported && !inStatement($0)
        }
        let newHolds = new.filter(\.isPending)
        let prior = try pairs(
            newHolds, savedPosted, exactOnly: exactOnly, directOnly: hasDeferredRows,
            onReview: { hold, _ in resolution.deferred.insert(hold.id) },
            checkCancellation: checkCancellation
        )
        resolution.alreadyPosted = Set(prior.map(\.hold.id))
        return resolution
    }

    private struct RepeatedPosting {
        var current: FinanceTransaction
        var restored = false
        var previous: FinanceTransaction?
    }

    /// Сохранённая копия могла получить другое время, примечание или признак
    /// канала. Из неё нужен только номер партии, чтобы узнать две покупки,
    /// впервые показанные банком вместе. На повторе сравниваем исходные строки,
    /// включая ранее подтверждённое второе описание и мягко удалённый платёж.
    private static func repeatedPostings(
        evidence: StatementEvidence?, holds: [FinanceTransaction], existing: [FinanceTransaction],
        inStatement: (FinanceTransaction) -> Bool, checkCancellation: (() throws -> Void)?
    ) rethrows -> [RepeatedPosting] {
        guard let account = holds.first?.accountID else { return [] }
        guard let evidence else {
            return existing.compactMap {
                guard !$0.isPending, $0.deletedAt == nil, $0.source == .imported, inStatement($0) else { return nil }
                return RepeatedPosting(current: $0)
            }
        }
        var batches = evidence.batches ?? [:]
        if evidence.batches == nil {
            for item in existing where !item.isPending && item.source == .imported && inStatement(item) {
                if let key = item.fingerprint { batches[key] = item.importBatchID }
            }
        }
        var repeated: [RepeatedPosting] = []
        for (row, key) in evidence.repeated {
            try checkCancellation?()
            var candidate = row.holdCandidate(accountID: account, fingerprint: key)
            candidate.importBatchID = batches[key]
            var record = RepeatedPosting(current: candidate, restored: evidence.atBoundary.contains(key))
            if !record.restored, let name = row.previousPageDescription {
                candidate.merchantRaw = name
                candidate.bookedAt = row.previousPageDate ?? row.bookedAt
                record.previous = candidate
            }
            repeated.append(record)
        }
        return repeated
    }

    /// Сначала резервируем взаимно однозначные точные совпадения. Среди
    /// оставшихся допускаем только пару без конкурентов с обеих сторон.
    /// Близкая дата не разрешает спор. Пока пара не установлена, каждая
    /// возможная связь ограничивает импорт, в том числе в неполной выписке.
    static func pairs(
        _ holds: [FinanceTransaction], _ posted: [FinanceTransaction],
        exactOnly: Set<FinanceTransaction.ID> = [], incomplete: Bool = false, directOnly: Bool = false,
        disputed: Set<FinanceTransaction.ID> = [],
        onReview: (FinanceTransaction, FinanceTransaction) -> Void = { _, _ in },
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [(hold: FinanceTransaction, posted: FinanceTransaction)] {
        struct Edge {
            let hold: Int
            let posted: Int
            let relation: Relation
        }
        var edges: [Edge] = []
        for (h, hold) in holds.enumerated() {
            for (p, transaction) in posted.enumerated() {
                if p.isMultiple(of: 64) { try checkCancellation?() }
                let match = relation(hold: hold, posted: transaction, exactOnly: exactOnly)
                guard match != .independent else { continue }
                if incomplete {
                    onReview(hold, transaction)
                    continue
                }
                // В полной выписке спор о другой строке не отменяет прямую
                // пару. Восстановленный отпечаток такой гарантии не даёт.
                let direct = match == .exact && !exactOnly.contains(hold.id) && !exactOnly.contains(transaction.id)
                // Другой платёж не может занять холд, по которому уже ждём явного ответа.
                let manual = disputed.contains(hold.id) || (directOnly && !direct)
                edges.append(Edge(hold: h, posted: p, relation: manual ? .review : match))
            }
        }
        var usedHolds = Set<Int>()
        var usedPosted = Set<Int>()
        var result: [(FinanceTransaction, FinanceTransaction)] = []
        for exactPass in [true, false] {
            try checkCancellation?()
            let available = edges.filter {
                !usedHolds.contains($0.hold) && !usedPosted.contains($0.posted)
                    && (!exactPass || $0.relation == .exact)
            }
            let left = Dictionary(grouping: available, by: \.hold)
            let right = Dictionary(grouping: available, by: \.posted)
            for edge in available {
                let hold = holds[edge.hold]
                let posting = posted[edge.posted]
                if edge.relation.canReplace, left[edge.hold]?.count == 1, right[edge.posted]?.count == 1 {
                    usedHolds.insert(edge.hold)
                    usedPosted.insert(edge.posted)
                    result.append((hold, posting))
                } else if !exactPass {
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
