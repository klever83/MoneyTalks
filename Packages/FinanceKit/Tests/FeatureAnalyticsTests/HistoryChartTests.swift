import Analytics
import Domain
@testable import FeatureAnalytics
import SwiftUI
import Testing

@Suite("Обзор: график расходов")
@MainActor
struct HistoryChartTests {
    @Test("Область касания охватывает все шесть месяцев по всей высоте и исключает поля")
    func chartHitTesting() {
        let size = CGSize(width: 300, height: 150)
        func index(_ x: CGFloat, _ y: CGFloat) -> Int? {
            HistoryChart.index(at: CGPoint(x: x, y: y), in: size, count: 6)
        }
        #expect(index(0, 0) == 0 && index(300, 150) == 5)
        for column in 0..<6 {
            let x = CGFloat(column * 50)
            #expect(index(x + 1, 149) == column && index(x + 49, 1) == column)
        }
        #expect(index(-1, 50) == nil && index(301, 50) == nil)
        #expect(index(100, -1) == nil && index(100, 151) == nil)
        #expect(HistoryChart.index(at: .zero, in: .zero, count: 6) == nil)
        #expect(HistoryChart.index(at: .zero, in: size, count: 0) == nil)
    }

    @Test("Подпись не сдвигает график при выборе другого месяца", arguments: ["ru_BY", "en_US"])
    func layout(locale: String) throws {
        let months = Totals.months(endingAt: Date(timeIntervalSince1970: 1_773_576_000), count: 6).map(\.start)
        let history = zip(months, [0, 100, 1, 25_643, 570, Int64.max]).map { month, units in
            MonthlyExpense(month: month, expense: Money(minorUnits: units, currency: .usd), isIncomplete: units == .max)
        }
        func size(index: Int, scheme: ColorScheme, type: DynamicTypeSize) throws -> CGSize {
            let chart = HistoryChart(history: history, selected: months[index]) { _ in }
                .frame(width: 260)
                .environment(\.locale, Locale(identifier: locale))
                .environment(\.colorScheme, scheme)
                .environment(\.dynamicTypeSize, type)
            var measured: CGSize?
            ImageRenderer(content: chart).render { size, _ in measured = size }
            return try #require(measured)
        }
        for scheme in [ColorScheme.light, .dark] {
            for type in [DynamicTypeSize.large, .accessibility5] {
                let first = try size(index: 0, scheme: scheme, type: type)
                let last = try size(index: 5, scheme: scheme, type: type)
                #expect(first.width == 260 && first.height > 180)
                #expect(first == last)
            }
        }
    }
}
