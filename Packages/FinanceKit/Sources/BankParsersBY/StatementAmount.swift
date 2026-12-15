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

    static func money(_ text: String) throws(ParseError) -> Money? {
        guard let match = text.wholeMatch(of: /(.+) ([A-Z]{3})/),
              let value = decimal(String(match.1)) else { return nil }
        return try checked(value, currency: Currency(code: String(match.2)))
    }
}
