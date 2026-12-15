import Foundation

/// Счёт: карта, текущий счёт, вклад или наличные.
public struct Account: Identifiable, Hashable, Codable, Sendable {
    public typealias ID = Identifier<Account>

    public enum Kind: String, Codable, Sendable, CaseIterable {
        case card, current, savings, cash
    }

    public var id: ID
    public var name: String
    public var kind: Kind
    public var currency: Currency
    /// Идентификатор банка из реестра парсеров, например `by.belarusbank`. У наличных — `nil`.
    public var bankID: String?
    /// Последние цифры карты или счёта для сопоставления с выпиской, например `•• 1234`.
    public var maskedNumber: String?
    public var openingBalance: Money
    public var createdAt: Date
    public var updatedAt: Date
    public var deletedAt: Date?

    public init(
        id: ID = ID(),
        name: String,
        kind: Kind,
        currency: Currency,
        bankID: String? = nil,
        maskedNumber: String? = nil,
        openingBalance: Money? = nil,
        createdAt: Date = .now,
        updatedAt: Date = .now,
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.currency = currency
        self.bankID = bankID
        self.maskedNumber = maskedNumber
        self.openingBalance = openingBalance ?? .zero(currency)
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
    }
}

public extension Account {
    /// Счёт с таким начальным остатком, чтобы текущий остаток стал `target`.
    /// Операции не меняются: оборот по ним — разница между `current` и прежним начальным остатком.
    /// - Parameters:
    ///   - target: остаток, который пользователь видит в банке.
    ///   - current: текущий остаток по данным приложения.
    /// - Throws: `MoneyError.currencyMismatch` при разных валютах или `MoneyError.outOfRange`,
    ///   если целевой или вычисленный начальный остаток нельзя сохранить в копии.
    func withCurrentBalance(_ target: Money, current: Money) throws(MoneyError) -> Account {
        guard current.currency == openingBalance.currency else {
            throw .currencyMismatch(current.currency, openingBalance.currency)
        }
        guard target.currency == current.currency else { throw .currencyMismatch(target.currency, current.currency) }
        let turnover = Int128(current.minorUnits) - Int128(openingBalance.minorUnits)
        guard Money.canStore(target.minorUnits),
              let initial = Int64(exactly: Int128(target.minorUnits) - turnover),
              Money.canStore(initial) else { throw .outOfRange }
        var account = self
        account.openingBalance = Money(minorUnits: initial, currency: target.currency)
        return account
    }
}

/// Правка из открытой формы. Поля, которые пользователь не менял, берём из базы.
public struct AccountEdit: Sendable {
    /// Снимок при открытии или после явного подтверждения новых данных в форме.
    public let original: Account
    private let name: String?
    private let kind: Account.Kind?
    /// Остаток до первого ввода и желаемая сумма. При переименовании сверка операций не нужна.
    public let balance: (from: Money, to: Money)?

    /// Пустое поле и повтор показанной суммы не считаются исправлением остатка.
    public init(original: Account, name: String, kind: Account.Kind, balance: (from: Money, to: Money)? = nil) {
        self.original = original
        self.name = name == original.name ? nil : name
        self.kind = kind == original.kind ? nil : kind
        self.balance = balance.flatMap { $0.from == $0.to ? nil : $0 }
    }

    /// Совместимы независимые изменения. Остаток зависит и от начальной суммы, и от операций.
    /// Смена валюты или удаление всегда требуют выхода из старого редактора.
    public func conflicts(with current: Account, balance currentBalance: Money?) -> Bool {
        guard current.id == original.id, original.deletedAt == nil, current.deletedAt == nil,
              current.currency == original.currency else { return true }
        if let name, current.name != original.name, current.name != name { return true }
        if let kind, current.kind != original.kind, current.kind != kind { return true }
        guard let balance else { return false }
        return current.openingBalance != original.openingBalance || currentBalance != balance.from
            || balance.from.currency != current.currency || balance.to.currency != current.currency
    }

    /// Применяет правку целиком к свежей строке. Репозиторий вызывает внутри транзакции записи.
    public func applying(to current: Account, balance currentBalance: Money?) throws -> Account {
        guard !conflicts(with: current, balance: currentBalance) else { throw AccountEditError.changed }
        var result = current
        if let name { result.name = name }
        if let kind { result.kind = kind }
        if let balance {
            result = try result.withCurrentBalance(balance.to, current: balance.from)
        }
        return result
    }
}

/// Правка или подтверждение удаления относится к устаревшим данным.
public enum AccountEditError: Error, Equatable, Sendable {
    case changed
}
