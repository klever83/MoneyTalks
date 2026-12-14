import Domain

public struct CategorySuggestion: Hashable, Sendable {
    public enum Reason: Hashable, Sendable {
        case user, bankFee, merchant, mcc, keyword
    }

    public var reason: Reason
    public var rulesVersion: Int?
    public var categoryID: FinanceCategory.ID
    public var ruleID: CategoryRule.ID?
    /// 1 — правило пользователя, меньше — встроенные правила и, позже, ML-модель.
    public var confidence: Double

    public init(
        categoryID: FinanceCategory.ID, ruleID: CategoryRule.ID?, confidence: Double,
        reason: Reason = .merchant, rulesVersion: Int? = nil
    ) {
        self.reason = reason
        self.rulesVersion = rulesVersion
        self.categoryID = categoryID
        self.ruleID = ruleID
        self.confidence = confidence
    }
}

/// Подсказывает категорию для операции. Позже за этим протоколом встанет цепочка
/// «правила → Core ML-модель → общий словарь мерчантов».
public protocol Categorizer: Sendable {
    func suggest(for transaction: FinanceTransaction) -> CategorySuggestion?
}

/// Детерминированный движок правил: правила пользователя, затем встроенные; внутри — по приоритету,
/// а среди равных по приоритету — более конкретное (длиннее текст мерчанта) раньше.
public struct RuleCategorizer: Categorizer {
    fileprivate static let fees = FinanceCategory.systemID(for: "fees")
    public let rules: [CategoryRule]

    public init(rules: [CategoryRule]) {
        self.rules = rules.sorted { lhs, rhs in
            (lhs.origin.order, -lhs.priority, -lhs.specificity) < (rhs.origin.order, -rhs.priority, -rhs.specificity)
        }
    }

    public func suggest(for transaction: FinanceTransaction) -> CategorySuggestion? {
        guard transaction.kind != .transfer, !BankOperation.isCashOperation(transaction) else { return nil }
        let fee = BankOperation.isSeparateFee(transaction)
        var cachedKey: String?
        let merchantKey: () -> String = {
            if let cachedKey { return cachedKey }
            let key = MerchantNormalizer.key(transaction.merchantRaw)
            cachedKey = key
            return key
        }
        // Даже правило «всегда так» для магазина не распространяется на отдельную
        // комиссию за покупку. Если категорию комиссий скрыли, оставляем выбор человеку.
        guard let rule = rules.first(where: { rule in
            if fee && (rule.origin != .builtIn || rule.categoryID != Self.fees) { return false }
            return rule.matches(transaction, merchantKey: merchantKey)
        }) else { return nil }
        if rule.origin == .builtIn, rule.priority == BuiltInRules.ambiguousPriority {
            // GREEN CAFE без MCC даёт два несовместимых признака.
            let conflict = rules.contains {
                $0.origin == .builtIn && $0.priority == BuiltInRules.keywordPriority
                    && $0.categoryID != rule.categoryID && $0.matches(transaction, merchantKey: merchantKey)
            }
            if conflict { return nil }
        }
        return CategorySuggestion(
            categoryID: rule.categoryID,
            ruleID: rule.id,
            confidence: rule.origin == .user ? 1 : 0.8,
            reason: rule.reason,
            rulesVersion: rule.origin == .builtIn ? BuiltInRules.version : nil
        )
    }
}

private extension CategoryRule {
    var reason: CategorySuggestion.Reason {
        if origin == .user { return .user }
        if priority == BuiltInRules.mccPriority { return .mcc }
        if priority == BuiltInRules.keywordPriority || priority == BuiltInRules.ambiguousPriority {
            return .keyword
        }
        if categoryID == RuleCategorizer.fees { return .bankFee }
        return .merchant
    }

    /// Длина текста условий по мерчанту: чем длиннее совпадение, тем точнее правило.
    var specificity: Int {
        conditions.reduce(0) { total, condition in
            switch condition {
            case .merchantContains(let text), .merchantEquals(let text), .merchantWord(let text), .merchantKey(let text):
                total + text.count
            case .mccRange, .amountSign, .account:
                total
            }
        }
    }
}

private extension CategoryRule.Origin {
    var order: Int {
        switch self {
        case .user: 0
        case .builtIn: 1
        }
    }
}
