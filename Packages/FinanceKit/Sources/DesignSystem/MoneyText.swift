import Domain
import SwiftUI

extension Money {
    /// Форматирует сумму с точностью её минимальной единицы. Стандартная
    /// точность кода в локали могла бы превратить 0,001 BYN в видимый ноль.
    public func formatted(locale: Locale = .current) -> String {
        decimalValue.formatted(.currency(code: currency.code)
            .precision(.fractionLength(currency.minorUnitDigits)).locale(locale))
    }
}

/// Цвет зависит от роли суммы. Положительный остаток счёта ещё не означает доход.
public struct MoneyText: View {
    package enum Role: Sendable { case transaction, balance }

    enum Tone: Equatable {
        case regular, income, debt

        init(_ value: Money, role: Role) {
            switch role {
            case .transaction: self = value.isNegative || value.isZero ? .regular : .income
            case .balance: self = value.isNegative ? .debt : .regular
            }
        }
    }

    @Environment(\.colorScheme) private var scheme
    private let money: Money
    private let tone: Tone

    public init(_ money: Money) {
        self.init(money, role: .transaction)
    }

    package init(_ money: Money, role: Role) {
        self.money = money
        tone = Tone(money, role: role)
    }

    private var color: Color {
        switch tone {
        case .regular: .primary
        case .income: .income
        case .debt: FinanceTone.debt.color(in: scheme)
        }
    }

    public var body: some View {
        Text(money.formatted())
            .monospacedDigit()
            .foregroundStyle(color)
    }
}

extension Color {
    /// Базовый зелёный задаётся парой цветов AccentColor светлой и тёмной тем.
    public static let income = Color.accentColor
}

/// Предупреждение и долг всегда сопровождаются текстом или знаком минус.
/// Более тёмные оттенки для белого фона позволяют читать и мелкие подписи.
package enum FinanceTone: ShapeStyle {
    case debt, pending

    package func color(in scheme: ColorScheme) -> Color {
        switch (self, scheme) {
        case (.debt, .dark): Color(red: 1.0, green: 0.46, blue: 0.43)
        case (.debt, _): Color(red: 0.70, green: 0.10, blue: 0.14)
        case (.pending, .dark): Color(red: 1.0, green: 0.68, blue: 0.25)
        case (.pending, _): Color(red: 0.53, green: 0.27, blue: 0)
        }
    }

    package func resolve(in environment: EnvironmentValues) -> Color {
        color(in: environment.colorScheme)
    }
}
