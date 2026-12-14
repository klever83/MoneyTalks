import Domain

/// Правило «всегда так»: после ручной смены категории операции её мерчант всегда получает эту категорию.
public enum AlwaysRule {
    /// Обновляем только правило той же стороны. Общее правило старой версии
    /// и уточнения по счёту или MCC остаются самостоятельными.
    public static func make(
        for transaction: FinanceTransaction,
        categoryID: FinanceCategory.ID,
        existing: [CategoryRule]
    ) -> CategoryRule? {
        guard let key = merchantKey(for: transaction) else { return nil }
        return make(key: key, side: transaction.merchantSide, categoryID: categoryID, existing: existing)
    }

    package static func make(
        key: String, side: FinanceCategory.Kind, categoryID: FinanceCategory.ID, existing: [CategoryRule]
    ) -> CategoryRule? {
        let conditions: [CategoryRule.Condition] = [.merchantKey(key), .merchantSide(side)]
        let scope = Set(conditions)
        let matching = existing.filter { $0.origin == .user && Set($0.conditions) == scope }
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
        return CategoryRule(conditions: conditions, categoryID: categoryID, priority: priority, origin: .user)
    }

    /// Применение «всегда так» к группе или прошлым операциям не закрепляет категорию вручную.
    package static func apply(_ rule: CategoryRule, to transactions: [FinanceTransaction]) -> [FinanceTransaction] {
        let evidence = CategoryEvidence(categoryID: rule.categoryID, reason: .user, ruleID: rule.id, rulesVersion: nil)
        return transactions.map { rule.matches($0) ? $0.applying(evidence) : $0 }
    }

    /// Ключ мерчанта операции для правила или `nil`, если мерчанта в описании нет.
    public static func merchantKey(for transaction: FinanceTransaction) -> String? {
        let key = transaction.ruleMerchantKey
        guard !key.isEmpty, !channelKeys.contains(key) else { return nil }
        return key
    }

    private static let bsbDescription = "Оплата товаров и услуг в устройствах Банка INTERNET-BANKING BSB"

    /// Проверяем слова исходной строки БСБ: нормализатор может удалить название магазина после BLR.
    static func channelKey(for raw: String) -> String? {
        let key = MerchantNormalizer.key(raw)
        guard channelKeys.contains(key) else { return nil }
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

    /// Ключи каналов, а не мерчантов: платежи из приложения или интернет-банка (у Приорбанка
    /// «MOBILE BANK») бывают за что угодно, и одно правило на них разложило бы все такие платежи в одну категорию.
    static let channelKeys: Set<String> = [
        bsbKey,
        "mobile", "mobile banking", "internet", "internet banking", "sms",
        "мобильный", "мобильный банк", "интернет", "интернет банк", "интернет банкинг",
    ]

    /// Прошлые операции, которым правило поменяет категорию: подходят под правило, не переводы,
    /// категория не закреплена вручную и отличается от категории правила.
    public static func affected(
        by rule: CategoryRule, in transactions: [FinanceTransaction], existing: [CategoryRule] = []
    ) -> [FinanceTransaction] {
        let engine = RuleCategorizer(rules: existing.filter { $0.id != rule.id } + [rule])
        let sides = MerchantSides(transactions)
        return transactions.filter { transaction in
            transaction.deletedAt == nil && !transaction.categoryLocked && transaction.categoryID != rule.categoryID
                && engine.suggest(for: transaction, side: sides.side(of: transaction))?.ruleID == rule.id
        }
    }
}
