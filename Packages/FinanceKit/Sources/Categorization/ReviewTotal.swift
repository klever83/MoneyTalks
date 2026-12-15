import Domain
import Foundation

/// Итог по одной валюте для разбора. Любая операция помещается в Money,
/// но сумма массива из Int64 и модуль минимального списания требуют Int128.
/// Даже для Int.max строк модуль суммы меньше 2⁶³ × 2⁶³.
public struct ReviewTotal: Equatable, Sendable {
    /// Точная сумма в минимальных единицах, без округления отдельных операций.
    public let minorUnits: Int128
    /// Валюта счёта у всех слагаемых одна.
    public let currency: Currency

    /// Представление для компонентов, принимающих только Money. За пределами Int64
    /// итог остаётся доступен через minorUnits и decimalValue.
    public var money: Money? {
        Int64(exactly: minorUnits).map { Money(minorUnits: $0, currency: currency) }
    }

    /// Преобразуем только итог. Все возможные здесь целые значения содержат
    /// не более 38 десятичных цифр и точно представимы в Decimal.
    public var decimalValue: Decimal {
        if let money { return money.decimalValue }
        // У Decimal нет инициализатора из Int128. При модуле меньше 2¹²⁶
        // обе части со знаком точно помещаются в Int64.
        let base = UInt64(1) << 63
        let (high, low) = minorUnits.quotientAndRemainder(dividingBy: Int128(base))
        let units = Decimal(Int64(high)) * Decimal(base) + Decimal(Int64(low))
        return units * Money(minorUnits: 1, currency: currency).decimalValue
    }

    /// Для подтверждения списаний показываем модуль, в том числе для Int64.min.
    package var negated: Self { Self(minorUnits: -minorUnits, currency: currency) }

    /// Считаем в валюте счёта. Знак сохраняем, поэтому возврат уменьшает сумму группы.
    static func grouped(_ items: [FinanceTransaction]) -> [Self] {
        var sums: [Currency: Int128] = [:]
        for item in items {
            sums[item.amount.currency, default: 0] += Int128(item.amount.minorUnits)
        }
        return sums.map { Self(minorUnits: $0.value, currency: $0.key) }
    }
}

extension Array where Element == ReviewTotal {
    /// Прежний интерфейс групп не должен выдавать частичную сумму при переполнении.
    var moneyTotals: [Money] {
        let values = compactMap(\.money)
        return values.count == count ? values : []
    }
}
