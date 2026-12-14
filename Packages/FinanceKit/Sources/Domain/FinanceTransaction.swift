import Foundation

/// Снимок решения правила. Одно пользовательское правило со временем может сменить категорию.
public struct CategoryEvidence: Hashable, Codable, Sendable {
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

/// Операция по счёту.
///
/// Названо `FinanceTransaction`, а не `Transaction`, чтобы не конфликтовать с `SwiftUI.Transaction`.
public struct FinanceTransaction: Identifiable, Hashable, Codable, Sendable {
    public typealias ID = Identifier<FinanceTransaction>

    public enum Kind: String, Codable, Sendable, CaseIterable {
        case expense, income, transfer
    }

    public enum Source: String, Codable, Sendable {
        case manual, imported
    }

    public var id: ID
    public var accountID: Account.ID
    public var bookedAt: Date
    /// Дата проведения по счёту, если она известна из выписки. Датой операции остаётся `bookedAt`.
    public var postedAt: Date?
    /// Сумма в валюте счёта со знаком: расход отрицательный.
    public var amount: Money
    /// Сумма в валюте покупки, если она отличается от валюты счёта.
    public var originalAmount: Money?
    public var merchantRaw: String
    public var merchantNormalized: String
    public var mcc: Int?
    public var categoryID: FinanceCategory.ID? {
        didSet { if categoryID != oldValue { categoryEvidence = nil } }
    }
    /// Категорию выбрал пользователь: правила её больше не трогают.
    public var categoryLocked: Bool {
        didSet { if categoryLocked { categoryEvidence = nil } }
    }
    public var kind: Kind {
        didSet { if kind == .transfer { categoryEvidence = nil } }
    }
    /// Основание только для известного автоматического назначения.
    public private(set) var categoryEvidence: CategoryEvidence?
    /// Общий идентификатор двух сторон перевода между своими счетами.
    public var transferPairID: UUID?
    /// Пользователь отменил отметку перевода («Это не перевод»): автоматические правила
    /// (`OwnTransfers`, `TransferMatcher`) больше не делают операцию переводом.
    public var transferDeclined: Bool
    public var note: String
    public var source: Source
    public var importBatchID: UUID?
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

    package func applying(_ evidence: CategoryEvidence) -> Self {
        guard !categoryLocked, kind != .transfer else { return self }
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
