import Domain
import SwiftUI
import Testing
@testable import DesignSystem

@Suite("Адаптация финансовых строк")
@MainActor
struct FinanceRowTests {
    @Test("Ненулевая тысячная доля видна при нестандартной точности валюты")
    func fractionalUnits() {
        let amount = Money(minorUnits: 1, currency: Currency(code: "BYN", minorUnitDigits: 3))
        #expect(amount.formatted(locale: Locale(identifier: "en_US")).contains("0.001"))
    }

    @Test("Знак операции и знак остатка имеют разный смысл")
    func moneyTones() {
        let debit = Money(minorUnits: -1, currency: .byn)
        let zero = Money(minorUnits: 0, currency: .byn)
        let credit = Money(minorUnits: 1, currency: .byn)
        #expect(MoneyText.Tone(debit, role: .transaction) == .regular)
        #expect(MoneyText.Tone(debit, role: .balance) == .debt)
        #expect(MoneyText.Tone(credit, role: .transaction) == .income)
        #expect(MoneyText.Tone(credit, role: .balance) == .regular)
        #expect(MoneyText.Tone(zero, role: .transaction) == .regular)
        #expect(MoneyText.Tone(zero, role: .balance) == .regular)
    }

    /// Нужен только результат раскладки. Растеризация через cgImage требует
    /// графического устройства, которого может не быть на сервере сборки.
    private func height(of view: some View) throws -> CGFloat {
        var height: CGFloat?
        ImageRenderer(content: view).render { size, _ in
            height = size.height
        }
        return try #require(height)
    }

    @Test("При нехватке ширины сумма получает свою строку")
    func narrowLayout() throws {
        let row = FinanceRow(
            title: Text(verbatim: "Название длинного счёта •• 1234"),
            detail: Text(verbatim: "Карта")
        ) {
            Text(verbatim: "−12 345,67 BYN").monospacedDigit()
        }
        .environment(\.dynamicTypeSize, .large)
        let wide = try height(of: row.frame(width: 660))
        let narrow = try height(of: row.frame(width: 252))
        #expect(wide > 0)
        #expect(narrow > wide)
    }

    /// Обе колонки помещаются даже при крупном шрифте. Высота правой колонки
    /// больше текста слева, поэтому вырасти строка может только при переносе.
    @Test("Шрифт универсального доступа переносит сумму даже на широком экране")
    func largeTypeLayout() throws {
        let row = FinanceRow(title: Text(verbatim: "А"), detail: Text(verbatim: "Б")) {
            Color.primary.frame(width: 80, height: 200)
        }
        .frame(width: 1000)
        let regular = try height(of: row.environment(\.dynamicTypeSize, .large))
        let accessible = try height(of: row.environment(\.dynamicTypeSize, .accessibility5))
        #expect(regular == 200)
        #expect(accessible > regular)
    }
}
