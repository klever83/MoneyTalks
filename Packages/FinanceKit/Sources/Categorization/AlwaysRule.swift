import Domain

/// Явное решение о будущих операциях мерчанта. Одиночная правка категории
/// и срабатывание правила сами по себе не считаются согласием на перенос.
public enum AlwaysRule {
    /// Предлагает правило по одной операции. Сохранить его можно только после согласия.
    public static func make(
        for transaction: FinanceTransaction,
        categoryID: FinanceCategory.ID,
        existing: [CategoryRule]
    ) -> CategoryRule? {
        make(for: [transaction], side: transaction.merchantSide, categoryID: categoryID, existing: existing)
    }

    /// Обновляем только ответ на тот же набор счетов и MCC. Решение для другого
    /// банка или части прежней группы не должно менять исходное правило.
    /// Сторона передаётся отдельно для возвратов, распознанных по покупке в выписке.
    package static func make(
        for transactions: [FinanceTransaction], side: FinanceCategory.Kind,
        categoryID: FinanceCategory.ID, existing: [CategoryRule]
    ) -> CategoryRule? {
        guard let first = transactions.first, let key = merchantKey(for: first),
              transactions.dropFirst().allSatisfy({ merchantKey(for: $0) == key }) else { return nil }
        let confirmation = CategoryRule.Confirmation(
            keyVersion: RuleMerchantKey.version, contexts: Set(transactions.map(CategoryRule.Context.init))
        )
        let conditions: [CategoryRule.Condition] = [.merchantKey(key), .merchantSide(side)]
        let scope = Set(conditions)
        let matching = existing.filter {
            $0.origin == .user && Set($0.conditions) == scope && $0.confirmation == confirmation
        }
        var priority = matching.map(\.priority).max() ?? 0
        let leaders = matching.filter { $0.priority == priority }
        if leaders.count == 1, var previous = leaders.first {
            previous.categoryID = categoryID
            return previous
        }
        if !leaders.isEmpty {
            // Выбор поверх конфликта сохраняем отдельно. Удаление такого правила
            // вернёт исходные варианты, ни один из них не меняется по UUID.
            guard priority < Int.max else { return nil }
            priority += 1
        }
        return CategoryRule(conditions: conditions, categoryID: categoryID, priority: priority,
                            origin: .user, confirmation: confirmation)
    }

    /// Применение «всегда так» к группе или прошлым операциям не закрепляет категорию вручную.
    package static func apply(_ rule: CategoryRule, to transactions: [FinanceTransaction]) -> [FinanceTransaction] {
        let engine = RuleCategorizer(rules: [rule])
        let sides = MerchantSides(transactions)
        return transactions.map { item in
            guard engine.suggest(for: item, side: sides.side(of: item)) != nil else { return item }
            return item.applying(rule.evidence(userConfirmed: true))
        }
    }

    /// Проверенный ключ для создания, группировки и подсказок. Платёжный канал,
    /// общее слово или обрезанное название не идентифицируют продавца.
    public static func merchantKey(for transaction: FinanceTransaction) -> String? {
        let key = RuleMerchantKey.scoped(for: transaction)
        guard RuleMerchantKey.canLearn(key, raw: transaction.merchantRaw) else { return nil }
        return RuleMerchantKey.canonical(key)
    }

    private static let bsbDescription = MerchantNormalizer.bsbDescription

    /// Канал MOBILE BANK распознаём по исходной строке. У БСБ после BLR может
    /// стоять настоящий магазин, поэтому там отдельно проверяем хвост описания.
    static func channelKey(for raw: String) -> String? {
        if RuleMerchantKey.isMobileBank(raw) { return "mobile" }
        let key = MerchantNormalizer.key(raw)
        guard MerchantNormalizer.channelKeys.contains(key) else { return nil }
        if key == bsbKey {
            let words = raw.uppercased().split { !$0.isLetter && !$0.isNumber }
            let prefix = bsbDescription.uppercased().split { !$0.isLetter && !$0.isNumber }
            guard words.starts(with: prefix) else { return nil }
            let suffix = Array(words.dropFirst(prefix.count))
            guard suffix.isEmpty || suffix == ["BLR", "MINSK"] else { return nil }
        }
        return key
    }

    private static let bsbKey = MerchantNormalizer.key(bsbDescription)

    /// Прошлые операции, которым правило поменяет категорию: подходят под правило, не переводы,
    /// категория не закреплена вручную и отличается от категории правила.
    /// Прямой ответ из анкеты сохраняем, даже если он не был разовым закреплением.
    public static func affected(
        by rule: CategoryRule, in transactions: [FinanceTransaction], existing: [CategoryRule] = [],
        categoryKinds: [FinanceCategory.ID: FinanceCategory.Kind] = [:]
    ) -> [FinanceTransaction] {
        let index = QuickReview.SuggestionIndex(transactions, categoryKinds: categoryKinds)
        let engine = RuleCategorizer(rules: existing.filter { $0.id != rule.id } + [rule], history: index.history)
        return transactions.filter { transaction in
            guard transaction.deletedAt == nil, !transaction.categoryLocked, transaction.categoryID != rule.categoryID,
                  transaction.categoryEvidence?.userConfirmed != true else { return false }
            let side = index.sides.historySide(of: transaction, categoryKinds: categoryKinds)
            return engine.suggest(for: transaction, side: side)?.ruleID == rule.id
        }
    }
}

extension CategoryRule {
    /// Снимок ответа по показанным строкам, не зависящий от будущих правок правила.
    package func evidence(userConfirmed: Bool) -> CategoryEvidence {
        CategoryEvidence(
            categoryID: categoryID, reason: .user, ruleID: id, rulesVersion: nil,
            merchantKeyVersion: keyVersion, userConfirmed: userConfirmed
        )
    }
}
