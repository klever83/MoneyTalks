import Analytics
import Charts
import Domain
import SwiftUI
#if os(iOS)
import UIKit
#endif

struct MonthlyExpense {
    let month: Date
    let expense: Money
    let isIncomplete: Bool
}

struct HistoryChart: View {
    let history: [MonthlyExpense]
    let selected: Date
    let select: (Date) -> Void

    @Environment(\.locale) private var locale
    @State private var comparison: Date?

    private var highlighted: Date { comparison ?? selected }

    var body: some View {
        VStack(spacing: 8) {
            // Резервируем место под самую высокую подпись. При сравнении даже на
            // крупном шрифте область касания не съезжает из-под пальца.
            ZStack {
                ForEach(history, id: \.month) { item in
                    VStack(spacing: 2) {
                        Text(item.month, format: .dateTime.month(.wide).year())
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        amount(item).font(.headline).monospacedDigit()
                    }
                    .opacity(item.month == highlighted ? 1 : 0)
                }
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityHidden(true)

            Chart(history, id: \.month) { item in
                let label = item.month.formatted(.dateTime.month(.abbreviated).locale(locale))
                let active = item.month == highlighted
                BarMark(
                    x: .value("Месяц", label),
                    y: .value("Расходы", item.expense.chartValue),
                    width: .ratio(0.65)
                )
                .foregroundStyle(Color.accentColor.opacity(active ? 1 : 0.35))
                .cornerRadius(4)
                if active {
                    // У нулевого столбца тоже должно быть заметно выделение.
                    RuleMark(x: .value("Месяц", label))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .chartXScale(range: .plotDimension(padding: 0))
            .chartOverlay { proxy in
                GeometryReader { geometry in
                    if let anchor = proxy.plotFrame {
                        let plot = geometry[anchor]
                        touches(size: plot.size)
                            .frame(width: plot.width, height: plot.height)
                            .position(x: plot.midX, y: plot.midY)
                    }
                }
            }
            .frame(height: 180)
            .accessibilityRepresentation {
                HStack {
                    ForEach(history, id: \.month) { item in
                        Button { select(item.month) } label: {
                            Text(item.month, format: .dateTime.month(.wide).year())
                        }
                        .accessibilityValue(amount(item))
                        .accessibilityAddTraits(item.month == selected ? .isSelected : [])
                    }
                }
                .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 8)
        .onDisappear { comparison = nil }
    }

    private func amount(_ item: MonthlyExpense) -> Text {
        let money = item.expense
        let value = money.decimalValue.formatted(.currency(code: money.currency.code)
            .presentation(.isoCode).precision(.fractionLength(money.currency.minorUnitDigits)).locale(locale))
        return item.isIncomplete ? Text("Неполный итог · \(value)") : Text(value)
    }

    /// Шкала X разбита на равные интервалы независимо от длины месяца и высоты столбца.
    static func index(at point: CGPoint, in size: CGSize, count: Int) -> Int? {
        guard count > 0, size.width > 0, size.height > 0,
              (0...size.width).contains(point.x), (0...size.height).contains(point.y) else { return nil }
        return min(Int(point.x / size.width * CGFloat(count)), count - 1)
    }

    private func touches(size: CGSize) -> some View {
        func month(at point: CGPoint) -> Date? {
            Self.index(at: point, in: size, count: history.count).map { history[$0].month }
        }
        func tap(_ point: CGPoint) {
            if let date = month(at: point) { select(date) }
        }
        #if os(iOS)
        return MonthTouches(tap: tap) { point in
            // Если после удержания палец ушёл за край, оставляем ближайший месяц до отпускания.
            comparison = point.flatMap {
                month(at: CGPoint(x: min(max($0.x, 0), size.width), y: size.height / 2))
            }
        }
        #else
        return Color.clear.contentShape(Rectangle()).onTapGesture(perform: tap)
        #endif
    }
}

#if os(iOS)
/// До удержания вертикальное движение остаётся у List. После срабатывания
/// удержания узнаём координату даже неподвижного пальца и исключаем тап при отпускании.
private struct MonthTouches: UIViewRepresentable {
    let tap: (CGPoint) -> Void
    let compare: (CGPoint?) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        let press = UILongPressGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.press))
        press.minimumPressDuration = 0.3
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tap))
        tap.require(toFail: press)
        view.addGestureRecognizer(press)
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) { context.coordinator.touches = self }
    func makeCoordinator() -> Coordinator { Coordinator(self) }

    @MainActor
    final class Coordinator: NSObject {
        var touches: MonthTouches

        init(_ touches: MonthTouches) { self.touches = touches }

        @objc func tap(_ gesture: UITapGestureRecognizer) {
            touches.tap(gesture.location(in: gesture.view))
        }

        @objc func press(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began, .changed: touches.compare(gesture.location(in: gesture.view))
            default: touches.compare(nil)
            }
        }
    }
}
#endif

#Preview("Сравнение расходов") {
    @Previewable @State var selected: Date?
    let months = Totals.months(endingAt: Date(timeIntervalSince1970: 1_773_576_000), count: 6).map(\.start)
    let data = zip(months, [100, 0, 1, 18_455, 8_300, 11_001]).map { month, units in
        MonthlyExpense(month: month, expense: Money(minorUnits: units, currency: .byn), isIncomplete: units == 8_300)
    }
    List {
        if let month = selected ?? months.last {
            Section("Расходы по месяцам") {
                HistoryChart(history: data, selected: month) { selected = $0 }
            }
        }
        ForEach(data, id: \.month) { item in
            Text(item.month, format: .dateTime.month(.wide).year())
                .padding(.vertical, 24)
        }
    }
}
