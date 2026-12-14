import Domain

/// Категоризация по правилам пользователя и встроенным правилам.
/// Правила читаются при каждом вызове: новое правило пользователя сразу действует на следующий импорт.
/// Если передан репозиторий категорий, правила, ведущие в скрытые или удалённые категории, пропускаются.
public struct RuleBasedTransactionCategorizer: TransactionCategorizer {
    private let repository: any CategoryRuleRepository
    private let categories: (any CategoryRepository)?
    private let builtIn: [CategoryRule]

    public init(
        repository: any CategoryRuleRepository,
        categories: (any CategoryRepository)? = nil,
        builtIn: [CategoryRule] = BuiltInRules.all
    ) {
        self.repository = repository
        self.categories = categories
        self.builtIn = builtIn
    }

    public func categorize(_ transactions: [FinanceTransaction]) async throws -> [FinanceTransaction] {
        guard transactions.contains(where: Self.needsCategory) else { return transactions }
        var userRules = try await repository.rules()
        let visible: Set<FinanceCategory.ID>?
        if let categories {
            let available = Set(FinanceCategory.visible(try await categories.categories()).map(\.id))
            userRules = userRules.filter { available.contains($0.categoryID) }
            visible = available
        } else {
            visible = nil
        }
        // Скрытая категория по MCC не должна уступать слабому совпадению в названии.
        return RuleCategorizer(rules: userRules + builtIn).apply(to: transactions, visible: visible)
    }

    static func needsCategory(_ transaction: FinanceTransaction) -> Bool {
        transaction.categoryID == nil
            && !transaction.categoryLocked
            && transaction.kind != .transfer
            && transaction.deletedAt == nil
    }
}

public extension RuleCategorizer {
    /// Проставляет подсказанные категории операциям без категории (см. `TransactionCategorizer`).
    func apply(to transactions: [FinanceTransaction], visible: Set<FinanceCategory.ID>? = nil) -> [FinanceTransaction] {
        let sides = MerchantSides(transactions)
        return transactions.map { transaction in
            guard RuleBasedTransactionCategorizer.needsCategory(transaction),
                  let suggestion = suggest(for: transaction, side: sides.side(of: transaction)),
                  visible?.contains(suggestion.categoryID) != false else { return transaction }
            return transaction.applying(CategoryEvidence(
                categoryID: suggestion.categoryID, reason: suggestion.reason,
                ruleID: suggestion.ruleID, rulesVersion: suggestion.rulesVersion
            ))
        }
    }
}
