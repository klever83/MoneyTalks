import Domain

/// Категоризация по правилам пользователя и встроенным правилам.
/// Правила читаются при каждом вызове: новое правило пользователя сразу действует на следующий импорт.
/// При наличии каталога назначаются только видимые категории. Скрытие не
/// отменяет подтверждение продавца на конкретном счёте, даже после отката выписки.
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

    /// Ручной выбор в этом же файле ограничивает перенос по правилу. Для каждой
    /// проверки накладываем его на исходные строки, чтобы прежние подсказки
    /// не стали подтверждениями и могли исчезнуть либо вернуться после правки.
    public func categorizeForImport(
        _ transactions: [FinanceTransaction], snapshot: inout ImportSnapshot
    ) async throws -> [FinanceTransaction] {
        // Даже снятый в превью ответ остаётся у холда в базе до самой записи.
        // Учитываем только проведение с текущим выбором, иначе старый ответ
        // продолжит запрещать перенос соседней операции того же продавца.
        let inputs = try await inputs(
            for: transactions, completeHistory: false, excludingHolds: snapshot.supersededHoldIDs
        )
        guard let inputs else { return transactions }
        let result = try inputs.apply(to: transactions, builtIn: builtIn)

        // При записи за банковскими строками следуют проводки кошелька.
        // В самом превью правку выдаёт блокировка, в том числе у «Без категории».
        @Sendable func editedRows(_ shown: [FinanceTransaction]) throws -> [FinanceTransaction]? {
            guard shown.count >= transactions.count else { throw ImportCommitError.stalePreview }
            var rows = transactions
            var changed = false
            for index in rows.indices {
                let item = shown[index]
                guard item.id == rows[index].id else { throw ImportCommitError.stalePreview }
                if item.categoryLocked, item != rows[index] {
                    rows[index] = item
                    changed = true
                }
            }
            return changed ? rows : nil
        }

        // Если нечего переносить между контекстами, соседние строки от правки
        // не зависят. В этом случае форма меняет только выбранную операцию.
        if transactions.count > 1, !inputs.keys.isEmpty {
            snapshot.refreshCategories = { [builtIn] shown in
                guard let rows = try editedRows(shown) else { return result }
                return try inputs.apply(to: rows, builtIn: builtIn)
            }
        }
        snapshot.categoryCheck = { [builtIn] shown, rules, catalog, readHistory in
            var latest = Inputs(rules: rules, catalog: inputs.visible == nil ? nil : catalog)
            if latest.needsKinds { latest.readKinds(catalog) }
            let keys = latest.rules == inputs.rules ? inputs.keys
                : try Self.transferKeys(for: transactions, rules: latest.rules)
            latest.keys = keys
            if !keys.isEmpty { latest.history = try readHistory(keys) }
            let edits = try editedRows(shown)
            // Изменение чужого правила не требует повторного согласия, если
            // с учётом всех ответов результат совпадает с показанным.
            let expected = latest == inputs && edits == nil
                ? result : try latest.apply(to: edits ?? transactions, builtIn: builtIn)
            for (row, preview) in zip(expected, shown) {
                if row.categoryID != preview.categoryID || row.categoryEvidence != preview.categoryEvidence {
                    return false
                }
            }
            return true
        }
        return result
    }

    /// Превью и транзакция записи используют одну проекцию правил и каталога.
    /// При равных данных не запускаем подбор категорий повторно под блокировкой записи.
    private struct Inputs: Equatable, Sendable {
        let rules: [CategoryRule]
        let visible: Set<FinanceCategory.ID>?
        var kinds: [FinanceCategory.ID: FinanceCategory.Kind] = [:]
        var keys = Set<String>()
        var history = MerchantHistory()

        var needsKinds: Bool { visible == nil && rules.contains { $0.merchantKey != nil } }

        init(rules: [CategoryRule], catalog: [FinanceCategory]?) {
            let active = catalog.map { Set($0.map(\.id)) }
            let hidden = catalog.map(FinanceCategory.hiddenIDs) ?? []
            visible = active?.subtracting(hidden)
            // Преждевременная фильтрация ответа по продавцу оставит чужое
            // правило единственным кандидатом. Сначала разрешаем конфликт,
            // затем проверяем видимость победившей категории в apply.
            self.rules = rules.filter { rule in
                guard rule.origin == .user, active?.contains(rule.categoryID) != false else { return false }
                return !hidden.contains(rule.categoryID) || rule.merchantKey != nil
            }
            if let catalog { readKinds(catalog) }
        }

        mutating func readKinds(_ catalog: [FinanceCategory]) {
            for category in catalog { kinds[category.id] = category.kind }
        }

        func apply(to rows: [FinanceTransaction], builtIn: [CategoryRule]) throws -> [FinanceTransaction] {
            try Task.checkCancellation()
            return try RuleCategorizer(rules: rules + builtIn, history: history).apply(
                to: rows, visible: visible, categoryKinds: kinds, checkCancellation: Task.checkCancellation
            )
        }
    }

    private func categorize(_ transactions: [FinanceTransaction], completeHistory: Bool) async throws -> [FinanceTransaction] {
        let inputs = try await inputs(for: transactions, completeHistory: completeHistory)
        return try inputs?.apply(to: transactions, builtIn: builtIn) ?? transactions
    }

    private func inputs(
        for transactions: [FinanceTransaction], completeHistory: Bool, excludingHolds: Set<FinanceTransaction.ID> = []
    ) async throws -> Inputs? {
        try Task.checkCancellation()
        guard transactions.contains(where: Self.needsCategory) else { return nil }
        let rules = try await repository.rules()
        try Task.checkCancellation()
        var inputs = Inputs(rules: rules, catalog: try await categories?.categories())
        if inputs.needsKinds { inputs.kinds = try await repository.categoryKinds() }
        try Task.checkCancellation()
        if !completeHistory {
            inputs.keys = try Self.transferKeys(for: transactions, rules: inputs.rules)
            if !inputs.keys.isEmpty {
                inputs.history = try await repository.merchantHistory(for: inputs.keys, excludingHolds: excludingHolds)
            }
        }
        return inputs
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
    /// Без каталога берём сторону из описания подтверждённого холда. Иначе
    /// при смене пробелов или потере MCC можно принять доход за возврат.
    func historySide(
        of item: FinanceTransaction, categoryKinds: [FinanceCategory.ID: FinanceCategory.Kind]
    ) -> FinanceCategory.Kind? {
        if let id = item.categoryID, let kind = categoryKinds[id] {
            return MerchantHistory.side(of: item, categoryKind: kind)
        }
        if let original = item.holdDecisionSource { return original.merchantSide }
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
