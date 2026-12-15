import Foundation

/// Правило автокатегоризации: все условия должны выполниться.
public struct CategoryRule: Identifiable, Hashable, Codable, Sendable {
    public typealias ID = Identifier<CategoryRule>

    public enum Sign: String, Codable, Sendable {
        case negative, positive
    }

    public enum Origin: String, Codable, Sendable {
        /// Создано пользователем. Перед переносом проверяются сторона и совместимость MCC.
        case user
        case builtIn
    }

    public enum Condition: Hashable, Codable, Sendable {
        case merchantContains(String)
        case merchantEquals(String)
        /// Отдельное слово в названии: для коротких названий вроде `МТС` или `A1`,
        /// которые как подстрока совпали бы с чем угодно.
        case merchantWord(String)
        /// Ключ мерчанта совпадает по версии правила «всегда так».
        /// `EVROOPT 123 MINSK BY` и `EVROOPT 45 GRODNO` дают один ключ.
        case merchantKey(String)
        /// Покупки вместе с возвратами либо прочие поступления.
        case merchantSide(FinanceCategory.Kind)
        case mccRange(ClosedRange<Int>)
        case amountSign(Sign)
        case account(Account.ID)
    }

    public var id: ID
    public var conditions: [Condition]
    public var categoryID: FinanceCategory.ID
    public var priority: Int
    public var origin: Origin

    /// Обстоятельства явного ответа. Счёт известен даже в превью нового банка.
    /// MCC может отсутствовать, это не означает согласия с любым будущим кодом.
    public struct Context: Hashable, Codable, Sendable {
        public let accountID: Account.ID
        public let mcc: Int?

        package init(_ transaction: FinanceTransaction) {
            accountID = transaction.accountID
            mcc = transaction.mcc
        }
    }

    /// Только ответ на «всегда так» создаёт подтверждение. Группа может включать
    /// несколько счетов. Исходные описания и типы остаются в самих операциях.
    public struct Confirmation: Hashable, Codable, Sendable {
        public let keyVersion: Int
        public let contexts: Set<Context>

        package init(keyVersion: Int, contexts: Set<Context>) {
            self.keyVersion = keyVersion
            self.contexts = contexts
        }
    }

    /// У старых правил известны точный ключ и автор, но нет снимка счетов и MCC.
    public var confirmation: Confirmation?

    /// Версия ключа после штатных миграций старых баз. Неизвестную версию
    /// нельзя автоматически трактовать как текущую.
    package var keyVersion: Int { confirmation?.keyVersion ?? RuleMerchantKey.legacyVersion }

    public init(
        id: ID = ID(),
        conditions: [Condition],
        categoryID: FinanceCategory.ID,
        priority: Int = 0,
        origin: Origin,
        confirmation: Confirmation? = nil
    ) {
        self.id = id
        self.conditions = conditions
        self.categoryID = categoryID
        self.priority = priority
        self.origin = origin
        self.confirmation = confirmation
    }

    /// Проверяет условия и надёжность совпавшего имени. Совместимость с историей,
    /// другими правилами и MCC проверяет движок категоризации.
    public func matches(_ transaction: FinanceTransaction) -> Bool {
        matches(transaction) { MerchantNormalizer.key(transaction.merchantRaw) }
    }

    /// Переданный ключ соответствует правилам без условия стороны. Признак
    /// отдельного сервиса сохраняем и для них, даже если его убрал нормализатор.
    public func matches(_ transaction: FinanceTransaction, merchantKey: () -> String) -> Bool {
        let description = RuleMerchantDescription(transaction)
        let identity = description.identity(originalKey: merchantKey())
        if origin == .user, case .channel = identity { return false }
        let scopedKey = { identity.scopedKey }
        return matches(
            description.transaction, merchantKey: { identity.unscopedKey },
            scopedKey: scopedKey, side: transaction.merchantSide
        ) && hasReliableKey(for: description.transaction, scopedKey: scopedKey)
    }

    /// Движок отличает отсутствие совпадения от совпадения по слабому ключу.
    /// Во втором случае нужен вопрос пользователю даже при наличии встроенной категории.
    package func hasReliableKey(for transaction: FinanceTransaction, scopedKey: () -> String) -> Bool {
        conditions.allSatisfy { $0.hasReliableKey(for: transaction, scopedKey: scopedKey) }
    }

    private var usesMerchantSide: Bool {
        conditions.contains { condition in
            if case .merchantSide = condition { return true }
            return false
        }
    }

    /// Описание уже отделено от заголовка платежа, оба ключа учитывают сервис.
    /// У старых правил без стороны ключ содержит исходные слова «refund»
    /// или «покупки». Такое совпадение требует проверки через hasReliableKey.
    package func matches(
        _ transaction: FinanceTransaction, merchantKey: () -> String, scopedKey: () -> String, side: FinanceCategory.Kind
    ) -> Bool {
        if side == .expense, !transaction.amount.isNegative, conditions.contains(.amountSign(.positive)),
           !conditions.contains(.merchantSide(.expense)) {
            // До появления сторон «ключ + плюс» означал правило для поступлений.
            return false
        }
        return !conditions.isEmpty && conditions.allSatisfy { condition in
            if case .merchantKey(let saved) = condition, confirmation != nil {
                let key = usesMerchantSide ? scopedKey() : merchantKey()
                return !saved.isEmpty && RuleMerchantKey.canonical(key) == RuleMerchantKey.canonical(saved.lowercased())
            }
            return condition.matches(transaction, merchantKey: {
                usesMerchantSide ? scopedKey() : merchantKey()
            }, side: side)
        }
    }
}

extension CategoryRule.Condition {
    /// Сопоставляет отдельный признак. Уточнение сервиса из исходного описания
    /// сохраняет силу и при совпадении по отредактированному названию.
    public func matches(_ transaction: FinanceTransaction) -> Bool {
        matches(transaction) { MerchantNormalizer.key(transaction.merchantRaw) }
    }

    /// Для одиночного условия применяем тот же разбор, что и для всего правила.
    public func matches(_ transaction: FinanceTransaction, merchantKey: () -> String) -> Bool {
        let description = RuleMerchantDescription(transaction)
        let identity = description.identity(originalKey: merchantKey())
        return matches(description.transaction, merchantKey: {
            identity.unscopedKey
        }, side: transaction.merchantSide) && hasReliableKey(for: description.transaction) {
            identity.scopedKey
        }
    }

    fileprivate func hasReliableKey(for transaction: FinanceTransaction, scopedKey: () -> String) -> Bool {
        guard case .merchantKey(let saved) = self else { return true }
        return RuleMerchantKey.isReliableMatch(
            saved: saved.lowercased(), current: scopedKey(), raw: transaction.merchantRaw
        )
    }

    fileprivate func matches(
        _ transaction: FinanceTransaction, merchantKey: () -> String, side: FinanceCategory.Kind
    ) -> Bool {
        switch self {
        case .merchantContains(let text):
            (transaction.merchantNormalized.localizedCaseInsensitiveContains(text)
                || transaction.merchantRaw.localizedCaseInsensitiveContains(text))
                && !RuleMerchantKey.isBankService(of: text.lowercased(), raw: transaction.merchantRaw)
        case .merchantEquals(let text):
            transaction.merchantNormalized.caseInsensitiveCompare(text) == .orderedSame
                && !RuleMerchantKey.isBankService(of: text.lowercased(), raw: transaction.merchantRaw)
        case .merchantWord(let word):
            (Self.containsWord(word, in: transaction.merchantNormalized)
                || Self.containsWord(word, in: transaction.merchantRaw))
                && !RuleMerchantKey.isBankService(of: word.lowercased(), raw: transaction.merchantRaw)
        case .merchantKey(let key):
            !key.isEmpty && merchantKey() == key.lowercased()
        case .merchantSide(let expected):
            !transaction.amount.isZero && side == expected
        case .mccRange(let range):
            transaction.mcc.map(range.contains) ?? false
        case .amountSign(.negative):
            transaction.amount.isNegative
        case .amountSign(.positive):
            !transaction.amount.isNegative && !transaction.amount.isZero
        case .account(let id):
            transaction.accountID == id
        }
    }

    /// Слово окружено не буквами и не цифрами (или краями строки).
    static func containsWord(_ word: String, in text: String) -> Bool {
        func isWordCharacter(_ character: Character?) -> Bool {
            character.map { $0.isLetter || $0.isNumber } ?? false
        }
        var searchRange = text.startIndex..<text.endIndex
        while let found = text.range(of: word, options: .caseInsensitive, range: searchRange) {
            let before = found.lowerBound == text.startIndex ? nil : text[text.index(before: found.lowerBound)]
            let after = found.upperBound == text.endIndex ? nil : text[found.upperBound]
            if !isWordCharacter(before), !isWordCharacter(after) { return true }
            searchRange = text.index(after: found.lowerBound)..<text.endIndex
        }
        return false
    }
}
