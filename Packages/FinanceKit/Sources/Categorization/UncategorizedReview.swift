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
            /// Отдельный ответ ограничен одним счётом и кодом. Другие группы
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
        /// Точные суммы по валютам, сначала самая большая по модулю.
        public let currencyTotals: [ReviewTotal]
        /// Все итоги в Money или пустой массив, если хотя бы один не помещается.
        public var totals: [Money] { currencyTotals.moneyTotals }
        public let isExpense: Bool
        /// Основание для ручного выбора и варианты, включая категорию по MCC.
        public let conflict: MerchantConflict?
        /// Подсказка по действующему правилу, пока пользователь не выбрал новый ответ.
        let ruleCategoryID: FinanceCategory.ID?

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
    /// Два успешных, но разных решения для отдельных счетов тоже требуют
    /// отдельных вопросов. Учитываем приоритеты движка до объединения строк.
    public static func groups(
        _ transactions: [FinanceTransaction], rules: [CategoryRule] = [],
        index: QuickReview.SuggestionIndex? = nil
    ) -> [Group] {
        let index = index ?? QuickReview.SuggestionIndex(transactions)
        let sides = index.sides
        let engine = RuleCategorizer(rules: rules, history: index.history)
        let pending = transactions.filter(isPending).sorted { $0.bookedAt > $1.bookedAt }
        var choices: [FinanceTransaction.ID: MerchantConflict] = [:]
        let byID = Dictionary(rules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var answers: [FinanceTransaction.ID: CategoryRule] = [:]
        for item in pending where !rules.isEmpty {
            switch engine.decision(for: item, side: sides.side(of: item)) {
            case .choose(let choice): choices[item.id] = choice
            case .assign(let suggestion) where suggestion.reason == .user:
                answers[item.id] = suggestion.ruleID.flatMap { byID[$0] }
            default: break
            }
        }
        let sharedConflicts = index.conflicts(including: answers)
        var order: [Group.ID] = []
        var buckets: [Group.ID: [FinanceTransaction]] = [:]
        var conflicts: [Group.ID: MerchantConflict] = [:]
        for transaction in pending {
            var id = sides.groupID(for: transaction) ?? .single(transaction.id)
            if let side = sides.side(of: transaction) {
                if let conflict = choices[transaction.id] ?? sharedConflicts[id],
                   let key = AlwaysRule.merchantKey(for: transaction) {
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
            var conflict = conflicts[id]
            let local = items.first.flatMap { answers[$0.id]?.categoryID }
            if let issue = conflict, issue.reason == .categories, let local {
                conflict = MerchantConflict(.categories, [local] + issue.categories)
            }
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
                currencyTotals: ReviewTotal.grouped(items).sorted {
                    $0.minorUnits.magnitude > $1.minorUnits.magnitude
                },
                isExpense: isExpense,
                conflict: conflict,
                ruleCategoryID: local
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

    private static func magnitude(_ group: Group) -> UInt128 {
        group.currencyTotals.first?.minorUnits.magnitude ?? 0
    }
}
