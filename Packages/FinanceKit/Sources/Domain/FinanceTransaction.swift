import Foundation

/// Снимок решения правила. Одно пользовательское правило со временем может сменить категорию.
public struct CategoryEvidence: Hashable, Codable, Sendable {
    /// Основание автоматического выбора. Вариант `user` означает, что
    /// сработало пользовательское правило. Ручной выбор закрепляет категорию.
    public enum Reason: String, Codable, Sendable {
        case user, bankFee, merchant, mcc, keyword
    }

    public let categoryID: FinanceCategory.ID
    public let reason: Reason
    public let ruleID: CategoryRule.ID?
    public let rulesVersion: Int?
    /// Версия ключа правила мерчанта, независимо от версии встроенного справочника.
    public let merchantKeyVersion: Int?
    /// true — пользователь ответил за показанные операции, false — сработало правило.
    /// У старых снимков признак неизвестен. Разовый ручной выбор хранится в categoryLocked.
    public let userConfirmed: Bool?

    package init(
        categoryID: FinanceCategory.ID, reason: Reason, ruleID: CategoryRule.ID?, rulesVersion: Int?,
        merchantKeyVersion: Int? = nil, userConfirmed: Bool? = nil
    ) {
        self.categoryID = categoryID
        self.reason = reason
        self.ruleID = ruleID
        self.rulesVersion = rulesVersion
        self.merchantKeyVersion = merchantKeyVersion
        self.userConfirmed = userConfirmed
    }
}

/// Операция, меняющая остаток одного счёта на величину ``amount``.
///
/// Сумма в валюте покупки служит для сверки. При переводе между своими
/// счетами каждая сторона меняет остаток своего счёта. В доходах и расходах
/// такие движения не участвуют, даже если вторая сторона пока неизвестна.
public struct FinanceTransaction: Identifiable, Hashable, Codable, Sendable {
    public typealias ID = Identifier<FinanceTransaction>

    /// Для обычной операции начальное значение определяется знаком суммы.
    /// В аналитике возврат с категорией расхода уменьшает расходы, даже когда
    /// положительное зачисление сохранилось с типом `income`.
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case expense, income, transfer
    }

    public enum Source: String, Codable, Sendable {
        case manual, imported
    }

    public var id: ID
    public var accountID: Account.ID
    /// Момент операции для отбора по периоду и сортировки истории.
    public var bookedAt: Date
    /// Дата проведения по счёту, если она известна из выписки. Датой операции остаётся `bookedAt`.
    public var postedAt: Date?
    /// Сумма в валюте счёта со знаком: расход отрицательный.
    public var amount: Money
    /// Сумма в валюте покупки, если она отличается от валюты счёта.
    public var originalAmount: Money?
    /// Исходное описание для показа и сверки. Может содержать персональные
    /// данные, поэтому в тестовых примерах и диагностике используйте замену.
    public var merchantRaw: String
    public var merchantNormalized: String
    /// Код из самой строки выписки. Проведение без MCC не получает код холда.
    public var mcc: Int? {
        didSet { if let mcc, let confirmedHoldMCC, mcc != confirmedHoldMCC { clearHoldContext() } }
    }
    /// Признак канала относится к платежу и переживает смену категории.
    /// При неизвестном названии запрещаем обучение и общий вопрос анкеты.
    package struct HoldChannel: Codable, Hashable, Sendable {
        package let key: String?
    }
    package var holdChannel: HoldChannel?

    /// Отпечаток не различает границы слов. Если при проведении пропал
    /// признак канала, сохраняем только его, без назначения и без MCC.
    package mutating func retainChannel(from hold: Self) {
        guard case .channel(let key) = RuleMerchantDescription(hold).identity(for: .holdMatching) else { return }
        if case .channel = RuleMerchantDescription(self).identity(for: .holdMatching) { return }
        holdChannel = HoldChannel(key: key)
    }

    /// Исходные данные подтверждения нужны только для поиска противоречий.
    /// Границы слов входят в ключ продавца, хотя отпечаток их игнорирует.
    /// Не подменяем ими описание, MCC или отпечаток проведения.
    private var confirmedHoldMerchant: String?
    package private(set) var confirmedHoldMCC: Int?
    /// При смене категории прежнее объяснение автоматического выбора теряет силу.
    public var categoryID: FinanceCategory.ID? {
        didSet {
            if categoryID != oldValue { categoryEvidence = nil }
            if categoryID == nil { clearHoldContext() }
        }
    }
    /// Категорию выбрал пользователь: правила её больше не трогают.
    public var categoryLocked: Bool {
        didSet {
            if categoryLocked { categoryEvidence = nil }
            if oldValue && !categoryLocked { clearHoldContext() }
        }
    }
    public var kind: Kind {
        didSet {
            if kind == .transfer {
                categoryEvidence = nil
                clearHoldContext()
            }
        }
    }
    /// Основание назначения по правилу, включая ответ в анкете.
    public private(set) var categoryEvidence: CategoryEvidence?

    /// Разовый выбор (включая снятие категории) и прямой ответ «всегда так»
    /// защищают саму операцию. Срабатывание того же правила на другой строке
    /// не означает, что пользователь подтвердил и её.
    package var hasUserCategoryDecision: Bool {
        categoryLocked || categoryEvidence?.userConfirmed == true
    }

    /// Автоматическая связь меняет тип операции и снимает категорию. План,
    /// применение готовой пары и запись в базе проверяют один и тот же запрет,
    /// в том числе для ответа «всегда так» после удаления самого правила.
    package var canLinkAutomatically: Bool {
        deletedAt == nil && !isPending && transferPairID == nil && !transferDeclined
            && !hasUserCategoryDecision && !amount.isZero
    }

    /// Код для поиска противоречий в истории. Для проверки условий правила
    /// и подтверждения будущих операций используем только исходное поле mcc.
    package var historyMCC: Int? {
        mcc ?? (hasUserCategoryDecision ? confirmedHoldMCC : nil)
    }

    /// При проведении и повторном выборе в превью берём контекст из того же
    /// сопоставленного холда. Промежуточное снятие категории очищает его
    /// у проведения. Автоназначение холда не становится подтверждением.
    package mutating func retainDecisionContext(from hold: Self) {
        guard hold.hasUserCategoryDecision, hold.categoryID != nil else { return }
        retainHoldMCC(hold.mcc, merchantRaw: hold.merchantRaw)
    }

    /// Сохраняем исходную пару «описание и MCC», если проведение отличается.
    /// Отсутствие MCC у холда тоже существенно, если банк позже прислал код
    /// наличных. Несовместимые известные коды не доказывают замену холда.
    package mutating func retainHoldMCC(_ code: Int?, merchantRaw original: String? = nil) {
        guard !isPending, kind != .transfer, categoryID != nil, hasUserCategoryDecision else { return }
        if let mcc, let code, code != mcc { return }
        let name = original ?? merchantRaw
        guard name != merchantRaw || code != mcc else { return }
        confirmedHoldMerchant = name
        confirmedHoldMCC = code
    }

    /// Восстанавливаем контекст для обычной проверки имени, стороны и канала.
    /// Снимок не образует отдельную операцию и не позволяет обучить правило.
    package var holdDecisionSource: Self? {
        guard hasUserCategoryDecision, categoryID != nil,
              confirmedHoldMerchant != nil || confirmedHoldMCC != nil else { return nil }
        var original = self
        original.clearHoldContext()
        original.merchantRaw = confirmedHoldMerchant ?? merchantRaw
        original.merchantNormalized = original.merchantRaw
        original.mcc = confirmedHoldMCC
        return original
    }

    private mutating func clearHoldContext() {
        confirmedHoldMerchant = nil
        confirmedHoldMCC = nil
    }

    /// Общий идентификатор двух сторон перевода между своими счетами.
    public var transferPairID: UUID?
    /// Явный отказ от перевода сохраняется при проведении холда. Автоматический
    /// поиск пар, своих переводов и снятий наличных учитывает это решение.
    public var transferDeclined: Bool
    public var note: String
    public var source: Source
    public var importBatchID: UUID?
    /// Партия, которая заменила или сняла холд. Действующие операции и
    /// операции, удалённые вручную, не доказывают такую связь.
    package var supersededByBatchID: UUID?
    public var fingerprint: String?
    /// Операция ещё в обработке у банка (холд): при проведении следующий импорт заменит её проведённой.
    /// В остатке счёта учитывается, как и проведённая.
    public var isPending: Bool
    public var createdAt: Date
    public var updatedAt: Date
    public var deletedAt: Date?

    public init(
        id: ID = ID(),
        accountID: Account.ID,
        bookedAt: Date,
        postedAt: Date? = nil,
        amount: Money,
        originalAmount: Money? = nil,
        merchantRaw: String,
        merchantNormalized: String? = nil,
        mcc: Int? = nil,
        categoryID: FinanceCategory.ID? = nil,
        categoryLocked: Bool = false,
        kind: Kind? = nil,
        transferPairID: UUID? = nil,
        transferDeclined: Bool = false,
        note: String = "",
        source: Source,
        importBatchID: UUID? = nil,
        fingerprint: String? = nil,
        isPending: Bool = false,
        createdAt: Date = .now,
        updatedAt: Date = .now,
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.accountID = accountID
        self.bookedAt = bookedAt
        self.postedAt = postedAt
        self.amount = amount
        self.originalAmount = originalAmount
        self.merchantRaw = merchantRaw
        self.merchantNormalized = merchantNormalized ?? merchantRaw
        self.mcc = mcc
        self.categoryID = categoryID
        self.categoryLocked = categoryLocked
        self.kind = kind ?? (amount.isNegative ? .expense : .income)
        self.transferPairID = transferPairID
        self.transferDeclined = transferDeclined
        self.note = note
        self.source = source
        self.importBatchID = importBatchID
        self.fingerprint = fingerprint
        self.isPending = isPending
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }

    /// Явное решение «На свои счета» действует только для этой операции.
    /// При проведении холда сохраняем тот же выбор без создания пары или правила.
    package mutating func confirmOwnTransfer() {
        kind = .transfer
        categoryID = nil
        transferDeclined = false
    }

    /// Новый прямой ответ может заменить прежний. Автоматический пересчёт
    /// не заменяет подтверждение, даже если сработало то же правило.
    package func applying(_ evidence: CategoryEvidence) -> Self {
        guard !categoryLocked, kind != .transfer,
              evidence.userConfirmed == true || !hasUserCategoryDecision else { return self }
        var result = self
        result.categoryID = evidence.categoryID
        result.categoryEvidence = evidence
        return result
    }
}

public extension FinanceTransaction {
    /// Срок, после которого холд считается отменённым банком, если выписка за его дату его не содержит.
    static let holdExpiry: TimeInterval = 30 * 86_400

    /// Холд дольше `holdExpiry`: скорее всего, его так и не провели (или провели с другой суммой,
    /// например предавторизация на заправке), и он висит в остатке зря.
    func isStaleHold(now: Date = .now) -> Bool {
        isPending && deletedAt == nil && now.timeIntervalSince(bookedAt) >= Self.holdExpiry
    }
}
