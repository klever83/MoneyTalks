import Domain
import Foundation

/// Анкета после импорта объединяет совместимые покупки продавца, крупные траты
/// показывает первыми. При конфликте для каждого счёта и MCC нужен свой ответ.
public enum QuickReview {
    /// Сколько вопросов за один заход: дольше минуты анкету не проходят.
    public static let defaultLimit = 5
    /// На сколько «Не знаю» убирает мерчанта из анкеты. На экране «Без категории» он остаётся.
    public static let snoozeInterval: TimeInterval = 30 * 24 * 3600

    /// Мерчанты для анкеты: только расходы (по ним считается Обзор), без отложенных «Не знаю»,
    /// сначала самые крупные по сумме.
    /// - Parameter snoozedUntil: ключ мерчанта → до какого момента не спрашивать.
    public static func queue(
        _ groups: [UncategorizedReview.Group],
        snoozedUntil: [String: Date] = [:],
        now: Date = .now,
        limit: Int = defaultLimit
    ) -> [UncategorizedReview.Group] {
        let candidates = groups.filter { group in
            guard group.isExpense, let key = group.snoozeKey else { return false }
            return (snoozedUntil[key] ?? .distantPast) <= now
        }
        return Array(candidates.sorted { magnitude($0) > magnitude($1) }.prefix(limit))
    }

    // MARK: - Платежи через приложение банка

    /// Платежи через один канал можно показать вместе. Выбор касается только
    /// отмеченных строк, поскольку получатели даже в одном банке могут различаться.
    public struct ChannelGroup: Identifiable, Sendable {
        public let id: String
        /// Название для показа: как у самой свежей операции.
        public let title: String
        /// Операции, новые сверху.
        public let transactions: [FinanceTransaction]
        public let totals: [Money]

        /// Ограничивает ответ отмеченными строками. Пустой выбор нельзя сохранить.
        public func selecting(_ ids: Set<FinanceTransaction.ID>) -> Self? {
            let items = transactions.filter { ids.contains($0.id) }
            guard !items.isEmpty else { return nil }
            return Self(id: id, title: title, transactions: items, totals: QuickReview.totals(of: items))
        }
    }

    /// Расходы без категории через канал платежа, по одному на канал, самые крупные первыми.
    /// Канал ищем в том же описании, что и при обучении. В группу передаём
    /// исходные операции, исключая отдельные комиссии за эти платежи.
    public static func channelGroups(_ transactions: [FinanceTransaction]) -> [ChannelGroup] {
        let pending = transactions
            .filter { UncategorizedReview.isPending($0) && $0.amount.isNegative }
            .sorted { $0.bookedAt > $1.bookedAt }
        var byKey: [String: [FinanceTransaction]] = [:]
        for item in pending {
            let description = RuleMerchantDescription(item)
            if !description.isSeparateFee, let key = AlwaysRule.channelKey(for: description.transaction.merchantRaw) {
                byKey[key, default: []].append(item)
            }
        }
        return byKey
            .map { key, items in
                ChannelGroup(id: key, title: items.first?.merchantNormalized ?? key, transactions: items, totals: totals(of: items))
            }
            .sorted { abs($0.totals.first?.minorUnits ?? 0) > abs($1.totals.first?.minorUnits ?? 0) }
    }

    /// «Это переводы на свои карты»: операции становятся переводами и уходят из доходов и расходов.
    public static func markAsTransfers(_ group: ChannelGroup) -> [FinanceTransaction] {
        group.transactions.map { transaction in
            var transaction = transaction
            transaction.kind = .transfer
            transaction.categoryID = nil
            // Пользователь сам назвал это переводом: прежний отказ больше не действует.
            transaction.transferDeclined = false
            return transaction
        }
    }

    /// «Это не перевод»: отменяет отметку перевода у операции без пары, например после ответа
    /// «Переводы на свои карты» в анкете. Тип снова по знаку суммы, категория снимается вместе
    /// с закреплением, чтобы операция вернулась в «Без категории» и её снова разложили правила.
    /// `nil`, если это не перевод или у перевода есть вторая сторона на другом своём счёте:
    /// такую пару отменяют вместе, а не по одной операции.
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

    /// «Это переводы другим людям» и т. п.: категория закрепляется за всеми операциями канала.
    /// Правила нет: следующие платежи через приложение могут быть за что угодно.
    public static func assign(_ group: ChannelGroup, to categoryID: FinanceCategory.ID) -> [FinanceTransaction] {
        group.transactions.map { transaction in
            var transaction = transaction
            transaction.categoryID = categoryID
            transaction.categoryLocked = true
            return transaction
        }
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

    // MARK: - Прогресс

    /// Доля расходов с категорией в основной валюте (той, в которой больше всего расходов).
    public struct Progress: Equatable, Sendable {
        /// От 0 до 1.
        public let categorizedShare: Double
        public let currency: Currency
    }

    /// Прогресс разбора по сумме списаний: переводы и поступления (в том числе возвраты) не считаются.
    /// `nil`, если расходов нет.
    public static func progress(_ transactions: [FinanceTransaction]) -> Progress? {
        let expenses = transactions.filter {
            $0.deletedAt == nil && $0.kind != .transfer && $0.amount.isNegative
        }
        guard let currency = Dictionary(grouping: expenses, by: \.amount.currency)
            .max(by: { $0.value.count < $1.value.count })?.key else { return nil }
        let inCurrency = expenses.filter { $0.amount.currency == currency }
        let total = inCurrency.reduce(Int64(0)) { $0 + abs($1.amount.minorUnits) }
        guard total > 0 else { return nil }
        let categorized = inCurrency.filter { $0.categoryID != nil }.reduce(Int64(0)) { $0 + abs($1.amount.minorUnits) }
        return Progress(categorizedShare: Double(categorized) / Double(total), currency: currency)
    }

    private static func totals(of transactions: [FinanceTransaction]) -> [Money] {
        Dictionary(grouping: transactions, by: \.amount.currency)
            .map { currency, items in
                Money(minorUnits: items.reduce(0) { $0 + $1.amount.minorUnits }, currency: currency)
            }
            .sorted { abs($0.minorUnits) > abs($1.minorUnits) }
    }

    private static func magnitude(_ group: UncategorizedReview.Group) -> Int64 {
        group.totals.first.map { abs($0.minorUnits) } ?? 0
    }
}
