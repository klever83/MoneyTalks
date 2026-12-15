import Domain
import SwiftUI
import Testing
@testable import DesignSystem

@Suite("Адаптация финансовых строк")
@MainActor
struct FinanceRowTests {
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

    /// Проверяем фактическую высоту представления. При нехватке ширины строка
    /// должна расти, иначе сумма или подпись валюты окажется поверх названия.
    @Test("На узком экране сумма получает свою строку, при крупном шрифте доступна полная подпись")
    func narrowLayout() throws {
        func height(_ width: CGFloat, _ size: DynamicTypeSize) throws -> Int {
            let view = FinanceRow(
                title: Text(verbatim: "Название длинного счёта •• 1234"),
                detail: Text(verbatim: "Карта"), symbol: "creditcard"
            ) {
                Text(verbatim: "−12 345,67 BYN").monospacedDigit()
            }
            .environment(\.dynamicTypeSize, size)
            .frame(width: width)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            return try #require(renderer.cgImage).height
        }
        let wide = try height(660, .large)
        let narrow = try height(252, .large)
        #expect(wide > 0)
        #expect(narrow > wide)
        #expect(try height(252, .accessibility5) > wide)
    }
}
