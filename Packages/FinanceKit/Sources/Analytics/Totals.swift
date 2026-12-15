import Domain
import Foundation

/// Обе стороны и их разность проверяются вместе. Непредставимый отчёт
/// нельзя заменить нулевым балансом или одной из двух сторон.
public struct IncomeExpense: Hashable, Sendable {
    public let income: Money
    public let expense: Money
    /// Без начального остатка счёта и движений между своими счетами.
    public let balance: Money

    /// Нулевые итоги в валюте, по которой не было операций.
    public init(currency: Currency) {
        income = .zero(currency)
        expense = .zero(currency)
        balance = .zero(currency)
    }

    /// Проверяем диапазон только после всех возвратов. Значение Int64.min
    /// допустимо в отчёте. Ограничение Money.canStore относится к хранимым суммам.
    fileprivate init?(_ sums: SideTotals, currency: Currency) {
        guard let income = Int64(exactly: sums.income),
              let expense = Int64(exactly: sums.expense),
              let balance = Int64(exactly: sums.income - sums.expense) else { return nil }
        self.income = Money(minorUnits: income, currency: currency)
        self.expense = Money(minorUnits: expense, currency: currency)
        self.balance = Money(minorUnits: balance, currency: currency)
    }
}

/// Сумма даже Int.max значений Int64 и разность двух сторон помещаются в Int128.
private struct SideTotals {
    var income: Int128 = 0
    var expense: Int128 = 0

    mutating func add(_ units: Int128, to side: FinanceCategory.Kind) {
        switch side {
        case .income: income += units
        case .expense: expense += units
        }
    }
}

/// Определяет вклад операции в доходы или расходы.
///
/// При покупке на 50 BYN и возврате на 15 BYN с той же категорией
/// расходов итог составит 35 BYN расходов и ноль дохода. Если у возврата
/// нет категории, положительная сумма войдёт в доходы.
public enum AnalyticsSide {
    /// Использует сторону категории, а при её отсутствии — знак суммы.
    public static func kind(amount: Money, categoryKind: FinanceCategory.Kind?) -> FinanceCategory.Kind {
        categoryKind ?? (amount.isNegative ? .expense : .income)
    }

    /// Вклад операции в свою сторону. Расширяем до смены знака, включая Int64.min.
    public static func contribution(amount: Money, side: FinanceCategory.Kind) -> Int128 {
        let units = Int128(amount.minorUnits)
        return side == .expense ? -units : units
    }
}

/// Сумма по категории верхнего уровня за период. `categoryID == nil` — операции без категории.
public struct CategoryTotal: Hashable, Sendable {
    public var categoryID: FinanceCategory.ID?
    public var side: FinanceCategory.Kind
    /// Расход или доход положительным числом; может быть отрицательным, если возвраты больше покупок.
    public var amount: Money

    public init(categoryID: FinanceCategory.ID?, side: FinanceCategory.Kind, amount: Money) {
        self.categoryID = categoryID
        self.side = side
        self.amount = amount
    }
}

/// Группа операций до проверки диапазона Money. День нужен только для
/// округления сумм в другой валюте по курсу на дату операций.
package struct CategoryGroup: Hashable, Sendable {
    let categoryID: FinanceCategory.ID?
    let side: FinanceCategory.Kind
    package let currency: Currency
    let day: String?

    /// Без дня объединяет суммы за месяц, с днём задаёт группу одного пересчёта.
    package init(categoryID: FinanceCategory.ID?, side: FinanceCategory.Kind, currency: Currency, day: String? = nil) {
        self.categoryID = categoryID
        self.side = side
        self.currency = currency
        self.day = day
    }

    /// Повторные части одной категории складываются до проверки диапазона.
    static func sums(_ totals: [CategoryTotal], in currency: Currency? = nil) -> [Self: Int128] {
        var sums: [Self: Int128] = [:]
        for total in totals where currency == nil || total.amount.currency == currency {
            let key = Self(categoryID: total.categoryID, side: total.side, currency: total.amount.currency)
            sums[key, default: 0] += Int128(total.amount.minorUnits)
        }
        return sums
    }
}

/// Итоги периода: суммы по категориям верхнего уровня, по каждой валюте отдельно
/// или пересчитанные в основную валюту (`CurrencyConversion`).
public struct PeriodSummary: Hashable, Sendable {
    public let interval: DateInterval
    /// Доступные категории. Перед показом проверьте полноту всего периода через isIncomplete.
    public let totals: [CategoryTotal]
    /// Валюты, в которых не помещается категория, доходы, расходы или баланс.
    public let overflowCurrencies: Set<Currency>
    private let byCurrency: [Currency: IncomeExpense]
    /// Для части операций применён ближайший известный курс.
    public let isApproximate: Bool
    /// Валюты, для которых отсутствует необходимый курс. Итог неполный.
    /// При пересчёте из BYN в USD без курса доллара здесь будет USD.
    public let unconvertedCurrencies: Set<Currency>
    /// Курсы, которых не хватило для точного пересчёта, в том числе при переполнении.
    public let missingRates: Set<ExchangeRateKey>

    /// Для полного отчёта нужны все валюты и точные курсы на дни операций.
    /// Выбор другой валюты не устраняет пропуск. Приблизительный пересчёт
    /// с соседним курсом отличаем от пропуска операции по isApproximate.
    public var isIncomplete: Bool {
        !overflowCurrencies.isEmpty || !unconvertedCurrencies.isEmpty || !missingRates.isEmpty || isApproximate
    }

    /// Собирает готовые итоги категорий, включая повторные строки и возвраты.
    public init(
        interval: DateInterval,
        totals: [CategoryTotal],
        isApproximate: Bool = false,
        unconvertedCurrencies: Set<Currency> = [],
        missingRates: Set<ExchangeRateKey> = []
    ) {
        self.init(
            interval: interval, sums: CategoryGroup.sums(totals), isApproximate: isApproximate,
            unconvertedCurrencies: unconvertedCurrencies, missingRates: missingRates
        )
    }

    /// Сужаем суммы после возвратов и дневных пересчётов. При ошибке исключаем
    /// все строки затронутой валюты, сохраняя остальные и запрос недостающих курсов.
    package init(
        interval: DateInterval, sums: [CategoryGroup: Int128],
        isApproximate: Bool = false, unconvertedCurrencies: Set<Currency> = [],
        missingRates: Set<ExchangeRateKey> = [], overflowCurrencies: Set<Currency> = []
    ) {
        var failed = overflowCurrencies
        var totals: [CategoryTotal] = []
        var sides: [Currency: SideTotals] = [:]
        for (key, units) in sums {
            guard let minor = Int64(exactly: units) else {
                failed.insert(key.currency)
                continue
            }
            sides[key.currency, default: SideTotals()].add(units, to: key.side)
            totals.append(CategoryTotal(
                categoryID: key.categoryID, side: key.side, amount: Money(minorUnits: minor, currency: key.currency)
            ))
        }

        var valid: [Currency: IncomeExpense] = [:]
        for (currency, sum) in sides where !failed.contains(currency) {
            if let value = IncomeExpense(sum, currency: currency) {
                valid[currency] = value
            } else {
                failed.insert(currency)
            }
        }
        self.interval = interval
        self.totals = totals.filter { !failed.contains($0.amount.currency) }.sorted {
            ($0.amount.currency.code, $0.side.rawValue, $0.categoryID?.description ?? "") <
            ($1.amount.currency.code, $1.side.rawValue, $1.categoryID?.description ?? "")
        }
        self.overflowCurrencies = failed
        self.byCurrency = valid
        self.isApproximate = isApproximate
        self.unconvertedCurrencies = unconvertedCurrencies
        self.missingRates = missingRates
    }

    /// Включает валюты с ошибкой, чтобы их можно было выбрать и увидеть причину.
    public var currencies: [Currency] {
        overflowCurrencies.union(byCurrency.keys).sorted { $0.code < $1.code }
    }

    /// При переполнении или отсутствии всех нужных курсов возвращает nil.
    /// Без операций в выбранной валюте возвращает нули. При isIncomplete
    /// доступные суммы показывают с предупреждением о причине неполноты.
    public func incomeExpense(in currency: Currency) -> IncomeExpense? {
        guard !overflowCurrencies.contains(currency), !totals.isEmpty || unconvertedCurrencies.isEmpty else { return nil }
        return byCurrency[currency] ?? IncomeExpense(currency: currency)
    }

    /// Расходы от больших к меньшим. Без итога недоступна вся разбивка валюты.
    public func expenses(in currency: Currency) -> [CategoryTotal]? {
        guard incomeExpense(in: currency) != nil else { return nil }
        return totals
            .filter { $0.side == .expense && $0.amount.currency == currency }
            .sorted { $0.amount.minorUnits > $1.amount.minorUnits }
    }
}

/// Итоги нескольких периодов с обновлением после каждого изменения операций (и курсов).
public protocol AnalyticsRepository: Sendable {
    /// Для каждого интервала — итоги по категориям верхнего уровня. Переводы и удалённые операции не учитываются.
    /// Переполнение возвращается в PeriodSummary и не завершает наблюдение.
    /// - Parameter base: основная валюта: всё пересчитывается в неё по курсу НБ РБ на день операции.
    ///   `nil` — итоги по каждой валюте отдельно.
    func observeSummaries(_ intervals: [DateInterval], convertingTo base: Currency?) -> AsyncThrowingStream<[PeriodSummary], any Error>
}

public extension AnalyticsRepository {
    func observeSummaries(_ intervals: [DateInterval]) -> AsyncThrowingStream<[PeriodSummary], any Error> {
        observeSummaries(intervals, convertingTo: nil)
    }
}

/// Чистые функции аналитики для уже загруженных операций. Агрегаты по базе считает `AnalyticsRepository` в SQL.
public enum Totals {
    /// Итоги по каждой валюте без пересчёта. Переводы между своими счетами не учитываются,
    /// сторона определяется по категории (`AnalyticsSide`).
    /// - Throws: MoneyError.outOfRange, если доход, расход или баланс любой валюты
    ///   выходит за Int64. Для раздельной доступности итогов используйте PeriodSummary.
    public static func byCurrency(
        _ transactions: [FinanceTransaction],
        categoryKinds: [FinanceCategory.ID: FinanceCategory.Kind] = [:]
    ) throws(MoneyError) -> [Currency: IncomeExpense] {
        var sums: [Currency: SideTotals] = [:]
        for transaction in transactions where transaction.kind != .transfer && transaction.deletedAt == nil {
            let currency = transaction.amount.currency
            let side = AnalyticsSide.kind(
                amount: transaction.amount,
                categoryKind: transaction.categoryID.flatMap { categoryKinds[$0] }
            )
            let value = AnalyticsSide.contribution(amount: transaction.amount, side: side)
            sums[currency, default: SideTotals()].add(value, to: side)
        }
        var result: [Currency: IncomeExpense] = [:]
        for (currency, sum) in sums {
            guard let value = IncomeExpense(sum, currency: currency) else { throw .outOfRange }
            result[currency] = value
        }
        return result
    }

    /// Изменение относительно прошлого периода: `0.12` — на 12% больше. `nil`, если сравнивать не с чем.
    /// Вычитаем точно до перехода к доле, даже если разность больше Int64.
    public static func change(current: Money, previous: Money) -> Double? {
        guard previous.minorUnits > 0, current.currency == previous.currency else { return nil }
        return Double(Int128(current.minorUnits) - Int128(previous.minorUnits)) / Double(previous.minorUnits)
    }

    /// Последние `count` месяцев, заканчивая месяцем `date`, от старых к новым.
    public static func months(endingAt date: Date, count: Int, calendar: Calendar = .current) -> [DateInterval] {
        guard let current = calendar.dateInterval(of: .month, for: date) else { return [] }
        return (0..<count).reversed().compactMap { offset in
            calendar.date(byAdding: .month, value: -offset, to: current.start)
                .flatMap { calendar.dateInterval(of: .month, for: $0) }
        }
    }
}

/// Доля категории в расходах для круговой диаграммы.
public struct ExpenseSlice: Hashable, Sendable, Identifiable {
    /// `nil` у операций без категории; `isOther` — свёрнутые мелкие категории.
    public var categoryID: FinanceCategory.ID?
    public var isOther: Bool
    public var amount: Money
    /// Доля в сумме положительных итогов расходных категорий, от 0 до 1.
    public var share: Double

    public var id: String {
        isOther ? "other" : categoryID?.description ?? "uncategorized"
    }
}

/// Подготавливает данные диаграммы для одной валюты.
///
/// Если возвраты перекрыли покупки в одной категории, её отрицательный итог
/// уменьшает общие расходы периода, но не входит в знаменатель долей диаграммы.
public struct ExpenseBreakdown: Sendable {
    /// Сумма положительных категорий для центра диаграммы и знаменателя всех долей.
    public let total: Money
    /// Положительные расходы по убыванию, за ними объединённое «Остальное».
    public let slices: [ExpenseSlice]

    /// Показывает первые `limit` категорий отдельно, остальные объединяет в «Остальное».
    /// При переполнении положительной суммы недоступна только диаграмма.
    /// Пустой массив соответствует нулевым расходам в указанной валюте.
    public init?(_ totals: [CategoryTotal], currency: Currency, limit: Int = 6) {
        let positive = totals
            .filter { $0.amount.currency == currency && $0.side == .expense && $0.amount.minorUnits > 0 }
            .sorted { $0.amount.minorUnits > $1.amount.minorUnits }
        guard let sum = Int64(exactly: positive.reduce(Int128(0)) { $0 + Int128($1.amount.minorUnits) }) else {
            return nil
        }
        total = Money(minorUnits: sum, currency: currency)
        // Любая часть проверенной положительной суммы, в том числе «Остальное», помещается в Int64.
        var rest = sum
        var slices = positive.prefix(max(0, limit)).map { item in
            rest -= item.amount.minorUnits
            return ExpenseSlice(
                categoryID: item.categoryID, isOther: false, amount: item.amount,
                share: Double(item.amount.minorUnits) / Double(sum)
            )
        }
        if rest > 0 {
            slices.append(ExpenseSlice(
                categoryID: nil, isOther: true,
                amount: Money(minorUnits: rest, currency: currency), share: Double(rest) / Double(sum)
            ))
        }
        self.slices = slices
    }
}
