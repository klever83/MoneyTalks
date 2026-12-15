import Foundation

/// Ошибка расчёта или сохранения денежной суммы.
public enum MoneyError: Error, Equatable, Sendable {
    /// Сначала указана валюта исходной суммы, затем валюта слагаемого.
    case currencyMismatch(Currency, Currency)
    /// Сумма, её модуль или точность валюты вне допустимого для хранения диапазона.
    case outOfRange
}

/// Денежная сумма со знаком и валютой.
///
/// `Money(minorUnits: 125, currency: .byn)` представляет 1,25 BYN.
/// `Money(125, currency: .byn)` принимает целые рубли и хранит 12 500 копеек.
/// При чтении из базы передавайте сохранённые минимальные единицы напрямую.
public struct Money: Hashable, Codable, Sendable {
    public var minorUnits: Int64
    public var currency: Currency

    /// Для хранения нужны оба знака суммы. Модуль Int64.min не помещается в Int64,
    /// поэтому сравниваем напрямую, без abs или смены знака. Отсутствие суммы допустимо.
    package static func canStore(_ minorUnits: Int64?) -> Bool {
        minorUnits != Int64.min
    }

    /// Принимает уже округлённую сумму в минимальных единицах валюты.
    public init(minorUnits: Int64, currency: Currency) {
        self.minorUnits = minorUnits
        self.currency = currency
    }

    /// Переводит десятичное значение в минимальные единицы валюты.
    /// На середине между двумя значениями округляет от нуля. Например,
    /// 12,345 BYN даёт 1 235 копеек, а −12,345 BYN даёт −1 235 копеек.
    ///
    /// - Precondition: После округления число минимальных единиц помещается в `Int64`.
    public init(_ value: Decimal, currency: Currency) {
        var scaled = value * Money.scale(for: currency)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .plain)
        self.minorUnits = NSDecimalNumber(decimal: rounded).int64Value
        self.currency = currency
    }

    /// Точная сумма ручного ввода, без округления или усечения старших цифр.
    ///
    /// Проверяем диапазон до преобразования в Int64. В нём должны помещаться оба
    /// знака, поскольку форма расхода меняет знак, а при правке нужен модуль.
    /// Принимаем ту же точность валюты (0…4), что и проверка резервной копии.
    package init?(exactly value: Decimal, currency: Currency) {
        guard !value.isNaN, (0...4).contains(currency.minorUnitDigits) else { return nil }
        let limit = Decimal(Int64.max) / Self.scale(for: currency)
        guard value >= -limit, value <= limit else { return nil }
        self.init(value, currency: currency)
        guard decimalValue == value else { return nil }
    }

    /// Создаёт начальное значение для суммирования в выбранной валюте.
    public static func zero(_ currency: Currency) -> Money {
        Money(minorUnits: 0, currency: currency)
    }

    /// Значение в основных единицах валюты с учётом её точности.
    public var decimalValue: Decimal {
        Decimal(minorUnits) / Money.scale(for: currency)
    }

    public var isNegative: Bool { minorUnits < 0 }
    public var isZero: Bool { minorUnits == 0 }
    public var negated: Money { Money(minorUnits: -minorUnits, currency: currency) }
    public var absolute: Money { Money(minorUnits: abs(minorUnits), currency: currency) }

    /// Складывает две суммы в одной валюте без пересчёта по курсу.
    ///
    /// - Precondition: Сумма минимальных единиц помещается в `Int64`.
    /// - Throws: ``MoneyError/currencyMismatch(_:_:)``, если валюты различаются.
    public func adding(_ other: Money) throws(MoneyError) -> Money {
        guard other.currency == currency else {
            throw .currencyMismatch(currency, other.currency)
        }
        return Money(minorUnits: minorUnits + other.minorUnits, currency: currency)
    }

    /// Пересчитывает сумму по переданному курсу и округляет в целевой валюте.
    /// Если валюты совпадают, возвращает исходную сумму и игнорирует курс.
    ///
    /// - Parameter rate: Число единиц `target` за одну единицу исходной валюты.
    ///   Для котировки за 100 единиц предварительно разделите её на 100.
    public func converted(to target: Currency, rate: Decimal) -> Money {
        if target == currency { return self }
        return Money(decimalValue * rate, currency: target)
    }

    static func scale(for currency: Currency) -> Decimal {
        var result = Decimal(1)
        for _ in 0..<currency.minorUnitDigits { result *= 10 }
        return result
    }
}
