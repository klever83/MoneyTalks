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

    static func money(_ text: String) -> Money? {
        guard let match = text.wholeMatch(of: /(.+) ([A-Z]{3})/),
              let value = decimal(String(match.1)) else { return nil }
        return Money(value, currency: Currency(code: String(match.2)))
    }
}
