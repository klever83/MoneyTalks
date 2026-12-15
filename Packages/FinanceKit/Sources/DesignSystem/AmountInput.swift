import Domain
import Foundation

/// Сумма, введённая с клавиатуры. Строка, а не `TextField(value:format:)`: тот обновляет значение
/// только при подтверждении ввода, а у `.decimalPad` нет Return (#35).
public enum AmountInput {
    /// `12`, `12,5`, `1 250.40` с точкой или запятой и пробелами между разрядами.
    /// Допустимая дробная часть определяется валютой. Отрицательный остаток
    /// кредитной карты возможен только при `allowsNegative`. Для суммы,
    /// которая при сохранении изменила бы знак или величину, возвращает `nil`.
    public static func parse(_ text: String, allowsNegative: Bool = false, currency: Currency = .byn) -> Decimal? {
        money(text, currency: currency, allowsNegative: allowsNegative)?.decimalValue
    }

    /// Общее сообщение для недопустимой точности, формата и слишком большого числа.
    package static var invalidMessage: String {
        String(localized: "Проверьте сумму и число знаков после запятой.")
    }

    package static func money(_ text: String, currency: Currency, allowsNegative: Bool = false) -> Money? {
        var text = text.trimmingCharacters(in: .whitespaces)
        text.removeAll { $0 == " " || $0 == "\u{00A0}" || $0 == "\u{202F}" }
        text = text.replacingOccurrences(of: ",", with: ".")
        // Минус с клавиатуры iOS иногда приходит как «−» (U+2212).
        var isNegative = false
        if allowsNegative, let first = text.first, first == "-" || first == "\u{2212}" {
            isNegative = true
            text.removeFirst()
        }
        // Decimal принимает и числовой префикс. Смешанный ввод вроде «1٢»
        // нельзя молча превратить в единицу, поэтому проверяем все цифры.
        guard text.wholeMatch(of: /[0-9]+(?:\.[0-9]{0,4})?|\.[0-9]{1,4}/) != nil else { return nil }
        if let dot = text.firstIndex(of: "."), text[dot...].count - 1 > currency.minorUnitDigits { return nil }
        if text.hasPrefix(".") { text = "0" + text }
        guard let value = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        return Money(exactly: isNegative ? -value : value, currency: currency)
    }

    /// Модуль суммы без разделителей разрядов. Знак в карточке операции задаёт переключатель.
    public static func text(for value: Decimal, locale: Locale = .current) -> String {
        signedText(for: value < 0 ? -value : value, locale: locale)
    }

    /// Остаток со знаком для редактирования с десятичным разделителем выбранного региона.
    /// Сохраняем точность Decimal и цифры без группировки, чтобы `parse` мог прочитать текст обратно.
    /// Для регионов с разделителем, отличным от запятой и точки, оставляем допустимую точку.
    public static func signedText(for value: Decimal, locale: Locale = .current) -> String {
        let text = "\(value)"
        return locale.decimalSeparator == "," ? text.replacingOccurrences(of: ".", with: ",") : text
    }
}
