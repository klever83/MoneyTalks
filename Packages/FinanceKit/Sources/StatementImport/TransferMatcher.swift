import Domain
import Foundation

/// Поиск переводов между своими счетами: списание с одного счёта и зачисление на другой.
/// Такие операции не доход и не расход, поэтому обе стороны получают `kind = .transfer`
/// и общий `transferPairID`, а аналитика их пропускает.
///
/// Пара — это списание и зачисление на ту же сумму в пределах окна по времени:
/// - между разными счетами: одна валюта и равные суммы, либо обмен валют, когда сумма
///   в валюте операции одной стороны равна сумме другой (`originalAmount`);
/// - внутри одного счёта (например, контракт и карта Приорбанка): равные суммы в тот же день
///   и общий номер документа в описании. Без номера это обычно покупка и её возврат, не перевод.
///
/// Совпадение суммы само по себе ничего не доказывает (заправка на 50 BYN и перевод от друга
/// на 50 BYN), поэтому обе стороны должны выглядеть как перевод: в описании есть «перевод»,
/// P2P, пополнение и т. п., а MCC, если банк его дал, не MCC покупки.
///
/// Неоднозначные случаи не склеиваются: если у операции две равноудалённые пары на разных счетах,
/// лучше оставить обе как есть, чем угадать неверно. Операции с категорией, выбранной
/// пользователем, удалённые и уже связанные не трогаются.
public enum TransferMatcher {
    public struct Pair: Hashable, Sendable {
        public var outgoing: FinanceTransaction.ID
        public var incoming: FinanceTransaction.ID
        /// Общий идентификатор пары: одинаковый при повторном поиске на любом устройстве.
        public var id: UUID

        public init(outgoing: FinanceTransaction.ID, incoming: FinanceTransaction.ID) {
            self.outgoing = outgoing
            self.incoming = incoming
            id = UUID(
                v5: "\(outgoing.rawValue.uuidString)|\(incoming.rawValue.uuidString)",
                namespace: TransferMatcher.namespace
            )
        }
    }

    static let namespace = UUID(uuidString: "6B1C2E8A-0F4D-4E7B-9C35-2A9D8E51F0C7")!

    /// Окно между сторонами перевода на разных счетах: банки отражают зачисление с задержкой.
    public static let defaultWindow: TimeInterval = 3 * 86_400
    /// Внутри одного счёта стороны перевода приходят одним днём.
    static let sameAccountWindow: TimeInterval = 86_400
    /// Разница во времени меньше этой считается одинаковой при проверке неоднозначности.
    static let tieTolerance: TimeInterval = 60

    /// Текстовые признаки зависят только от одной операции. Вычисляем их
    /// один раз, даже если на ту же сумму есть сотни встречных операций.
    private struct Candidate {
        let id: FinanceTransaction.ID
        let accountID: Account.ID
        let bookedAt: Date
        let amount: Money
        let originalAmount: Money?
        let own: Bool
        let wallet: Bool
        let currencyPurchase: Bool
        let documents: Set<String>

        init(_ value: FinanceTransaction) {
            id = value.id
            accountID = value.accountID
            bookedAt = value.bookedAt
            amount = value.amount
            originalAmount = value.originalAmount
            own = OwnTransfers.matches(value)
            wallet = mentionsWallet(value)
            currencyPurchase = isCurrencyPurchase(value)
            documents = references(value.merchantRaw)
        }
    }

    /// Вторая сторона может отстоять от строки выписки на три дня, а её конкурент
    /// ещё на три дня в том же направлении. Читаем оба окна при подготовке и записи.
    /// Запрос не включает верхнюю границу. Расстояние внутри каждой пары по-прежнему
    /// ограничивает `matches`, в том числе для двух строк одного счёта.
    package static func searchInterval(first: Date, last: Date) -> DateInterval {
        let reach = 2 * defaultWindow
        return DateInterval(start: first.addingTimeInterval(-reach), end: last.addingTimeInterval(reach + 1))
    }

    /// Пары переводов среди операций. Порядок операций не важен.
    /// - Parameter checkCancellation: прерывает поиск с ошибкой, не возвращая частичный набор пар.
    public static func pairs(
        in transactions: [FinanceTransaction], window: TimeInterval = defaultWindow,
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [Pair] {
        let candidates = try candidates(in: transactions, checkCancellation: checkCancellation)
        return try pairs(among: candidates, window: window, checkCancellation: checkCancellation)
    }

    /// Один и тот же отбор при планировании и при повторном чтении в транзакции.
    /// Исключаем только исходные операции. После изменения данных кандидат
    /// с прежним ID снова участвует в проверке конкурентов.
    static func candidates(
        in transactions: [FinanceTransaction], excluding excluded: Set<FinanceTransaction> = [],
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [FinanceTransaction] {
        try transactions.filter { transaction in
            try checkCancellation?()
            return transaction.deletedAt == nil
                // Холд связывается переводом, когда проведётся: иначе связь ушла бы вместе с ним.
                && !transaction.isPending
                && transaction.transferPairID == nil
                && !transaction.transferDeclined
                && !transaction.categoryLocked
                && (excluded.isEmpty || !excluded.contains(transaction))
                && (transaction.kind != .transfer || OwnTransfers.matches(transaction))
                && !transaction.amount.isZero
                && looksLikeTransfer(transaction)
        }
    }

    /// При повторной проверке на входе уже отобранные кандидаты в исходном порядке.
    static func pairs(
        among candidates: [FinanceTransaction], window: TimeInterval = defaultWindow,
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [Pair] {
        let debits = candidates.filter(\.amount.isNegative)
        guard !debits.isEmpty, debits.count != candidates.count else { return [] }
        let outgoing = try debits.map {
            try checkCancellation?()
            return Candidate($0)
        }
        let incoming = try candidates.filter { !$0.amount.isNegative }.map {
            try checkCancellation?()
            return Candidate($0)
        }

        struct Edge {
            var outgoing: Int
            var incoming: Int
            var distance: TimeInterval
        }
        var edges: [Edge] = []
        for (o, out) in outgoing.enumerated() {
            for (i, into) in incoming.enumerated() {
                if i.isMultiple(of: 1024) { try checkCancellation?() }
                let distance = abs(into.bookedAt.timeIntervalSince(out.bookedAt))
                if matches(out, into, distance: distance, window: window) {
                    edges.append(Edge(outgoing: o, incoming: i, distance: distance))
                }
            }
        }
        // Даже подтверждённая сумма обмена может повториться. Не выбираем одну из нескольких пар.
        try checkCancellation?()
        let outgoingCounts = edges.reduce(into: [Int: Int]()) { $0[$1.outgoing, default: 0] += 1 }
        let incomingCounts = edges.reduce(into: [Int: Int]()) { $0[$1.incoming, default: 0] += 1 }
        try checkCancellation?()
        var ambiguousOutgoing = Set<Int>()
        var ambiguousIncoming = Set<Int>()
        for edge in edges where outgoing[edge.outgoing].amount.currency != incoming[edge.incoming].amount.currency {
            if outgoingCounts[edge.outgoing] != 1 || incomingCounts[edge.incoming] != 1 {
                ambiguousOutgoing.insert(edge.outgoing)
                ambiguousIncoming.insert(edge.incoming)
            }
        }
        // Удаляем и конкурирующие одновалютные связи с теми же сторонами.
        edges.removeAll { ambiguousOutgoing.contains($0.outgoing) || ambiguousIncoming.contains($0.incoming) }
        // Общее зачисление или списание другому человеку не подтверждает собственный перевод.
        // В том числе учитываем их как конкурентов покупке валюты до этого фильтра.
        edges.removeAll { edge in
            let out = outgoing[edge.outgoing], into = incoming[edge.incoming]
            guard out.amount.currency == into.amount.currency, out.accountID != into.accountID,
                  out.own != into.own else { return false }
            // У кошелька Оплати и на карте разные названия операции, обе стороны указывают кошелёк.
            return !(out.wallet && into.wallet)
        }
        try checkCancellation?()
        edges.sort { $0.distance < $1.distance }
        try checkCancellation?()

        // Конкурент должен иметь общую сторону и другой встречный счёт.
        // Если счёт один, для этого направления индекс не требуется.
        var deposits = incoming.contains { $0.accountID != incoming[0].accountID }
            ? Array(repeating: Competition(), count: outgoing.count) : []
        var debitsByDeposit = outgoing.contains { $0.accountID != outgoing[0].accountID }
            ? Array(repeating: Competition(), count: incoming.count) : []
        if !deposits.isEmpty || !debitsByDeposit.isEmpty {
            for (index, edge) in edges.enumerated() {
                if index.isMultiple(of: 1024) { try checkCancellation?() }
                if !deposits.isEmpty { deposits[edge.outgoing].indices.append(index) }
                if !debitsByDeposit.isEmpty { debitsByDeposit[edge.incoming].indices.append(index) }
            }
        }
        var usedOutgoing = Set<Int>()
        var usedIncoming = Set<Int>()
        var result: [Pair] = []
        for (index, edge) in edges.enumerated() {
            if index.isMultiple(of: 64) { try checkCancellation?() }
            guard !usedOutgoing.contains(edge.outgoing), !usedIncoming.contains(edge.incoming) else { continue }
            // Ту же операцию с равным расстоянием до другого счёта не связываем.
            if !deposits.isEmpty, try deposits[edge.outgoing].hasCompetitor(
                account: incoming[edge.incoming].accountID, distance: edge.distance,
                checkCancellation: checkCancellation, option: { index in
                    let other = edges[index]
                    return (other.distance, incoming[other.incoming].accountID, usedIncoming.contains(other.incoming))
                }
            ) { continue }
            if !debitsByDeposit.isEmpty, try debitsByDeposit[edge.incoming].hasCompetitor(
                account: outgoing[edge.outgoing].accountID, distance: edge.distance,
                checkCancellation: checkCancellation, option: { index in
                    let other = edges[index]
                    return (other.distance, outgoing[other.outgoing].accountID, usedOutgoing.contains(other.outgoing))
                }
            ) { continue }
            usedOutgoing.insert(edge.outgoing)
            usedIncoming.insert(edge.incoming)
            result.append(Pair(outgoing: outgoing[edge.outgoing].id, incoming: incoming[edge.incoming].id))
        }
        return result
    }

    /// Встречные операции одной стороны в порядке возрастания расстояния по времени.
    /// При равных расстояниях сохраняется порядок исходной выписки.
    struct Competition {
        var indices: [Int] = []
        private var first = 0
        private var other = 0

        /// Вызовы идут в порядке `indices`. Занятая операция не освобождается,
        /// а левая граница допустимого интервала движется только вперёд.
        /// Между `first` и `other` остались операции одного счёта или уже занятые.
        /// Если первый доступный счёт сменился, его индекс достиг `other`.
        /// Поэтому каждый указатель проходит список не более одного раза.
        mutating func hasCompetitor(
            account: Account.ID, distance: TimeInterval, checkCancellation: (() throws -> Void)? = nil,
            option: (Int) -> (distance: TimeInterval, account: Account.ID, used: Bool)
        ) rethrows -> Bool {
            while first < indices.count {
                let item = option(indices[first])
                if !item.used && distance - item.distance < tieTolerance {
                    if item.account != account { return abs(item.distance - distance) < tieTolerance }
                    break
                }
                first += 1
                if first.isMultiple(of: 256) { try checkCancellation?() }
            }
            other = max(other, first + 1)
            while other < indices.count {
                let item = option(indices[other])
                // В следующем вызове правая граница может захватить эту строку.
                if item.distance - distance >= tieTolerance { return false }
                if !item.used && item.account != account { return true }
                other += 1
                if other.isMultiple(of: 256) { try checkCancellation?() }
            }
            return false
        }
    }

    /// Операции с отмеченными парами: обе стороны становятся переводом с общим `transferPairID`.
    public static func apply(_ pairs: [Pair], to transactions: [FinanceTransaction], now: Date = .now) -> [FinanceTransaction] {
        var pairByTransaction: [FinanceTransaction.ID: UUID] = [:]
        for pair in pairs {
            pairByTransaction[pair.outgoing] = pair.id
            pairByTransaction[pair.incoming] = pair.id
        }
        return transactions.map { transaction in
            guard let pairID = pairByTransaction[transaction.id] else { return transaction }
            var transfer = transaction
            transfer.kind = .transfer
            transfer.transferPairID = pairID
            transfer.categoryID = nil
            transfer.updatedAt = now
            return transfer
        }
    }

    /// Кандидаты до разметки переводов, уже без обеих сторон снятых связей.
    /// У сохранённых исключений запоминаем всю операцию. Правка или повторный
    /// импорт под тем же ID не должны скрыть нового конкурента при записи.
    /// При неизменном наборе кандидатов повторный поиск пар не нужен. При изменении соседних
    /// строк проверяем все связи тем же алгоритмом, включая конкуренцию между старыми
    /// операциями. Подменять показанную пару новой при записи нельзя.
    struct Snapshot: ImportTransferSnapshot {
        let interval: DateInterval
        let imported: [FinanceTransaction]
        let saved: [FinanceTransaction]
        let excludedSaved: Set<FinanceTransaction>
        let pairs: Set<Pair>
        let inserted: Set<FinanceTransaction>
        let links: Set<TransferLink>

        /// При записи подтверждаем все принятые пары. При пересчёте сначала
        /// проверяем исходные стороны, затем учитываем новые решения пользователя.
        /// Для снятой пары сверяем данные сторон. При проверке однозначности
        /// учитываем только оставшиеся предложения. При возврате скрытой связи
        /// проверяем её с прежними конкурентами на актуальной истории.
        func validateHistory(
            _ recent: [FinanceTransaction], newTransactions: [FinanceTransaction], check: ImportTransferCheck
        ) throws {
            let reserved: Set<FinanceTransaction.ID>
            let checkedPairs: Set<Pair>
            switch check {
            case .commit:
                reserved = []
                checkedPairs = pairs
            case let .replan(ids):
                guard excludedSaved.isEmpty || excludedSaved.isSubset(of: recent) else {
                    throw ImportCommitError.stalePreview
                }
                reserved = ids
                checkedPairs = pairs
            case let .resume(ids):
                reserved = []
                checkedPairs = pairs.filter { ids.contains($0.id) }
                guard checkedPairs.count == ids.count else { throw ImportCommitError.stalePreview }
            }
            guard !checkedPairs.isEmpty else { return }
            let candidates = try TransferMatcher.candidates(
                in: recent, excluding: excludedSaved, checkCancellation: Task.checkCancellation
            )
            let current = Set(candidates)
            let historyChanged = current != Set(saved)
            if historyChanged {
                let sides = Set(checkedPairs.flatMap { [$0.outgoing, $0.incoming] })
                guard saved.allSatisfy({ !sides.contains($0.id) || current.contains($0) }) else {
                    throw ImportCommitError.stalePreview
                }
            }
            // Следующий план подберёт пары с учётом всех местных правок. При
            // записи повторного плана нет, поэтому проверяем и поздние назначения.
            let available: [FinanceTransaction]
            if case .resume = check {
                guard historyChanged else { return }
                available = imported
            } else {
                if case .replan = check, !historyChanged { return }
                let locked = Set(newTransactions.lazy.filter(\.categoryLocked).map(\.id))
                available = imported.filter { !locked.contains($0.id) && !reserved.contains($0.id) }
            }
            guard historyChanged || available.count != imported.count else { return }
            let required = checkedPairs.filter { !reserved.contains($0.outgoing) && !reserved.contains($0.incoming) }
            guard !required.isEmpty else { return }
            let matches = try TransferMatcher.pairs(
                among: available + candidates.filter { !reserved.contains($0.id) }, checkCancellation: Task.checkCancellation
            )
            if required.isSubset(of: matches) { return }
            guard available.count != imported.count || !reserved.isEmpty else { throw ImportCommitError.stalePreview }

            // При одновременном изменении истории и решений сравниваем результаты
            // одного выбора на двух снимках. Сохраняем исходный порядок кандидатов.
            if historyChanged {
                let baseline = try TransferMatcher.pairs(
                    among: available + saved.filter { !reserved.contains($0.id) }, checkCancellation: Task.checkCancellation
                )
                let newIDs = Set(available.map(\.id))
                let expected = baseline.filter { newIDs.contains($0.outgoing) || newIDs.contains($0.incoming) }
                guard Set(expected).isSubset(of: matches) else { throw ImportCommitError.stalePreview }
            }
            // История не отменила решение, но ручная категория изменила подбор.
            // Новый план можно показать сразу, записывать его без согласия нельзя.
            if case .commit = check { throw ImportCommitError.transferReviewRequired }
        }
    }

    // MARK: - Правила

    private static func matches(
        _ out: Candidate,
        _ into: Candidate,
        distance: TimeInterval,
        window: TimeInterval
    ) -> Bool {
        if out.accountID == into.accountID {
            // Покупка валюты уходит на другой контракт: в том же счёте её сумма совпадает
            // с зарплатой того же дня, и это не пара (у Приорбанка «Поступление на контракт
            // клиента» с тем же номером договора — зарплата или проценты).
            return distance <= sameAccountWindow
                && !out.currencyPurchase
                && into.amount == out.amount.absolute
                && !out.documents.isDisjoint(with: into.documents)
        }
        guard distance <= window else { return false }
        if out.amount.currency == into.amount.currency {
            return !out.currencyPurchase && into.amount == out.amount.absolute
        }
        // «Поступление на контракт» может быть процентами или зарплатой.
        // Для обеих очередностей импорта нужна сопоставимая сумма, без противоречий.
        var confirmed = false
        if let original = out.originalAmount, original.currency == into.amount.currency {
            guard original.absolute == into.amount else { return false }
            confirmed = true
        }
        if let original = into.originalAmount, original.currency == out.amount.currency {
            guard original.absolute == out.amount.absolute else { return false }
            confirmed = true
        }
        return confirmed
    }

    private static func mentionsWallet(_ transaction: FinanceTransaction) -> Bool {
        let words = transaction.merchantRaw.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split { !$0.isLetter }
        return words.contains { ["кошелек", "кошелька", "кошельку", "кошельком"].contains($0) }
    }

    /// Списание на покупку валюты: «Payment From Client Contract» (контракт) и «Перевод с продажей
    /// валюты по списку ПДПП между счетами клиента» (выписка по счёту) — одна и та же операция.
    static func isCurrencyPurchase(_ transaction: FinanceTransaction) -> Bool {
        let text = transaction.merchantRaw.lowercased()
        return transaction.amount.isNegative
            && (text.contains("payment from client contract") || (text.contains("продажей валюты") && text.contains("между счетами клиента")))
    }

    /// MCC, с которыми операция может быть переводом: денежные переводы, финансовые учреждения,
    /// пополнение и выдача средств. Остальные MCC — покупки.
    static let transferMCC: Set<Int> = [4829, 6010, 6011, 6012, 6051, 6538, 6540]

    /// MCC подходит, это не комиссия, и в описании есть признак перевода (`TransferWords`).
    static func looksLikeTransfer(_ transaction: FinanceTransaction) -> Bool {
        if let mcc = transaction.mcc, !transferMCC.contains(mcc) { return false }
        if CashWithdrawals.isFee(transaction.merchantRaw) { return false }
        return TransferWords.appear(in: transaction.merchantRaw)
    }

    /// Номера документов в описании: от шести цифр, можно через дефис (`000000-00000-000001`).
    static func references(_ text: String) -> Set<String> {
        Set(text.matches(of: /\d[\d-]{4,}\d/).compactMap { match in
            let token = String(match.output)
            return token.filter(\.isNumber).count >= 6 ? token : nil
        })
    }
}
