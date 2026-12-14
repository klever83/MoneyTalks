import DesignSystem
import Foundation
import Testing

@Suite("Ввод суммы")
struct AmountInputTests {
    @Test("Запятая, точка и пробелы между разрядами")
    func parsesPositive() {
        #expect(AmountInput.parse("12") == 12)
        #expect(AmountInput.parse("12,5") == Decimal(string: "12.5"))
        #expect(AmountInput.parse("1 250.40") == Decimal(string: "1250.40"))
        #expect(AmountInput.parse(",5") == Decimal(string: "0.5"))
        #expect(AmountInput.parse("1.234") == nil)
        #expect(AmountInput.parse("") == nil)
    }

    @Test("Минус только там, где он разрешён")
    func parsesNegative() {
        #expect(AmountInput.parse("-12,5") == nil)
        #expect(AmountInput.parse("-12,5", allowsNegative: true) == Decimal(string: "-12.5"))
        #expect(AmountInput.parse("\u{2212}1 000", allowsNegative: true) == -1_000)
        #expect(AmountInput.parse("-", allowsNegative: true) == nil)
        #expect(AmountInput.parse("--1", allowsNegative: true) == nil)
    }

    @Test("Редактирование суммы сохраняет разделитель региона и знак остатка",
          arguments: ["ru_BY", "en_US", "ru_US", "en_BY"])
    func text(localeID: String) throws {
        let locale = Locale(identifier: localeID)
        let separator = try #require(locale.decimalSeparator)
        let value = Decimal(123456) / 100
        let amount = AmountInput.text(for: -value, locale: locale)
        let balance = AmountInput.signedText(for: -value, locale: locale)
        #expect(amount == "1234\(separator)56")
        #expect(balance == "-1234\(separator)56")
        #expect(AmountInput.parse(amount) == value)
        #expect(AmountInput.parse(balance, allowsNegative: true) == -value)
    }

    @Test("Текст поля можно прочитать без потери копеек и при другом разделителе")
    func roundTrip() {
        let value = Decimal(Int64.max) / 100
        for id in ["ru_BY", "en_US", "ar_EG"] {
            let text = AmountInput.signedText(for: value, locale: Locale(identifier: id))
            #expect(AmountInput.parse(text) == value)
        }
    }
}
