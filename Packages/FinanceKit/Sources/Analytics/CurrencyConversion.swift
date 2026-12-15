import Domain
import Foundation

/// Итог категории за один день в валюте операций: сырьё для пересчёта в основную валюту.
public struct DailyCategoryTotal: Hashable, Sendable {
    public var categoryID: FinanceCategory.ID?
    public var side: FinanceCategory.Kind
    /// Расход или доход положительным числом (как в `CategoryTotal`).
    public var amount: Money
    /// День в Минске (`ExchangeRateKey.day`).
    public var day: String

    public init(categoryID: FinanceCategory.ID?, side: FinanceCategory.Kind, amount: Money, day: String) {
        self.categoryID = categoryID
        self.side = side
        self.amount = amount
        self.day = day
    }
}

/// Известные курсы НБ РБ: сколько BYN стоит единица валюты на день.
public struct RateTable: Sendable {
    /// Код валюты → курсы по дням, дни по возрастанию.
    private var byCurrency: [String: [(day: String, rate: Decimal)]] = [:]

    /// Как и в кэше НБ РБ, некорректный курс считаем пропуском для дозагрузки.
    public init(_ rates: [ExchangeRateKey: Decimal]) {
        for (key, rate) in rates where rate.isFinite && rate > 0 {
            byCurrency[key.currency.code, default: []].append((key.day, rate))
        }
        for code in byCurrency.keys {
            byCurrency[code]?.sort { $0.day < $1.day }
        }
    }

    /// Курс на день. Если его нет — ближайший более ранний, иначе ближайший более поздний,
    /// и `isExact == false`. `nil`, если курсов валюты нет совсем. Курс BYN всегда 1.
    public func rate(for currency: Currency, on day: String) -> (rate: Decimal, isExact: Bool)? {
        if currency == .byn { return (1, true) }
        guard let rates = byCurrency[currency.code], !rates.isEmpty else { return nil }
        // Первый день не раньше нужного.
        var low = 0
        var high = rates.count
        while low < high {
            let middle = (low + high) / 2
            if rates[middle].day < day { low = middle + 1 } else { high = middle }
        }
        if low < rates.count, rates[low].day == day { return (rates[low].rate, true) }
        if low > 0 { return (rates[low - 1].rate, false) }
        return (rates[low].rate, false)
    }
}

/// Пересчёт итогов в основную валюту по курсу НБ РБ на день операции (#10).
public enum CurrencyConversion {
    /// Складывает итоги в основной валюте с дневными итогами остальных валют.
    /// Если результат непредставим, отмечает основную валюту в overflowCurrencies.
    public static func summary(
        interval: DateInterval,
        base: Currency,
        totals: [CategoryTotal],
        daily: [DailyCategoryTotal],
        rates: RateTable
    ) -> PeriodSummary {
        let sums = CategoryGroup.sums(totals, in: base)
        var dailySums: [CategoryGroup: Int128] = [:]
        for item in daily {
            let key = CategoryGroup(categoryID: item.categoryID, side: item.side, currency: item.amount.currency, day: item.day)
            dailySums[key, default: 0] += Int128(item.amount.minorUnits)
        }
        return summary(interval: interval, base: base, sums: sums, dailySums: dailySums, rates: rates)
    }

    /// Широкие суммы из SQL. Даже при ошибке ищем все пропущенные курсы,
    /// чтобы загрузка точного курса на день могла восстановить отчёт.
    package static func summary(
        interval: DateInterval, base: Currency, sums: [CategoryGroup: Int128],
        dailySums: [CategoryGroup: Int128], rates: RateTable
    ) -> PeriodSummary {
        var converted: [CategoryGroup: Money.ConversionSum] = [:]
        var overflow = false
        var isApproximate = false
        var unconverted = Set<Currency>()
        var missing = Set<ExchangeRateKey>()
        for (item, units) in dailySums {
            guard let day = item.day else {
                overflow = true
                continue
            }
            let currency = item.currency
            let source = rates.rate(for: currency, on: day)
            let target = rates.rate(for: base, on: day)
            if currency != .byn, source?.isExact != true {
                missing.insert(ExchangeRateKey(currency: currency, day: day))
            }
            if base != .byn, target?.isExact != true {
                missing.insert(ExchangeRateKey(currency: base, day: day))
            }
            guard let source, let target else {
                if source == nil { unconverted.insert(currency) }
                if target == nil { unconverted.insert(base) }
                continue
            }
            if !source.isExact || !target.isExact { isApproximate = true }
            let key = CategoryGroup(categoryID: item.categoryID, side: item.side, currency: base)
            converted[key, default: Money.ConversionSum()].add(
                units, from: currency, to: base, sourceRate: source.rate, targetRate: target.rate
            )
        }
        var sums = sums
        for (key, sum) in converted {
            guard let units = sum.minorUnits(adding: sums[key, default: 0]) else {
                overflow = true
                continue
            }
            sums[key] = units
        }
        return PeriodSummary(
            interval: interval, sums: sums, isApproximate: isApproximate,
            unconvertedCurrencies: unconverted, missingRates: missing, overflowCurrencies: overflow ? [base] : []
        )
    }
}
