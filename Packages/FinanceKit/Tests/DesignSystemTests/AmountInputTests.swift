import DesignSystem
import Domain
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

    @Test("Знак не теряется при вставке чисел у границы копеек")
    func exactRange() {
        let maximum = Decimal(Int64.max) / 100
        #expect(AmountInput.parse("92 233 720 368 547 758,07") == maximum)
        #expect(AmountInput.parse("−92233720368547758,07", allowsNegative: true) == -maximum)
        for text in ["92233720368547758,08", "184467440737095516.17", String(repeating: "9", count: 100)] {
            #expect(AmountInput.parse(text) == nil)
            #expect(AmountInput.parse("-" + text, allowsNegative: true) == nil)
        }
    }

    @Test("Сумма должна помещаться в точность выбранной валюты")
    func currencyDigits() {
        let noFraction = Currency(code: "JPY", minorUnitDigits: 0)
        let thousandths = Currency(code: "KWD", minorUnitDigits: 3)
        #expect(AmountInput.parse("0,1", currency: noFraction) == nil)
        #expect(AmountInput.parse("30", currency: noFraction) == 30)
        #expect(AmountInput.parse("0,100") == nil)
        #expect(AmountInput.money("0,001", currency: thousandths)?.minorUnits == 1)
        #expect(AmountInput.parse("9223372036854775.808", currency: thousandths) == nil)
        #expect(AmountInput.parse("1٢") == nil)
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
