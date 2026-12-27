import Domain

public struct CategorySuggestion: Hashable, Sendable {
    public typealias Reason = CategoryEvidence.Reason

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

/// Подбирает категорию для отдельной операции без изменения хранилища.
public protocol Categorizer: Sendable {
    /// Возвращает подсказку вместе с её основанием или `nil`, если выбрать категорию
    /// нельзя. Отсутствие подсказки не даёт права сбросить категорию пользователя.
    func suggest(for transaction: FinanceTransaction) -> CategorySuggestion?
}

/// Уточнения пользователя важнее общих правил. При равном весе несовместимых
/// ответов оставляем выбор человеку, даже если ниже есть подходящее встроенное правило.
public struct RuleCategorizer: Categorizer {
    fileprivate static let fees = FinanceCategory.systemID(for: "fees")
    public let rules: [CategoryRule]
    private let ranks: [RuleRank]

    public init(rules: [CategoryRule]) {
        let sorted = rules.map { (rule: $0, rank: $0.rank) }.sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank > rhs.rank }
            return lhs.rule.id.rawValue < rhs.rule.id.rawValue
        }
        self.rules = sorted.map(\.rule)
        ranks = sorted.map(\.rank)
    }

    /// Проверяет признаки самой операции, включая направление платежа.
    ///
    /// При разборе группы используйте `apply(to:visible:)`. Он учитывает связанные
    /// покупки при выборе стороны возврата и сохраняет закреплённый пользователем выбор.
    public func suggest(for transaction: FinanceTransaction) -> CategorySuggestion? {
        suggest(for: transaction, side: transaction.merchantSide)
    }

    func suggest(for transaction: FinanceTransaction, side: FinanceCategory.Kind?) -> CategorySuggestion? {
        guard let rule = matchingRule(for: transaction, side: side) else { return nil }
        return CategorySuggestion(
            categoryID: rule.categoryID,
            ruleID: rule.id,
            confidence: rule.origin == .user ? 1 : 0.8,
            reason: rule.reason,
            rulesVersion: rule.origin == .builtIn ? BuiltInRules.version : nil
        )
    }

    /// Автоматически применяем только однозначный ответ без конфликта с MCC.
    func matchingRule(for transaction: FinanceTransaction, side: FinanceCategory.Kind?) -> CategoryRule? {
        guard let match = leadingRules(for: transaction, side: side),
              match.alternatives.isEmpty, match.conflictingMCC == nil else { return nil }
        return match.first
    }

    /// Находим первое правило, другие категории того же ранга и спорную категорию по MCC.
    func leadingRules(
        for transaction: FinanceTransaction, side: FinanceCategory.Kind?,
        visibleHints: Set<FinanceCategory.ID>? = nil
    ) -> (first: CategoryRule, alternatives: Set<FinanceCategory.ID>, conflictingMCC: FinanceCategory.ID?)? {
        guard let side, transaction.kind != .transfer, !BankOperation.isCashOperation(transaction) else { return nil }
        let fee = BankOperation.isSeparateFee(transaction)
        var cachedKey: String?
        let merchantKey: () -> String = {
            if let cachedKey { return cachedKey }
            let key = MerchantNormalizer.key(transaction.merchantRaw)
            cachedKey = key
            return key
        }
        var cachedScopedKey: String?
        let scopedKey: () -> String = {
            if let cachedScopedKey { return cachedScopedKey }
            let key = AlwaysRule.merchantKey(for: transaction) ?? ""
            cachedScopedKey = key
            return key
        }
        // Даже правило «всегда так» для магазина не распространяется на отдельную
        // комиссию за покупку. Если категорию комиссий скрыли, оставляем выбор человеку.
        var best: Int?
        var alternatives = Set<FinanceCategory.ID>()
        var hasGeneralHint = false
        for (index, candidate) in rules.enumerated() {
            if let best, ranks[index] != ranks[best] { break }
            // Только в подсказках скрытое уточнение уступает видимому варианту.
            if let visibleHints, !visibleHints.contains(candidate.categoryID) { continue }
            if fee && (candidate.origin != .builtIn || candidate.categoryID != Self.fees) { continue }
            guard candidate.matches(transaction, merchantKey: merchantKey, scopedKey: scopedKey, side: side) else { continue }
            // UUID не задаёт приоритет в анкете. Учитываем общее правило
            // среди всех видимых лидеров, даже если первым идёт правило счёта.
            if visibleHints != nil && candidate.isGeneralMerchantRule { hasGeneralHint = true }
            if let best {
                if candidate.categoryID != rules[best].categoryID { alternatives.insert(candidate.categoryID) }
            } else {
                best = index
            }
        }
        guard let best else { return nil }
        let rule = rules[best]
        if BuiltInRules.excludesMerchantType(rule, for: transaction, side: side) { return nil }
        if rule.origin == .builtIn, rule.priority == BuiltInRules.ambiguousPriority {
            // GREEN CAFE без MCC даёт два несовместимых признака.
            let conflict = rules.contains {
                $0.origin == .builtIn && $0.priority == BuiltInRules.keywordPriority
                    && $0.categoryID != rule.categoryID && $0.matches(transaction, merchantKey: merchantKey)
            }
            if conflict { return nil }
        }
        // Общее правило по названию могло относиться к другому продавцу.
        // Оба варианта оставляем для анкеты, если код противоречит выбору.
        var conflictingMCC: FinanceCategory.ID?
        if side == .expense, transaction.mcc != nil, rule.isGeneralMerchantRule || hasGeneralHint,
           let bank = BuiltInRules.byMCC.matchingRule(for: transaction, side: side),
           bank.categoryID != rule.categoryID {
            conflictingMCC = bank.categoryID
        }
        return (rule, alternatives, conflictingMCC)
    }
}

private typealias RuleRank = (user: Int, constraints: Int, first: Int, second: Int, third: Int, mcc: Int)

private extension CategoryRule {
    /// Старые правила по ключу могли ограничиваться знаком вместо стороны.
    /// Уточнения по счёту, MCC и самостоятельные правила по тексту сохраняют силу.
    var isGeneralMerchantRule: Bool {
        guard origin == .user else { return false }
        var hasKey = false
        for condition in conditions {
            switch condition {
            case .merchantKey: hasKey = true
            case .merchantSide, .amountSign: continue
            default: return false
            }
        }
        return hasKey
    }

    var reason: CategorySuggestion.Reason {
        if origin == .user { return .user }
        if priority == BuiltInRules.mccPriority { return .mcc }
        if priority == BuiltInRules.keywordPriority || priority == BuiltInRules.ambiguousPriority {
            return .keyword
        }
        if categoryID == RuleCategorizer.fees { return .bankFee }
        return .merchant
    }

    /// Повтор условия не сужает правило. Встроенный словарь сохраняет
    /// свой порядок по приоритету и длине совпадения.
    var rank: RuleRank {
        let unique = CategoryRule.scope(conditions)
        var length = 0
        var precision = 0
        var width = Int.max
        for condition in unique {
            switch condition {
            case .merchantContains(let text):
                length += text.count
            case .merchantWord(let text):
                length += text.count
                precision += 1
            case .merchantEquals(let text), .merchantKey(let text):
                length += text.count
                precision += 2
            case .mccRange(let range):
                if range.lowerBound >= 0 { width = min(width, range.upperBound - range.lowerBound) }
            case .amountSign(.positive):
                // Для поступления явный выбор стороны важнее старого условия по знаку.
                precision -= 1
            case .amountSign(.negative):
                // Правило только на списания точнее правила на списания с возвратами.
                if origin == .user { precision += 1 }
            case .merchantSide, .account:
                break
            }
        }
        // Разрешение конфликта увеличивает приоритет только внутри одинаково точных правил.
        if origin == .user { return (1, unique.count, precision, priority, length, -width) }
        return (0, 0, priority, length, precision, -width)
    }
}
