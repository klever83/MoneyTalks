import Domain
import Foundation
import StatementImport

/// В этих выписках разряды отделяются пробелами по три цифры. Точка и запятая
/// обозначают только дробную часть, поэтому «1,234» нельзя округлять до 1,23.
enum StatementAmount {
    static func decimal(_ text: String) -> Decimal? {
        guard text.wholeMatch(of: /-?(?:[0-9]+|[0-9]{1,3}(?: [0-9]{3})+)(?:[.,][0-9]{1,2})?/) != nil else {
            return nil
        }
        return AmountParser.decimal(from: text)
    }

    /// В узких колонках БНБ и Беларусбанка после разделителя копейки могут перейти
    /// на новую строку. Между целыми числами пробел сохраняем для проверки разрядов.
    static func wrappedDecimal(_ text: String) -> Decimal? {
        guard let match = text.wholeMatch(of: /([+−-]?) ?([0-9][0-9 ]*(?:[.,] ?[0-9]{1,2})?)/) else { return nil }
        let number = match.2.replacingOccurrences(of: ". ", with: ".").replacingOccurrences(of: ", ", with: ",")
        return decimal((match.1 == "-" || match.1 == "−" ? "-" : "") + number)
    }

    /// Подстановка нуля, смена знака или округление изменили бы отпечаток операции.
    /// При распознанном числе вне диапазона отклоняем весь файл до превью,
    /// включая случаи, когда ошибка касается только исходной валюты или остатка.
    static func checked(_ value: Decimal, currency: Currency) throws(ParseError) -> Money {
        guard let amount = Money(exactly: value, currency: currency) else { throw .amountOutOfRange }
        return amount
    }

    /// Отсутствие остатка допустимо. Распознанное значение должно быть точным.
    static func balance(_ value: Decimal?, currency: Currency) throws(ParseError) -> Money? {
        guard let value else { return nil }
        return try checked(value, currency: currency)
    }

    /// В сводке Приорбанка каждая денежная колонка заканчивается дробной частью.
    /// Накапливаем отдельный знак и разряды тысяч до слова с разделителем.
    /// Проверка целой колонки исключает обрезание «1.000,50» до «1.000».
    static func priorColumns(_ text: String) throws(ParseError) -> [Decimal] {
        var words = text.split(whereSeparator: \.isWhitespace)
        if let last = words.last, last.wholeMatch(of: /[A-Z]{3}/) != nil { words.removeLast() }
        var result: [Decimal] = []
        var parts: [Substring] = []
        for word in words {
            guard word.wholeMatch(of: /[0-9+−‒–—﹣－.,-]+/) != nil else { return [] }
            parts.append(word)
            guard word.contains(/[.,]/) else { continue }
            let raw = parts.joined(separator: " ")
            guard raw.wholeMatch(of: /(?:[+−‒–—﹣－-] ?)?(?:[0-9]+|[0-9]{1,3}(?: [0-9]{3})+|[0-9]{1,3}(?:,[0-9]{3})+|[0-9]{1,3}(?:\.[0-9]{3})+)[.,][0-9]{1,2}/) != nil,
                  let amount = AmountParser.decimal(from: raw) else { throw .amountOutOfRange }
            result.append(amount)
            parts.removeAll(keepingCapacity: true)
        }
        // Незаконченное число не даёт сдвинуть соседнюю колонку на его место.
        return parts.isEmpty ? result : []
    }

    /// Отсутствие дополнительной колонки допустимо. Если банк явно указал сумму
    /// в другой валюте, молча терять её при записи операции нельзя.
    static func money(
        _ text: String, wrapped: Bool = false, originalFor account: Currency? = nil
    ) throws(ParseError) -> Money? {
        guard let match = text.wholeMatch(of: /(.+?) ?([A-Z]{3})/) else { return nil }
        let currency = Currency(code: String(match.2))
        let number = String(match.1)
        guard let value = wrapped ? wrappedDecimal(number) : decimal(number) else {
            if let account, account != currency, number.contains(where: \.isNumber) { throw .amountOutOfRange }
            return nil
        }
        let result = try checked(value, currency: currency)
        return account == currency ? nil : result
    }
}
