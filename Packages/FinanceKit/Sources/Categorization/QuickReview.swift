import Domain
import Foundation

/// Короткая анкета по расходам. Правило можно запомнить для магазина.
/// В банковском канале решение относится только к отмеченным операциям.
public enum QuickReview {
    /// Сколько вопросов за один заход: дольше минуты анкету не проходят.
    public static let defaultLimit = 5
    /// Срок отсрочки вопроса о магазине. На экране «Без категории» он остаётся.
    public static let snoozeInterval: TimeInterval = 30 * 24 * 3600

    // MARK: - Платежи через приложение банка

    /// Операции без категории, у которых вместо мерчанта канал платежа: у Приорбанка «MOBILE BANK».
    /// Один вопрос на канал может содержать несколько разных ответов.
    public struct ChannelGroup: Identifiable, Sendable {
        public let id: String
        /// Название для показа: как у самой свежей операции.
        public let title: String
        /// Операции, новые сверху.
        public let transactions: [FinanceTransaction]
        /// Полная разбивка по валютам, включая суммы вне диапазона одной операции.
        public let currencyTotals: [ReviewTotal]
        /// Все итоги в Money или пустой массив, если хотя бы один не помещается.
        public var totals: [Money] { currencyTotals.moneyTotals }

        /// Ограничивает ответ отмеченными строками. Пустой выбор нельзя сохранить.
        public func selecting(_ ids: Set<FinanceTransaction.ID>) -> Self? {
            let items = transactions.filter { ids.contains($0.id) }
            guard !items.isEmpty else { return nil }
            return Self(id: id, title: title, transactions: items, currencyTotals: QuickReview.totals(of: items))
        }
    }

    /// По одному вопросу на канал. Сначала каналы с большим числом платежей,
    /// при равенстве — со свежими платежами. Суммы разных валют не сравниваем.
    public static func channelGroups(_ transactions: [FinanceTransaction]) -> [ChannelGroup] {
        let pending = transactions
            .filter { isExpense($0) && UncategorizedReview.isPending($0) && !BankOperation.isSeparateFee($0) }
            .sorted {
                $0.bookedAt == $1.bookedAt ? $0.id.description < $1.id.description : $0.bookedAt > $1.bookedAt
            }
        var byKey: [String: [FinanceTransaction]] = [:]
        for item in pending {
            if let key = AlwaysRule.channelKey(for: item.merchantRaw) {
                byKey[key, default: []].append(item)
            }
        }
        return byKey
            .map { key, items in
                ChannelGroup(
                    id: key, title: items.first?.merchantNormalized ?? key,
                    transactions: items, currencyTotals: totals(of: items)
                )
            }
            .sorted { lhs, rhs in
                if lhs.transactions.count != rhs.transactions.count { return lhs.transactions.count > rhs.transactions.count }
                let left = lhs.transactions.first?.bookedAt ?? .distantPast
                let right = rhs.transactions.first?.bookedAt ?? .distantPast
                return left == right ? lhs.id < rhs.id : left > right
            }
    }

    /// Решение по одной отмеченной строке канала. Перевод другому человеку —
    /// расход в выбранной категории, исключаются из расходов только свои переводы.
    package enum ChannelAnswer: Equatable, Sendable {
        case ownTransfer
        case expense(FinanceCategory.ID)

        /// Меняет только переданную операцию. При проведении холда ответ
        /// сохраняется для этой же операции. Правило по каналу не создаётся.
        package func applying(to transaction: FinanceTransaction) -> FinanceTransaction {
            var result = transaction
            switch self {
            case .ownTransfer:
                result.confirmOwnTransfer()
            case .expense(let categoryID):
                result.categoryID = categoryID
                result.categoryLocked = true
            }
            return result
        }
    }

    /// Отмеченные переводы на свои счета уходят из доходов и расходов.
    /// Для холда выбор перейдёт только на сопоставленную проведённую операцию.
    public static func markAsTransfers(_ group: ChannelGroup) -> [FinanceTransaction] {
        group.transactions.map(ChannelAnswer.ownTransfer.applying)
    }

    /// «Это не перевод»: отменяет отметку перевода у операции без пары, например после ответа
    /// «Переводы на свои карты» в анкете. Тип снова по знаку суммы, категория снимается вместе
    /// с закреплением, чтобы операция вернулась в «Без категории» и её снова разложили правила.
    /// `nil`, если это не перевод или у перевода есть вторая сторона на другом своём счёте:
    /// такую пару отменяют вместе, а не по одной операции.
    /// Отказ на холде блокирует автоматическую отметку и при его проведении.
    public static func undoTransfer(_ transaction: FinanceTransaction) -> FinanceTransaction? {
        guard transaction.kind == .transfer, transaction.transferPairID == nil else { return nil }
        var transaction = transaction
        transaction.kind = transaction.amount.isNegative ? .expense : .income
        transaction.categoryID = nil
        transaction.categoryLocked = false
        // Решение пользователя: следующая раскладка не должна снова сделать её переводом.
        transaction.transferDeclined = true
        return transaction
    }

    /// «Другим людям» или «Оплата» закрепляет категорию за выбранными строками канала.
    /// Правила нет: следующие платежи через приложение могут быть за что угодно.
    public static func assign(_ group: ChannelGroup, to categoryID: FinanceCategory.ID) -> [FinanceTransaction] {
        group.transactions.map(ChannelAnswer.expense(categoryID).applying)
    }

    // MARK: - Подсказки

    /// Всё, что нужно подсказкам, собранное за один проход по операциям: на каждой карточке анкеты
    /// пересчитывать ключи мерчантов десятков тысяч операций слишком дорого.
    public struct SuggestionIndex: Sendable {
        package let sides: MerchantSides
        /// Операции по ключу и стороне мерчанта, без удалённых и переводов.
        let byMerchant: [UncategorizedReview.Group.ID: [FinanceTransaction]]
        /// Категории расходов по числу операций, самые частые первыми.
        let frequentExpense: [FinanceCategory.ID]
        /// Категории поступлений по числу операций, самые частые первыми.
        let frequentIncome: [FinanceCategory.ID]

        public init(_ transactions: [FinanceTransaction]) {
            let live = transactions.filter { $0.deletedAt == nil && $0.kind != .transfer }
            let sides = MerchantSides(live)
            self.sides = sides
            var grouped: [UncategorizedReview.Group.ID: [FinanceTransaction]] = [:]
            var expenses: [FinanceCategory.ID] = []
            var income: [FinanceCategory.ID] = []
            for item in live {
                guard let id = sides.groupID(for: item) else { continue }
                grouped[id, default: []].append(item)
                guard let category = item.categoryID else { continue }
                if case .merchant = id { expenses.append(category) } else { income.append(category) }
            }
            byMerchant = grouped
            frequentExpense = Self.frequent(expenses)
            frequentIncome = Self.frequent(income)
        }

        /// Категории по числу операций, самые частые первыми.
        private static func frequent(_ categories: [FinanceCategory.ID]) -> [FinanceCategory.ID] {
            Dictionary(grouping: categories) { $0 }
                .sorted { $0.value.count > $1.value.count }
                .map(\.key)
        }
    }

    /// Сначала предлагаем видимые ответы самых точных правил пользователя и категорию MCC.
    /// Оставшиеся места заполняем по истории мерчанта и частоте категорий той же стороны.
    public static func suggestions(
        for group: UncategorizedReview.Group,
        index: SuggestionIndex,
        categories: [FinanceCategory],
        rules: RuleCategorizer? = nil,
        limit: Int = 3
    ) -> [FinanceCategory.ID] {
        let side: FinanceCategory.Kind = group.isExpense ? .expense : .income
        let visible = FinanceCategory.visible(categories).filter { $0.kind == side && $0.deletedAt == nil }
        let allowed = Set(visible.map(\.id))
        var result: [FinanceCategory.ID] = []
        func add(_ id: FinanceCategory.ID?) {
            guard let id, allowed.contains(id), !result.contains(id), result.count < limit else { return }
            result.append(id)
        }

        let frequent = group.isExpense ? index.frequentExpense : index.frequentIncome
        guard let key = group.merchantKey else {
            frequent.forEach(add)
            return result
        }
        let sameMerchant = index.byMerchant[group.isExpense ? .merchant(key) : .income(key)] ?? []
        if let engine = rules, !engine.rules.isEmpty {
            // У покупок в группе могут быть разные счета. Ответ для одного счёта
            // не должен вытеснить спорные варианты другого.
            var disputed = Set<FinanceCategory.ID>()
            var disputedMCC = Set<FinanceCategory.ID>()
            var saved = Set<FinanceCategory.ID>()
            for item in group.transactions {
                guard let match = engine.leadingRules(for: item, side: side, visibleHints: allowed),
                      match.first.origin == .user else { continue }
                // Два общих ответа могут спорить и между собой, и с кодом банка.
                let bank = match.conflictingMCC.flatMap { allowed.contains($0) ? $0 : nil }
                if !match.alternatives.isEmpty || bank != nil {
                    disputed.insert(match.first.categoryID)
                    disputed.formUnion(match.alternatives)
                    if let bank { disputedMCC.insert(bank) }
                } else {
                    saved.insert(match.first.categoryID)
                }
            }
            // Порядок каталога не зависит от времени создания и UUID правил.
            for category in visible where disputed.contains(category.id) { add(category.id) }
            // Спорный MCC идёт сразу за ответами пользователя, до бесспорных правил других счетов.
            for category in visible where disputedMCC.contains(category.id) { add(category.id) }
            for category in visible where saved.contains(category.id) { add(category.id) }
        }
        if group.mcc != nil, let sample = group.transactions.first {
            add(BuiltInRules.byMCC.matchingRule(for: sample, side: side)?.categoryID)
        }
        // 1. Тот же мерчант уже разложен в другой операции.
        let known = Dictionary(grouping: sameMerchant.compactMap(\.categoryID)) { $0 }
        known.sorted { $0.value.count > $1.value.count }.forEach { add($0.key) }
        // 2. MCC из операции, где он есть.
        for transaction in sameMerchant where transaction.mcc != nil {
            add(BuiltInRules.byMCC.suggest(for: transaction)?.categoryID)
        }
        // 3. Частые категории пользователя. На первом импорте истории может ещё не быть.
        frequent.forEach(add)
        if group.isExpense {
            for key in ["groceries", "cafes", "transport"] { add(FinanceCategory.systemID(for: key)) }
            visible.forEach { add($0.id) }
        }
        return result
    }

    /// То же, что `suggestions(for:index:categories:limit:)`, с индексом по `transactions`.
    public static func suggestions(
        for group: UncategorizedReview.Group,
        transactions: [FinanceTransaction],
        categories: [FinanceCategory],
        limit: Int = 3
    ) -> [FinanceCategory.ID] {
        suggestions(for: group, index: SuggestionIndex(transactions), categories: categories, limit: limit)
    }

    private static func totals(of transactions: [FinanceTransaction]) -> [ReviewTotal] {
        ReviewTotal.grouped(transactions).sorted { $0.currency.code < $1.currency.code }
    }
}
