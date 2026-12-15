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

extension Currency {
    /// Один код в отчёте соответствует одной валюте. Без заданной валюты
    /// пересчёта берём самую точную единицу, чтобы сохранить дробные части.
    package static func mostPreciseByCode(_ currencies: some Sequence<Currency>) -> [String: Currency] {
        Dictionary(currencies.lazy.map { ($0.code, $0) }, uniquingKeysWith: {
            $0.minorUnitDigits >= $1.minorUnitDigits ? $0 : $1
        })
    }

    /// Приводит целые суммы к более мелкой единице в пределах точности хранимых сумм.
    fileprivate func scaled(_ units: Int128, to target: Currency) -> Int128? {
        guard code == target.code, minorUnitDigits >= 0, minorUnitDigits <= target.minorUnitDigits,
              target.minorUnitDigits <= 4 else { return nil }
        var result = units
        for _ in minorUnitDigits..<target.minorUnitDigits {
            let product = result.multipliedReportingOverflow(by: 10)
            guard !product.overflow else { return nil }
            result = product.partialValue
        }
        return result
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

    /// SQL и Swift сначала складывают исходные минимальные единицы отдельно.
    /// Объединяем точности одного кода до проверки диапазона и округления.
    /// Для другой валюты сохраняем границу дня, так как курсы меняются.
    static func normalized(_ sums: [Self: Int128], failed: inout Set<Currency>) -> [Self: Int128] {
        let currencies = Set(sums.keys.map(\.currency))
        let targets = Currency.mostPreciseByCode(currencies)
        guard targets.count < currencies.count else { return sums }
        var result: [Self: Int128] = [:]
        for (group, units) in sums {
            let target = targets[group.currency.code] ?? group.currency
            let key = Self(categoryID: group.categoryID, side: group.side, currency: target, day: group.day)
            guard let scaled = group.currency.scaled(units, to: target) else {
                failed.insert(target)
                continue
            }
            let sum = result[key, default: 0].addingReportingOverflow(scaled)
            guard !sum.overflow else {
                failed.insert(target)
                continue
            }
            result[key] = sum.partialValue
        }
        return result
    }

    /// Сужаем итог категории после объединения всех единиц и возвратов.
    /// При ошибке вызывающий исключает валюту целиком из отчёта или диаграммы.
    static func totals(_ sums: [Self: Int128], failed: inout Set<Currency>) -> [CategoryTotal] {
        let groups = normalized(sums, failed: &failed)
        return groups.compactMap { key, units in
            guard let minor = Int64(exactly: units) else {
                failed.insert(key.currency)
                return nil
            }
            return CategoryTotal(
                categoryID: key.categoryID, side: key.side, amount: Money(minorUnits: minor, currency: key.currency)
            )
        }
    }

    /// Повторные части одной категории складываются до проверки диапазона.
    static func sums(_ totals: [CategoryTotal], in currency: Currency? = nil) -> [Self: Int128] {
        var sums: [Self: Int128] = [:]
        for total in totals where currency == nil || total.amount.currency.code == currency?.code {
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
    private let byCurrency: [String: IncomeExpense]
    /// Для части операций применён ближайший известный курс.
    public let isApproximate: Bool
    /// Ненулевая сумма округлилась до нуля. Данные учтены, но при показе
    /// нужно пояснить ноль отдельно от отсутствующих операций или курса.
    public let hasRoundedToZero: Bool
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

    /// Объединяет строки категории и возвраты по коду валюты в самой точной из её единиц.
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
        isApproximate: Bool = false, hasRoundedToZero: Bool = false,
        unconvertedCurrencies: Set<Currency> = [],
        missingRates: Set<ExchangeRateKey> = [], overflowCurrencies: Set<Currency> = []
    ) {
        var failed = overflowCurrencies
        let totals = CategoryGroup.totals(sums, failed: &failed)
        var sides: [Currency: SideTotals] = [:]
        for item in totals {
            sides[item.amount.currency, default: SideTotals()].add(Int128(item.amount.minorUnits), to: item.side)
        }

        var valid: [String: IncomeExpense] = [:]
        for (currency, sum) in sides where !failed.contains(currency) {
            if let value = IncomeExpense(sum, currency: currency) {
                valid[currency.code] = value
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
        self.hasRoundedToZero = hasRoundedToZero
        self.unconvertedCurrencies = unconvertedCurrencies
        self.missingRates = missingRates
    }

    /// Включает валюты с ошибкой, чтобы их можно было выбрать и увидеть причину.
    public var currencies: [Currency] {
        overflowCurrencies.union(byCurrency.values.map(\.income.currency)).sorted { $0.code < $1.code }
    }

    /// Ищет валюту по коду. Без пересчёта точность результата определяется
    /// операциями месяца, поэтому в истории один код может иметь разный масштаб.
    /// При переполнении или отсутствии всех курсов возвращает nil, без операций — нули.
    /// При isIncomplete доступные суммы показывают с предупреждением о причине неполноты.
    public func incomeExpense(in currency: Currency) -> IncomeExpense? {
        guard !overflowCurrencies.contains(where: { $0.code == currency.code }),
              !totals.isEmpty || unconvertedCurrencies.isEmpty else { return nil }
        return byCurrency[currency.code] ?? IncomeExpense(currency: currency)
    }

    /// Расходы по коду валюты в точности отчёта от больших к меньшим. Без итога разбивка недоступна.
    public func expenses(in currency: Currency) -> [CategoryTotal]? {
        guard incomeExpense(in: currency) != nil else { return nil }
        return totals
            .filter { $0.side == .expense && $0.amount.currency.code == currency.code }
            .sorted { $0.amount.minorUnits > $1.amount.minorUnits }
    }
}

/// Итоги нескольких периодов с обновлением после каждого изменения операций (и курсов).
public protocol AnalyticsRepository: Sendable {
    /// Для каждого интервала — итоги по категориям верхнего уровня. Переводы и удалённые операции не учитываются.
    /// Переполнение возвращается в PeriodSummary и не завершает наблюдение.
    /// - Parameter base: основная валюта: всё пересчитывается в неё по курсу НБ РБ на день операции.
    ///   `nil` — итоги по каждому коду отдельно в самой точной единице за период.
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
    /// сторона определяется по категории (`AnalyticsSide`). Для одного кода используем
    /// максимальную точность среди участвующих в расчёте операций.
    /// - Throws: MoneyError.outOfRange, если доход, расход или баланс любой валюты
    ///   выходит за Int64. Для раздельной доступности итогов используйте PeriodSummary.
    public static func byCurrency(
        _ transactions: [FinanceTransaction],
        categoryKinds: [FinanceCategory.ID: FinanceCategory.Kind] = [:]
    ) throws(MoneyError) -> [Currency: IncomeExpense] {
        var raw: [CategoryGroup: Int128] = [:]
        for transaction in transactions where transaction.kind != .transfer && transaction.deletedAt == nil {
            let currency = transaction.amount.currency
            let side = AnalyticsSide.kind(
                amount: transaction.amount,
                categoryKind: transaction.categoryID.flatMap { categoryKinds[$0] }
            )
            let value = AnalyticsSide.contribution(amount: transaction.amount, side: side)
            let key = CategoryGroup(categoryID: nil, side: side, currency: currency)
            raw[key, default: 0] += value
        }
        var failed = Set<Currency>()
        let groups = CategoryGroup.normalized(raw, failed: &failed)
        guard failed.isEmpty else { throw .outOfRange }
        var sums: [Currency: SideTotals] = [:]
        for (key, units) in groups {
            sums[key.currency, default: SideTotals()].add(units, to: key.side)
        }
        var result: [Currency: IncomeExpense] = [:]
        for (currency, sum) in sums {
            guard let value = IncomeExpense(sum, currency: currency) else { throw .outOfRange }
            result[currency] = value
        }
        return result
    }

    /// Изменение относительно прошлого периода: `0.12` — на 12% больше. `nil`, если сравнивать не с чем.
    /// Для одного кода сначала приводим оба месяца к общей точности.
    /// Вычитаем точно до перехода к доле, даже если разность больше Int64.
    public static func change(current: Money, previous: Money) -> Double? {
        let target = current.currency.minorUnitDigits >= previous.currency.minorUnitDigits
            ? current.currency : previous.currency
        guard previous.minorUnits > 0,
              let now = current.currency.scaled(Int128(current.minorUnits), to: target),
              let prior = previous.currency.scaled(Int128(previous.minorUnits), to: target) else { return nil }
        return Double(now - prior) / Double(prior)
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
    /// Объединяет один код по категориям до отбора положительных сумм. Точность
    /// диаграммы соответствует самой мелкой единице участвующих расходов.
    /// При переполнении положительной суммы недоступна только диаграмма.
    /// Пустой массив соответствует нулевым расходам в указанной валюте.
    public init?(_ totals: [CategoryTotal], currency: Currency, limit: Int = 6) {
        let raw = CategoryGroup.sums(totals.filter { $0.side == .expense }, in: currency)
        var failed = Set<Currency>()
        let expenses = CategoryGroup.totals(raw, failed: &failed)
        guard failed.isEmpty else { return nil }
        let currency = expenses.first?.amount.currency ?? currency
        let positive = expenses
            .filter { $0.amount.minorUnits > 0 }
            .sorted {
                if $0.amount.minorUnits != $1.amount.minorUnits { return $0.amount.minorUnits > $1.amount.minorUnits }
                return ($0.categoryID?.description ?? "") < ($1.categoryID?.description ?? "")
            }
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
