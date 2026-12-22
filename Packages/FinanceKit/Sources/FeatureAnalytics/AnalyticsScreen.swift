import Analytics
import Charts
import DesignSystem
import Domain
import SwiftUI

@MainActor
@Observable
final class OverviewViewModel {
    /// Сколько месяцев показывать на графике динамики.
    static let historyLength = 6

    /// Любой день выбранного месяца.
    var month: Date = .now
    var selectedCurrency: Currency?
    /// Пересчёт в основную валюту или итоги по каждой валюте (настройка).
    var mode: AmountDisplayMode = .converted(to: .byn)
    private(set) var summaries: [PeriodSummary] = []
    private(set) var categories: [FinanceCategory] = []
    var errorMessage: String?

    private let analytics: any AnalyticsRepository
    private let categoryRepository: any CategoryRepository
    private let calendar: Calendar
    private let loadRates: @Sendable (Set<ExchangeRateKey>) async -> Void
    private var ratesInFlight: Set<ExchangeRateKey> = []

    init(
        analytics: any AnalyticsRepository,
        categories: any CategoryRepository,
        calendar: Calendar = .current,
        loadRates: @escaping @Sendable (Set<ExchangeRateKey>) async -> Void = { _ in }
    ) {
        self.analytics = analytics
        categoryRepository = categories
        self.calendar = calendar
        self.loadRates = loadRates
    }

    var current: PeriodSummary? { summaries.last }
    var previous: PeriodSummary? { summaries.dropLast().last }

    /// Основная валюта, если итоги пересчитываются.
    var base: Currency? {
        if case let .converted(base) = mode { return base }
        return nil
    }

    /// В выборе один пункт на код, даже если точность менялась от месяца к месяцу.
    /// При пересчёте доступна только основная валюта.
    var currencies: [Currency] {
        if let base { return [base] }
        return Currency.mostPreciseByCode(summaries.flatMap(\.currencies)).values.sorted { $0.code < $1.code }
    }

    /// Пересчёт за показанные месяцы (и выбранный, и на графике) шёл не по точным курсам на день.
    var isApproximate: Bool { summaries.contains(where: \.isApproximate) }

    /// Не относим пропуски на графике к итогу выбранного месяца.
    var unconvertedCurrencies: [Currency] {
        (current?.unconvertedCurrencies ?? []).sorted { $0.code < $1.code }
    }

    /// В предупреждении за прошлые месяцы каждый код показываем один раз.
    var unconvertedHistory: [Currency] {
        Currency.mostPreciseByCode(summaries.dropLast().flatMap(\.unconvertedCurrencies)).values.sorted { $0.code < $1.code }
    }

    /// Неполнота относится ко всему месяцу, даже когда выбранная валюта доступна.
    var isMonthIncomplete: Bool { current?.isIncomplete == true }

    /// В режиме отдельных валют показываем коды недоступных итогов рядом с оставшимися.
    var overflowCurrencies: [Currency] {
        (current?.overflowCurrencies ?? []).sorted { $0.code < $1.code }
    }

    /// Пропуски в истории не влияют на полноту выбранного месяца.
    var overflowHistory: [Currency] {
        Currency.mostPreciseByCode(summaries.dropLast().flatMap(\.overflowCurrencies)).values.sorted { $0.code < $1.code }
    }

    var missingRates: Set<ExchangeRateKey> {
        guard base != nil else { return [] }
        return summaries.reduce(into: []) { $0.formUnion($1.missingRates) }
    }

    var isLoadingRates: Bool { !ratesInFlight.isDisjoint(with: missingRates) }

    /// Сохраняем выбранный код при изменении точности после записи или исправления операции.
    var currency: Currency {
        if let base { return base }
        let choices = currencies
        if let selectedCurrency, let match = choices.first(where: { $0.code == selectedCurrency.code }) { return match }
        return choices.first { $0.code == Currency.byn.code } ?? choices.first ?? .byn
    }

    /// Переполнение относится к конкретной валюте и месяцу, а не ко всей подписке.
    var isMonthOverflow: Bool { current?.overflowCurrencies.contains { $0.code == currency.code } == true }

    /// Различаем отсутствие курсов и переполнение в прошлых месяцах.
    var hasHistoryOverflow: Bool { overflowHistory.contains { $0.code == currency.code } }

    /// Не подменяем ошибку, ожидание данных или отсутствие всех курсов нулями.
    var totals: IncomeExpense? { current?.incomeExpense(in: currency) }

    /// Сравниваем только два полных и представимых месяца.
    var expenseChange: Double? {
        guard let totals, let previous, !isMonthIncomplete, !previous.isIncomplete,
              let prior = previous.incomeExpense(in: currency) else { return nil }
        return Totals.change(current: totals.expense, previous: prior.expense)
    }

    /// Диаграмма может быть недоступна даже при корректных чистых расходах.
    var breakdown: ExpenseBreakdown? {
        guard let current, totals != nil else { return nil }
        return ExpenseBreakdown(current.totals, currency: currency)
    }

    /// Ошибочный и ещё не загруженный месяцы не считаем пустыми.
    var isMonthEmpty: Bool {
        current?.currencies.isEmpty == true && !isMonthIncomplete
    }

    /// При отсутствии суммы не рисуем ряд с пропуском, похожим на нулевой расход.
    var history: [(month: Date, expense: Money)]? {
        let selected = currency
        var values: [(Date, Money)] = []
        for summary in summaries {
            guard let totals = summary.incomeExpense(in: selected) else { return nil }
            values.append((summary.interval.start, totals.expense))
        }
        return values
    }

    var isCurrentMonth: Bool {
        calendar.isDate(month, equalTo: .now, toGranularity: .month)
    }

    func category(for slice: ExpenseSlice) -> FinanceCategory? {
        slice.categoryID.flatMap { id in categories.first { $0.id == id } }
    }

    func shiftMonth(by value: Int) {
        guard let shifted = calendar.date(byAdding: .month, value: value, to: month) else { return }
        month = shifted
    }

    /// Новый период или режим не должен показывать итоги предыдущей подписки.
    func observeSummaries() async {
        summaries = []
        let months = Totals.months(endingAt: month, count: Self.historyLength, calendar: calendar)
        var previousMissing: Set<ExchangeRateKey> = []
        do {
            for try await items in analytics.observeSummaries(months, convertingTo: base) {
                guard !Task.isCancelled else { return }
                summaries = items
                // Запись части курсов тоже обновляет итоги. Автоматически запрашиваем
                // только новые пропуски, в том числе после восстановления копии.
                let missing = missingRates
                requestRates(missing.subtracting(previousMissing))
                previousMissing = missing
            }
        } catch {
            errorMessage = String(localized: "Не удалось загрузить данные для обзора.")
        }
    }

    func retryMissingRates() {
        requestRates(missingRates)
    }

    private func requestRates(_ keys: Set<ExchangeRateKey>) {
        let pending = keys.subtracting(ratesInFlight)
        guard !pending.isEmpty else { return }
        ratesInFlight.formUnion(pending)
        Task { [weak self, loadRates] in
            await loadRates(pending)
            self?.ratesInFlight.subtract(pending)
        }
    }

    func observeCategories() async {
        do {
            for try await items in categoryRepository.observeCategories() {
                categories = items
            }
        } catch {
            errorMessage = String(localized: "Не удалось загрузить категории.")
        }
    }
}

/// Главный экран: расходы и доходы за месяц, траты по категориям и динамика за полгода.
public struct AnalyticsScreen: View {
    @State private var model: OverviewViewModel
    @AppStorage(SettingsKey.convertToBaseCurrency) private var convertsToBase = true
    @AppStorage(SettingsKey.baseCurrencyCode) private var baseCurrencyCode = Currency.byn.code

    /// - Parameter loadRates: загрузка недостающих курсов НБ РБ в кэш.
    public init(
        analytics: any AnalyticsRepository,
        categories: any CategoryRepository,
        loadRates: @escaping @Sendable (Set<ExchangeRateKey>) async -> Void = { _ in }
    ) {
        _model = State(initialValue: OverviewViewModel(analytics: analytics, categories: categories, loadRates: loadRates))
    }

    private var mode: AmountDisplayMode {
        convertsToBase ? .converted(to: Currency(code: baseCurrencyCode)) : .perCurrency
    }

    private struct ObservationKey: Hashable {
        var month: Date
        var mode: AmountDisplayMode
    }

    public var body: some View {
        NavigationStack {
            List {
                Section {
                    monthSwitcher
                    if model.currencies.count > 1 {
                        Picker("Валюта", selection: Binding(
                            get: { model.currency },
                            set: { model.selectedCurrency = $0 }
                        )) {
                            ForEach(model.currencies) { Text($0.code).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }
                }

                Section {
                    if model.isMonthOverflow {
                        Text("Итоги за месяц недоступны. Сумма выходит за допустимый диапазон.")
                    } else if let totals = model.totals {
                        summary(totals)
                    }
                    reportNotices
                }

                if !model.isMonthOverflow {
                    if let breakdown = model.breakdown {
                        categories(breakdown)
                    } else if model.totals != nil {
                        Section {
                            Text("Диаграмма недоступна. Сумма расходов по категориям выходит за допустимый диапазон.")
                        }
                    } else if !model.unconvertedCurrencies.isEmpty {
                        missingChartRates
                    }

                    if let history = model.history {
                        if history.contains(where: { $0.expense.minorUnits > 0 }) {
                            Section("Расходы по месяцам") {
                                historyChart(history)
                            }
                        }
                    } else if model.hasHistoryOverflow {
                        Section("Расходы по месяцам") {
                            Text("График недоступен. Сумма за один из прошлых месяцев выходит за допустимый диапазон.")
                        }
                    }
                }
            }
            .navigationTitle("Обзор")
            .errorAlert($model.errorMessage)
            .task(id: ObservationKey(month: model.month, mode: mode)) {
                model.mode = mode
                await model.observeSummaries()
            }
            .task { await model.observeCategories() }
        }
    }

    private var monthSwitcher: some View {
        HStack {
            Button("Предыдущий месяц", systemImage: "chevron.left") { model.shiftMonth(by: -1) }
                .labelStyle(.iconOnly)
            Spacer()
            Text(model.month, format: .dateTime.month(.wide).year())
                .font(.headline)
            Spacer()
            Button("Следующий месяц", systemImage: "chevron.right") { model.shiftMonth(by: 1) }
                .labelStyle(.iconOnly)
                .disabled(model.isCurrentMonth)
        }
        .buttonStyle(.borderless)
    }

    /// Предупреждения о неполных итогах не зависят от возможности запросить курс.
    /// При переполнении выбранной валюты причина уже показана вместо суммы или графика.
    private var reportNotices: some View {
        Group {
            if !model.isMonthOverflow && !model.overflowCurrencies.isEmpty {
                let codes = model.overflowCurrencies.map(\.code).joined(separator: ", ")
                Text("Итоги за месяц неполные. Суммы в \(codes) выходят за допустимый диапазон.")
            }
            if !model.hasHistoryOverflow && !model.overflowHistory.isEmpty {
                let codes = model.overflowHistory.map(\.code).joined(separator: ", ")
                Text("Итоги за прошлые месяцы неполные. Суммы в \(codes) выходят за допустимый диапазон.")
            }
            if !model.unconvertedCurrencies.isEmpty {
                let codes = model.unconvertedCurrencies.map(\.code).joined(separator: ", ")
                Text("Итоги за месяц неполные. Без курсов \(codes) часть операций не учтена.")
            }
            if !model.unconvertedHistory.isEmpty {
                let history = model.unconvertedHistory.map(\.code).joined(separator: ", ")
                Text("Итоги за прошлые месяцы неполные. Не хватает курсов \(history).")
            }
            if model.summaries.contains(where: \.hasRoundedToZero) {
                Text("При пересчёте некоторые суммы округлились до нуля. Чтобы увидеть исходные суммы, отключите пересчёт в настройках.")
            }
            if model.isApproximate {
                Text("≈ Итоги рассчитаны по неполным данным о курсах. Для части операций взят ближайший курс НБ РБ.")
            }
            if model.isLoadingRates {
                ProgressView("Загрузка курсов…")
            } else if !model.missingRates.isEmpty {
                Button("Повторить загрузку курсов") { model.retryMissingRates() }
                    .buttonStyle(.borderless)
            }
        }
        .font(.subheadline)
    }

    private func summary(_ totals: IncomeExpense) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Расходы").font(.subheadline).foregroundStyle(.secondary)
            Text(totals.expense.formatted())
                .font(.largeTitle.bold())
                .monospacedDigit()
            if let change = model.expenseChange {
                Text(change >= 0
                    ? "на \(change.formatted(.percent.precision(.fractionLength(0)))) больше, чем месяцем раньше"
                    : "на \((-change).formatted(.percent.precision(.fractionLength(0)))) меньше, чем месяцем раньше")
                    .font(.footnote)
                    .foregroundStyle(change > 0 ? Color.orange : Color.income)
            }
            Divider()
            LabeledContent("Доходы") { MoneyText(totals.income) }
            LabeledContent("Баланс") { MoneyText(totals.balance) }
        }
        .padding(.vertical, 4)
    }

    private var missingChartRates: some View {
        Section {
            ContentUnavailableView("Для диаграммы нужны курсы валют", systemImage: "chart.pie")
        }
    }

    @ViewBuilder
    private func categories(_ breakdown: ExpenseBreakdown) -> some View {
        if breakdown.slices.isEmpty && !model.unconvertedCurrencies.isEmpty {
            missingChartRates
        } else if breakdown.slices.isEmpty && model.current?.hasRoundedToZero == true {
            EmptyView()
        } else if breakdown.slices.isEmpty {
            Section {
                FinanceEmptyState(
                    Text("Расходов нет"),
                    systemImage: "chart.pie",
                    description: model.isMonthEmpty
                        ? Text("Импортируйте выписку или добавьте операцию — здесь появятся траты по категориям")
                        : Text("В этом месяце расходов нет")
                )
            }
        } else {
            Section("По категориям") {
                donut(breakdown)
                ForEach(breakdown.slices) { slice in
                    SliceRow(slice: slice, category: model.category(for: slice))
                }
            }
        }
    }

    private func donut(_ breakdown: ExpenseBreakdown) -> some View {
        Chart(breakdown.slices) { slice in
            SectorMark(
                angle: .value("Сумма", slice.amount.chartValue),
                innerRadius: .ratio(0.62),
                angularInset: 1.5
            )
            .cornerRadius(3)
            .foregroundStyle(SliceRow.color(for: slice, category: model.category(for: slice)))
        }
        .chartBackground { _ in
            VStack(spacing: 2) {
                (model.isMonthIncomplete ? Text("Учтено") : Text("Всего"))
                    .font(.caption).foregroundStyle(.secondary)
                Text(breakdown.total.formatted()).font(.headline).monospacedDigit()
            }
        }
        .frame(height: 220)
        .padding(.vertical, 8)
        .accessibilityLabel("Расходы по категориям")
    }

    private func historyChart(_ history: [(month: Date, expense: Money)]) -> some View {
        Chart(history, id: \.month) { item in
            BarMark(
                x: .value("Месяц", item.month, unit: .month),
                y: .value("Расходы", item.expense.chartValue)
            )
            .foregroundStyle(
                Calendar.current.isDate(item.month, equalTo: model.month, toGranularity: .month)
                    ? Color.accentColor : Color.accentColor.opacity(0.35)
            )
            .cornerRadius(4)
        }
        .chartXAxis {
            AxisMarks(values: .stride(by: .month)) { _ in
                AxisValueLabel(format: .dateTime.month(.abbreviated), centered: true)
            }
        }
        .frame(height: 180)
        .padding(.vertical, 8)
    }
}

private struct SliceRow: View {
    let slice: ExpenseSlice
    let category: FinanceCategory?

    static func color(for slice: ExpenseSlice, category: FinanceCategory?) -> Color {
        if slice.isOther { return .gray.opacity(0.6) }
        return category?.color ?? .gray
    }

    private var title: String {
        if slice.isOther { return String(localized: "Остальное") }
        return category?.displayName ?? String(localized: "Без категории")
    }

    var body: some View {
        HStack {
            Image(systemName: slice.isOther ? "ellipsis.circle" : category?.systemImage ?? "questionmark.circle")
                .foregroundStyle(Self.color(for: slice, category: category))
                .frame(width: 28)
            Text(title)
            Spacer()
            VStack(alignment: .trailing) {
                Text(slice.amount.formatted()).monospacedDigit()
                Text(slice.share, format: .percent.precision(.fractionLength(0)))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private extension Money {
    /// Значение для осей Swift Charts. Только для отрисовки: суммы считаются в `minorUnits`.
    var chartValue: Double {
        NSDecimalNumber(decimal: decimalValue).doubleValue
    }
}
