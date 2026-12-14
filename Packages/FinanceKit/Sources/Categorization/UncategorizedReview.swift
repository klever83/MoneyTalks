import Domain

/// Разбор операций без категории: группы по мерчанту, чтобы раскладывать их по одной группе за касание.
public enum UncategorizedReview {
    public struct Group: Identifiable, Sendable {
        public enum ID: Hashable, Sendable {
            /// Операции одного мерчанта (ключ `MerchantNormalizer.key`), покупки вместе с возвратами.
            case merchant(String)
            /// Поступления от той же организации разбираются отдельно.
            case income(String)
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

        package var merchantKey: String? {
            switch id {
            case .merchant(let key), .income(let key): key
            case .single: nil
            }
        }

        public var canCreateRule: Bool { merchantKey != nil }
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

    /// Группы операций без категории: сначала мерчанты с наибольшим числом операций,
    /// потом операции без мерчанта, новые сверху.
    public static func groups(_ transactions: [FinanceTransaction]) -> [Group] {
        let sides = MerchantSides(transactions)
        let pending = transactions.filter(isPending).sorted { $0.bookedAt > $1.bookedAt }
        var order: [Group.ID] = []
        var buckets: [Group.ID: [FinanceTransaction]] = [:]
        for transaction in pending {
            let id = sides.groupID(for: transaction) ?? .single(transaction.id)
            if buckets[id] == nil { order.append(id) }
            buckets[id, default: []].append(transaction)
        }
        let groups = order.map { id in
            let items = buckets[id] ?? []
            let isExpense: Bool = switch id {
            case .merchant: true
            case .income: false
            case .single: items.first?.amount.isNegative ?? true
            }
            return Group(
                id: id,
                title: items.first?.merchantNormalized ?? "",
                transactions: items,
                supportingPurchases: sides.supportingPurchases(for: items),
                totals: totals(of: items),
                isExpense: isExpense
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
        let rule = always ? group.merchantKey.flatMap {
            AlwaysRule.make(key: $0, side: group.isExpense ? .expense : .income, categoryID: categoryID, existing: rules)
        } : nil
        let updated = group.transactions.map { transaction in
            if let rule, !transaction.amount.isZero {
                return transaction.applying(CategoryEvidence(
                    categoryID: categoryID, reason: .user, ruleID: rule.id, rulesVersion: nil
                ))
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
