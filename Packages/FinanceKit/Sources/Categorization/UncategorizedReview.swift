import Domain

/// Разбор операций без категории: группы по мерчанту, чтобы раскладывать их по одной группе за касание.
public enum UncategorizedReview {
    /// Набор операций для одного ответа. Совпадения названия недостаточно:
    /// учитываем сторону, надёжность ключа и спорные сочетания счёта с MCC.
    public struct Group: Identifiable, Sendable {
        public enum ID: Hashable, Sendable {
            /// Совместимые операции одного мерчанта, покупки вместе с возвратами.
            case merchant(String)
            /// Поступления от той же организации разбираются отдельно.
            case income(String)
            /// Спорный ответ ограничен одним счётом и кодом. Другие группы
            /// с таким названием могут требовать совершенно другой категории.
            case choice(String, FinanceCategory.Kind, CategoryRule.Context)
            /// Операция без мерчанта в описании: переводы, ЕРИП, платежи из приложения банка.
            /// За что она, по выписке не видно, поэтому разбирается отдельно.
            case single(FinanceTransaction.ID)
        }

        public let id: ID
        /// Название для показа: как у самой свежей операции группы.
        public let title: String
        /// Операции группы, новые сверху.
        public let transactions: [FinanceTransaction]
        /// Покупки вне группы, по которым распознаны возвраты. Нужны только для сверки.
        package let supportingPurchases: [FinanceTransaction]
        /// Суммы по валютам, сначала самая большая по модулю.
        public let totals: [Money]
        public let isExpense: Bool
        /// Основание для ручного выбора и варианты, включая категорию по MCC.
        public let conflict: MerchantConflict?

        package var merchantKey: String? {
            switch id {
            case .merchant(let key), .income(let key), .choice(let key, _, _): key
            case .single: nil
            }
        }

        public var canCreateRule: Bool { merchantKey != nil }

        /// «Не знаю» для одного спорного счёта не откладывает вопрос по другому.
        package var snoozeKey: String? {
            if case .choice(let key, _, let context) = id {
                return "\(key)/\(context.accountID)/\(context.mcc.map(String.init) ?? "-")"
            }
            return merchantKey
        }
    }

    /// Результат разбора группы: правило «всегда так», если его просили, и операции с новой категорией.
    public struct Assignment: Sendable {
        public let rule: CategoryRule?
        public let updated: [FinanceTransaction]
    }

    /// Операция ждёт категорию: без категории, не переводы, категорию не убирали вручную.
    public static func isPending(_ transaction: FinanceTransaction) -> Bool {
        RuleBasedTransactionCategorizer.needsCategory(transaction)
    }

    /// Совместимые операции разбираются вместе. При конфликте изолируем каждый
    /// счёт и MCC. Ненадёжные названия остаются разовыми операциями без обучения.
    /// У платёжных каналов и отдельных комиссий нет имени продавца для проверки.
    public static func groups(
        _ transactions: [FinanceTransaction], rules: [CategoryRule] = [],
        index: QuickReview.SuggestionIndex? = nil
    ) -> [Group] {
        let index = index ?? QuickReview.SuggestionIndex(transactions)
        let sides = index.sides
        let engine = RuleCategorizer(rules: rules, history: index.history)
        let pending = transactions.filter(isPending).sorted { $0.bookedAt > $1.bookedAt }
        var order: [Group.ID] = []
        var buckets: [Group.ID: [FinanceTransaction]] = [:]
        var conflicts: [Group.ID: MerchantConflict] = [:]
        for transaction in pending {
            var id = sides.groupID(for: transaction) ?? .single(transaction.id)
            if let side = sides.side(of: transaction) {
                let conflict: MerchantConflict?
                if case .choose(let choice) = engine.decision(for: transaction, side: side) {
                    conflict = choice
                } else {
                    conflict = index.conflicts[id]
                }
                if let conflict, let key = AlwaysRule.merchantKey(for: transaction) {
                    id = .choice(key, side, CategoryRule.Context(transaction))
                    conflicts[id] = conflict
                } else if case .single = id {
                    let description = RuleMerchantDescription(transaction)
                    let key = description.transaction.ruleMerchantKey
                    if !description.isSeparateFee, !key.isEmpty,
                       !RuleMerchantKey.isChannel(key, raw: description.transaction.merchantRaw) {
                        conflicts[id] = MerchantConflict(.weakKey, [])
                    }
                }
            }
            if buckets[id] == nil { order.append(id) }
            buckets[id, default: []].append(transaction)
        }
        let groups = order.map { id in
            let items = buckets[id] ?? []
            let isExpense: Bool = switch id {
            case .merchant: true
            case .income: false
            case .choice(_, let side, _): side == .expense
            case .single: items.first?.amount.isNegative ?? true
            }
            return Group(
                id: id,
                title: items.first?.merchantNormalized ?? "",
                transactions: items,
                supportingPurchases: sides.supportingPurchases(for: items),
                totals: totals(of: items),
                isExpense: isExpense,
                conflict: conflicts[id]
            )
        }
        let merchants = groups.filter(\.canCreateRule).sorted { lhs, rhs in
            if lhs.transactions.count != rhs.transactions.count {
                return lhs.transactions.count > rhs.transactions.count
            }
            return magnitude(lhs) > magnitude(rhs)
        }
        return merchants + groups.filter { !$0.canCreateRule }
    }

    /// С правилом выбор касается только этой стороны мерчанта. Без него
    /// закрепляем категорию за показанными операциями как ручной выбор.
    public static func assign(
        _ group: Group,
        to categoryID: FinanceCategory.ID,
        always: Bool,
        rules: [CategoryRule]
    ) -> Assignment {
        let rule = always && group.canCreateRule ? AlwaysRule.make(
            for: group.transactions, side: group.isExpense ? .expense : .income,
            categoryID: categoryID, existing: rules
        ) : nil
        let updated = group.transactions.map { transaction in
            if let rule, !transaction.amount.isZero {
                return transaction.applying(rule.evidence(userConfirmed: true))
            }
            var transaction = transaction
            transaction.categoryID = categoryID
            transaction.categoryLocked = true
            return transaction
        }
        return Assignment(rule: rule, updated: updated)
    }

    private static func totals(of transactions: [FinanceTransaction]) -> [Money] {
        Dictionary(grouping: transactions, by: \.amount.currency)
            .map { currency, items in
                Money(minorUnits: items.reduce(0) { $0 + $1.amount.minorUnits }, currency: currency)
            }
            .sorted { abs($0.minorUnits) > abs($1.minorUnits) }
    }

    private static func magnitude(_ group: Group) -> Int64 {
        group.totals.first.map { abs($0.minorUnits) } ?? 0
    }
}
