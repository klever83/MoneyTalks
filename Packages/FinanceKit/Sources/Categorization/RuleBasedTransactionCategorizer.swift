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

    /// Читаем историю при возможном переносе на новый счёт, MCC или после
    /// изменения ключа. У прежних версий даже на своём счёте мог совпасть другой сервис.
    /// Встроенные назначения сами по себе такой проверки и обучения не запускают.
    /// Отмена прерывает импорт и повторную раскладку без частичного результата.
    public func categorize(_ transactions: [FinanceTransaction]) async throws -> [FinanceTransaction] {
        try await categorize(transactions, completeHistory: false)
    }

    /// В повторной раскладке уже есть все операции, включая покупки для возвратов.
    public func categorizeHistory(_ transactions: [FinanceTransaction]) async throws -> [FinanceTransaction] {
        try await categorize(transactions, completeHistory: true)
    }

    private func categorize(_ transactions: [FinanceTransaction], completeHistory: Bool) async throws -> [FinanceTransaction] {
        try Task.checkCancellation()
        guard transactions.contains(where: Self.needsCategory) else { return transactions }
        var userRules = try await repository.rules().filter { $0.origin == .user }
        try Task.checkCancellation()
        let visible: Set<FinanceCategory.ID>?
        var kinds: [FinanceCategory.ID: FinanceCategory.Kind] = [:]
        if let categories {
            let catalog = try await categories.categories()
            for category in catalog { kinds[category.id] = category.kind }
            let available = Set(FinanceCategory.visible(catalog).map(\.id))
            userRules = userRules.filter { available.contains($0.categoryID) }
            visible = available
        } else {
            visible = nil
            if userRules.contains(where: { $0.merchantKey != nil }) {
                kinds = try await repository.categoryKinds()
            }
        }
        try Task.checkCancellation()
        var history = MerchantHistory()
        if !completeHistory {
            let keys = try Self.transferKeys(for: transactions, rules: userRules)
            if !keys.isEmpty { history = try await repository.merchantHistory(for: keys) }
        }
        // Скрытая категория по MCC не должна уступать слабому совпадению в названии.
        try Task.checkCancellation()
        return try RuleCategorizer(rules: userRules + builtIn, history: history).apply(
            to: transactions, visible: visible, categoryKinds: kinds, checkCancellation: Task.checkCancellation
        )
    }

    /// Правило может совпасть по прежнему имени, а его MCC и категория храниться
    /// под общим ключом покупок и возвратов. Запрашиваем обе формы за одно чтение.
    private static func transferKeys(for transactions: [FinanceTransaction], rules: [CategoryRule]) throws -> Set<String> {
        var byKey: [String: [CategoryRule]] = [:]
        for rule in rules {
            guard let key = rule.merchantKey else { continue }
            byKey[RuleMerchantKey.canonical(key), default: []].append(rule)
        }
        guard !byKey.isEmpty else { return [] }
        var result = Set<String>()
        for item in transactions {
            try Task.checkCancellation()
            guard needsCategory(item), let key = RuleMerchantKey(item) else { continue }
            for form in key.lookupKeys {
                guard let candidates = byKey[form], candidates.contains(where: {
                    $0.keyVersion != RuleMerchantKey.version || !$0.confirmed(for: item)
                }) else { continue }
                result.insert(form)
                result.insert(key.current)
            }
        }
        return result
    }

    /// Единственный критерий допуска к автоматической записи при импорте и раскладке.
    /// В том числе сохраняет явное решение пользователя оставить категорию пустой.
    static func needsCategory(_ transaction: FinanceTransaction) -> Bool {
        transaction.categoryID == nil
            && !transaction.categoryLocked
            && transaction.kind != .transfer
            && transaction.deletedAt == nil
    }
}

extension MerchantSides {
    /// Для разобранной истории используем тот же признак, что при импорте.
    /// При отсутствии каталога у подтверждённого холда с MCC сохраняем
    /// исходную сторону. После проведения без кода соседняя покупка могла бы
    /// превратить зачисление в неявный возврат или исключить его из истории.
    func historySide(
        of item: FinanceTransaction, categoryKinds: [FinanceCategory.ID: FinanceCategory.Kind]
    ) -> FinanceCategory.Kind? {
        if let id = item.categoryID, let kind = categoryKinds[id] {
            return MerchantHistory.side(of: item, categoryKind: kind)
        }
        if item.hasUserCategoryDecision, item.confirmedHoldMCC != nil { return item.merchantSide }
        return side(of: item)
    }
}

public extension RuleCategorizer {
    /// Назначает совместимую категорию только ожидающим операциям. Для проверки
    /// использует исходный снимок, чтобы порядок новых строк не влиял на результат.
    /// - Parameter checkCancellation: прерывает сбор истории и подбор категорий между операциями.
    func apply(
        to transactions: [FinanceTransaction], visible: Set<FinanceCategory.ID>? = nil,
        categoryKinds: [FinanceCategory.ID: FinanceCategory.Kind] = [:],
        checkCancellation: (() throws -> Void)? = nil
    ) rethrows -> [FinanceTransaction] {
        let sides = MerchantSides(transactions)
        var engine = self
        if rules.contains(where: { $0.merchantKey != nil }) {
            for item in transactions where item.categoryID != nil {
                try checkCancellation?()
                guard let side = sides.historySide(of: item, categoryKinds: categoryKinds) else { continue }
                engine.history.record(item, key: RuleMerchantKey(item), side: side)
            }
        }
        return try transactions.map { transaction in
            try checkCancellation?()
            guard RuleBasedTransactionCategorizer.needsCategory(transaction), let side = sides.side(of: transaction),
                  let suggestion = engine.suggest(for: transaction, side: side),
                  visible?.contains(suggestion.categoryID) != false else { return transaction }
            // У старого точного правила могло не быть условия стороны. Не переносим
            // расход на одноимённое поступление, если каталог позволяет это проверить.
            if suggestion.merchantKeyVersion != nil, let kind = categoryKinds[suggestion.categoryID], kind != side {
                return transaction
            }
            return transaction.applying(CategoryEvidence(
                categoryID: suggestion.categoryID, reason: suggestion.reason,
                ruleID: suggestion.ruleID, rulesVersion: suggestion.rulesVersion,
                merchantKeyVersion: suggestion.merchantKeyVersion, userConfirmed: false
            ))
        }
    }
}
