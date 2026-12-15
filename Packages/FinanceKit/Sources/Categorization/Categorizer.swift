import Domain

/// Готовое назначение со снимком основания. При конфликте движок не выдаёт
/// такую подсказку, варианты для ручного выбора возвращает отдельно.
public struct CategorySuggestion: Hashable, Sendable {
    public typealias Reason = CategoryEvidence.Reason

    public var reason: Reason
    public var rulesVersion: Int?
    /// Версия использованного ключа, если правило относится к мерчанту.
    public var merchantKeyVersion: Int?
    public var categoryID: FinanceCategory.ID
    public var ruleID: CategoryRule.ID?
    /// 1 — правило пользователя, меньше — встроенные правила и, позже, ML-модель.
    public var confidence: Double

    public init(
        categoryID: FinanceCategory.ID, ruleID: CategoryRule.ID?, confidence: Double,
        reason: Reason = .merchant, rulesVersion: Int? = nil, merchantKeyVersion: Int? = nil
    ) {
        self.reason = reason
        self.rulesVersion = rulesVersion
        self.merchantKeyVersion = merchantKeyVersion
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

    var history: MerchantHistory

    /// История используется исключительно для проверки уже существующего правила.
    public init(rules: [CategoryRule], history: MerchantHistory = MerchantHistory()) {
        self.history = history
        let sorted = rules.map { (rule: $0, rank: $0.rank) }.sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank > rhs.rank }
            return lhs.rule.id.rawValue < rhs.rule.id.rawValue
        }
        self.rules = sorted.map(\.rule)
        ranks = sorted.map(\.rank)
    }

    /// Подбирает категорию по признакам одиночной операции, включая направление платежа.
    ///
    /// Для целой выписки используйте `apply(to:visible:categoryKinds:checkCancellation:)`. Он учитывает
    /// связанные покупки при определении стороны неявного возврата и сохраняет
    /// закреплённый пользователем выбор.
    public func suggest(for transaction: FinanceTransaction) -> CategorySuggestion? {
        suggest(for: transaction, side: transaction.merchantSide)
    }

    func suggest(for transaction: FinanceTransaction, side: FinanceCategory.Kind?) -> CategorySuggestion? {
        guard case .assign(let suggestion) = decision(for: transaction, side: side) else { return nil }
        return suggestion
    }

    /// Автоназначение и разбор используют один и тот же результат проверки.
    /// При конфликте даже подходящее встроенное правило не снимает вопрос.
    enum Decision {
        case none
        case assign(CategorySuggestion)
        case choose(MerchantConflict)
    }

    /// Сначала сохраняем приоритет узких уточнений по знаку, счёту и MCC.
    /// Среди равнозначных ответов предпочтение имеет явный выбор для этой операции.
    /// Описание разбираем один раз до обхода правил. Для отдельной комиссии
    /// разрешены только встроенные правила комиссий независимо от имени и MCC покупки.
    func decision(for original: FinanceTransaction, side: FinanceCategory.Kind?) -> Decision {
        guard let side, original.kind != .transfer else { return .none }
        let description = RuleMerchantDescription(original)
        let transaction = description.transaction
        let fee = description.isSeparateFee
        guard fee || !BankOperation.isCashOperation(original) else { return .none }
        var cachedKey: String?
        let merchantKey: () -> String = {
            if let cachedKey { return cachedKey }
            let raw = transaction.merchantRaw
            let key = RuleMerchantKey.preservingService(MerchantNormalizer.key(raw), raw: raw)
            cachedKey = key
            return key
        }
        var cachedScopedKey: String?
        let scopedKey: () -> String = {
            if let cachedScopedKey { return cachedScopedKey }
            let key = RuleMerchantKey.scoped(for: transaction)
            cachedScopedKey = key
            return key
        }
        // Даже правило «всегда так» для магазина не распространяется на отдельную
        // комиссию за покупку. Если категорию комиссий скрыли, оставляем выбор человеку.
        var matches: [Int] = []
        for (index, candidate) in rules.enumerated() {
            if let best = matches.first, ranks[index] != ranks[best] { break }
            if fee && (candidate.origin != .builtIn || candidate.categoryID != Self.fees) { continue }
            guard candidate.matches(transaction, merchantKey: merchantKey, scopedKey: scopedKey, side: side) else { continue }
            matches.append(index)
        }
        guard let best = matches.first else { return .none }
        let rule: CategoryRule
        if rules[best].origin == .user {
            let candidates = matches.map { rules[$0] }
            let preferred = Self.preferred(candidates, for: transaction)
            guard let first = preferred.first else { return .none }
            rule = first
            if RuleMerchantKey.isChannel(merchantKey(), raw: transaction.merchantRaw) { return .none }
            // Слабое совпадение не доказывает даже принадлежность старых
            // вариантов к этому продавцу. Не предлагаем их как конфликт категорий.
            guard preferred.allSatisfy({ $0.hasReliableKey(for: transaction, scopedKey: scopedKey) }) else {
                return .choose(MerchantConflict(.weakKey, []))
            }
            if preferred.contains(where: { $0.categoryID != rule.categoryID }) {
                return .choose(MerchantConflict(.categories, preferred.map(\.categoryID)))
            }
            for candidate in preferred where candidate.merchantKey != nil {
                if let conflict = candidate.conflict(for: transaction, key: scopedKey(), side: side, history: history) {
                    return .choose(conflict)
                }
            }
            if !rule.confirmed(for: transaction), rule.merchantKey != nil {
                // После совпадения «refund …» и покупки проверяются по одному
                // текущему ключу. Сохранённое имя может относиться к другой версии.
                let known = history.categories(for: RuleMerchantKey.canonical(scopedKey()), side: side)
                if known.contains(where: { $0 != rule.categoryID }) {
                    return .choose(MerchantConflict(.categories, [rule.categoryID] + known.sorted { $0.rawValue < $1.rawValue }))
                }
            }
        } else {
            rule = rules[best]
            if matches.contains(where: { rules[$0].categoryID != rule.categoryID }) { return .none }
        }
        if rule.origin == .builtIn, rule.priority == BuiltInRules.ambiguousPriority {
            // GREEN CAFE без MCC даёт два несовместимых признака.
            let conflict = rules.contains {
                $0.origin == .builtIn && $0.priority == BuiltInRules.keywordPriority
                    && $0.categoryID != rule.categoryID
                    && $0.matches(transaction, merchantKey: merchantKey, scopedKey: scopedKey, side: side)
            }
            if conflict { return .none }
        }
        return .assign(CategorySuggestion(
            categoryID: rule.categoryID,
            ruleID: rule.id,
            confidence: rule.origin == .user ? 1 : 0.8,
            reason: rule.reason,
            rulesVersion: rule.origin == .builtIn ? BuiltInRules.version : nil,
            merchantKeyVersion: rule.merchantKey == nil ? nil : rule.keyVersion
        ))
    }

    /// Уточнение одного счёта сильнее прежнего группового ответа только на этом
    /// счёте. Новый явный ответ разрешает неоднозначность прежней версии
    /// только здесь. Приоритет сравниваем внутри одного набора подтверждений.
    private static func preferred(_ candidates: [CategoryRule], for item: FinanceTransaction) -> [CategoryRule] {
        guard candidates.count > 1 else { return candidates }
        let local = candidates.filter { $0.confirmed(for: item) }
        let current = local.filter { $0.keyVersion == RuleMerchantKey.version }
        let applicable = current.isEmpty ? (local.isEmpty ? candidates : local) : current
        return applicable.filter { candidate in
            return !applicable.contains { other in
                if other.confirmation == candidate.confirmation { return other.priority > candidate.priority }
                guard let scope = candidate.confirmation, let narrower = other.confirmation else { return false }
                return !local.isEmpty && narrower.contexts.isStrictSubset(of: scope.contexts)
            }
        }
    }
}

private typealias RuleRank = (user: Int, constraints: Int, first: Int, second: Int, third: Int, mcc: Int)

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

    /// Повтор условия не сужает правило. Встроенный словарь сохраняет
    /// свой порядок по приоритету и длине совпадения.
    var rank: RuleRank {
        let unique = Set(conditions)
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
            case .merchantEquals(let text):
                length += text.count
                precision += 2
            case .merchantKey(let key):
                // Длина варианта написания не сужает точное совпадение.
                // Иначе прежний «ombshop ozon» скроет новый ответ для «ozon».
                length += RuleMerchantKey.canonical(key.lowercased()).count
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
        if origin == .user { return (1, unique.count, precision, merchantKey == nil ? priority : 0, length, -width) }
        return (0, 0, priority, length, precision, -width)
    }
}
