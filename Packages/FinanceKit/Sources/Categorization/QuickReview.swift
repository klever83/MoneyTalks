import Domain
import Foundation

/// Анкета объединяет совместимые покупки продавца. При конфликте для каждого
/// счёта и MCC нужен свой ответ. В канале выбор относится только к отмеченным строкам.
public enum QuickReview {
    /// Сколько вопросов за один заход: дольше минуты анкету не проходят.
    public static let defaultLimit = 5
    /// Срок пропуска магазина или спорной группы по кнопке «Не знаю».
    /// В списке «Без категории» операции остаются доступны.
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
    /// Канал ищем в том же описании, что и при обучении. В группу передаём
    /// исходные операции, исключая отдельные комиссии за эти платежи.
    public static func channelGroups(_ transactions: [FinanceTransaction]) -> [ChannelGroup] {
        let pending = transactions
            .filter { isExpense($0) && UncategorizedReview.isPending($0) }
            .sorted {
                $0.bookedAt == $1.bookedAt ? $0.id.description < $1.id.description : $0.bookedAt > $1.bookedAt
            }
        var byKey: [String: [FinanceTransaction]] = [:]
        for item in pending {
            let description = RuleMerchantDescription(item)
            if !description.isSeparateFee, let key = AlwaysRule.channelKey(for: description.transaction.merchantRaw) {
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
        let history: MerchantHistory
        let conflicts: [UncategorizedReview.Group.ID: MerchantConflict]
        /// Операции по ключу и стороне мерчанта, без удалённых и переводов.
        let byMerchant: [UncategorizedReview.Group.ID: [FinanceTransaction]]
        /// Категории расходов по числу операций, самые частые первыми.
        let frequentExpense: [FinanceCategory.ID]
        /// Категории поступлений по числу операций, самые частые первыми.
        let frequentIncome: [FinanceCategory.ID]

        /// Учитываем разные категории и MCC до разбиения вопросов по счетам.
        /// Одна подсказка из другого банка не превращается в конфликт или правило.
        /// Типы уже назначенных категорий нужны для возвратов без пометки банка.
        public init(
            _ transactions: [FinanceTransaction], categoryKinds: [FinanceCategory.ID: FinanceCategory.Kind] = [:]
        ) {
            let live = transactions.filter { $0.deletedAt == nil && $0.kind != .transfer }
            let sides = MerchantSides(live)
            self.sides = sides
            var grouped: [UncategorizedReview.Group.ID: [FinanceTransaction]] = [:]
            var expenses: [FinanceCategory.ID] = []
            var income: [FinanceCategory.ID] = []
            var history = MerchantHistory()
            var signals: [UncategorizedReview.Group.ID: Set<FinanceCategory.ID>] = [:]
            var unknownCodes: [UncategorizedReview.Group.ID: Int] = [:]
            for item in live {
                guard let side = sides.historySide(of: item, categoryKinds: categoryKinds),
                      let key = RuleMerchantKey(item) else { continue }
                let id: UncategorizedReview.Group.ID = side == .expense ? .merchant(key.current) : .income(key.current)
                grouped[id, default: []].append(item)
                if let code = item.mcc {
                    if let byCode = BuiltInRules.category(forMCC: code) {
                        signals[id, default: []].insert(byCode)
                    } else {
                        unknownCodes[id] = code
                    }
                }
                guard let category = item.categoryID else { continue }
                history.record(item, key: key, side: side)
                signals[id, default: []].insert(category)
                if side == .expense { expenses.append(category) } else { income.append(category) }
            }
            self.history = history
            var conflicts = signals.compactMapValues { values in
                values.count > 1 ? MerchantConflict(.categories, values.sorted { $0.rawValue < $1.rawValue }) : nil
            }
            // Единый ответ подтвердил бы сразу все коды группы. Неизвестный MCC
            // совместим лишь с самим собой, в том числе при наличии строк без кода.
            for (id, code) in unknownCodes where conflicts[id] == nil {
                if grouped[id]?.contains(where: { $0.mcc != code }) == true {
                    conflicts[id] = MerchantConflict(.mcc, [])
                }
            }
            self.conflicts = conflicts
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

    /// Варианты ответа для мерчанта, лучшие первыми, не больше `limit`:
    /// 1. категория, которую тот же мерчант уже получил в другой операции (например, по MCC в выписке
    ///    другого банка, где код есть);
    /// 2. категория по MCC, если он есть у какой-то операции мерчанта;
    /// 3. самые частые категории пользователя того же типа.
    /// - Parameter categories: категории, которые можно предлагать (видимые, нужного типа).
    public static func suggestions(
        for group: UncategorizedReview.Group,
        index: SuggestionIndex,
        categories: [FinanceCategory],
        limit: Int = 3
    ) -> [FinanceCategory.ID] {
        let allowed = Set(categories.map(\.id))
        var result: [FinanceCategory.ID] = []
        func add(_ id: FinanceCategory.ID?) {
            guard let id, allowed.contains(id), !result.contains(id), result.count < limit else { return }
            result.append(id)
        }

        let frequent = group.isExpense ? index.frequentExpense : index.frequentIncome
        guard group.canCreateRule else {
            frequent.forEach(add)
            return result
        }
        guard let key = group.merchantKey else { return result }
        let sameMerchant = index.byMerchant[group.isExpense ? .merchant(key) : .income(key)] ?? []
        // При явном конфликте показываем обе стороны, даже если исходная выписка уже удалена.
        if group.conflict?.reason == .mcc || group.conflict?.reason == .keyVersion {
            group.conflict?.categories.forEach(add)
        }
        // 1. Тот же мерчант уже разложен в другой операции.
        let known = Dictionary(grouping: sameMerchant.compactMap(\.categoryID)) { $0 }
        known.sorted {
            $0.value.count == $1.value.count ? $0.key.rawValue < $1.key.rawValue : $0.value.count > $1.value.count
        }.forEach { add($0.key) }
        group.conflict?.categories.forEach(add)
        // 2. MCC из операции, где он есть.
        for transaction in sameMerchant {
            add(transaction.mcc.flatMap(BuiltInRules.category(forMCC:)))
        }
        // 3. Частые категории пользователя. На первом импорте истории может ещё не быть.
        frequent.forEach(add)
        if group.isExpense {
            for key in ["groceries", "cafes", "transport"] { add(FinanceCategory.systemID(for: key)) }
            // Базовые категории могли скрыть. Список для выбора уже отфильтрован экраном.
            categories.filter { $0.kind == .expense }.forEach { add($0.id) }
        }
        return result
    }

    /// Для разового запроса используем типы переданных категорий. Когда доступен
    /// полный каталог, включая скрытые категории, лучше передать готовый индекс.
    public static func suggestions(
        for group: UncategorizedReview.Group,
        transactions: [FinanceTransaction],
        categories: [FinanceCategory],
        limit: Int = 3
    ) -> [FinanceCategory.ID] {
        let kinds = Dictionary(categories.map { ($0.id, $0.kind) }, uniquingKeysWith: { first, _ in first })
        let index = SuggestionIndex(transactions, categoryKinds: kinds)
        return suggestions(for: group, index: index, categories: categories, limit: limit)
    }

    private static func totals(of transactions: [FinanceTransaction]) -> [ReviewTotal] {
        ReviewTotal.grouped(transactions).sorted { $0.currency.code < $1.currency.code }
    }
}
