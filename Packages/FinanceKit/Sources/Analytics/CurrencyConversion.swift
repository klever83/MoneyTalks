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
    /// и `isExact == false`. `nil`, если курсов валюты нет совсем. Курс BYN всегда 1 независимо от точности.
    public func rate(for currency: Currency, on day: String) -> (rate: Decimal, isExact: Bool)? {
        if currency.code == Currency.byn.code { return (1, true) }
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
    /// Из totals берёт месячные суммы с кодом основной валюты. В daily принимает
    /// дополнительные строки без дублирования этих сумм. Для одного кода курс
    /// не нужен, разные точности объединяются до округления в единицах base.
    /// Если результат непредставим, отмечает основную валюту в overflowCurrencies.
    public static func summary(
        interval: DateInterval,
        base: Currency,
        totals: [CategoryTotal],
        daily: [DailyCategoryTotal],
        rates: RateTable
    ) -> PeriodSummary {
        var sums = CategoryGroup.sums(totals, in: base)
        for item in daily {
            let currency = item.amount.currency
            let key = CategoryGroup(
                categoryID: item.categoryID, side: item.side, currency: currency,
                day: currency.code == base.code ? nil : item.day
            )
            sums[key, default: 0] += Int128(item.amount.minorUnits)
        }
        return summary(interval: interval, base: base, sums: sums, rates: rates)
    }

    /// Широкие суммы из SQL или Swift. Для своего кода объединяем все точности
    /// за месяц до округления, для остальных — за день до применения курса.
    /// Даже при переполнении продолжаем собирать запросы недостающих курсов.
    package static func summary(
        interval: DateInterval, base: Currency, sums: [CategoryGroup: Int128], rates: RateTable
    ) -> PeriodSummary {
        var native: [CategoryGroup: Int128] = [:]
        var converted: [CategoryGroup: Money.ConversionSum] = [:]
        var failed = Set<Currency>()
        var isApproximate = false
        var unconverted = Set<Currency>()
        var missing = Set<ExchangeRateKey>()
        let groups = CategoryGroup.normalized(sums, failed: &failed)
        for (item, units) in groups {
            let currency = item.currency
            let key = CategoryGroup(categoryID: item.categoryID, side: item.side, currency: base)
            if currency == base {
                native[key] = units
                continue
            }
            if currency.code == base.code {
                converted[key, default: Money.ConversionSum()].add(
                    units, from: currency, to: base, sourceRate: 1, targetRate: 1
                )
                continue
            }
            guard let day = item.day else {
                failed.insert(base)
                continue
            }
            let source = rates.rate(for: currency, on: day)
            let target = rates.rate(for: base, on: day)
            if source?.isExact != true {
                missing.insert(ExchangeRateKey(currency: currency, day: day))
            }
            if target?.isExact != true {
                missing.insert(ExchangeRateKey(currency: base, day: day))
            }
            guard let source, let target else {
                if source == nil { unconverted.insert(currency) }
                if target == nil { unconverted.insert(base) }
                continue
            }
            if !source.isExact || !target.isExact { isApproximate = true }
            converted[key, default: Money.ConversionSum()].add(
                units, from: currency, to: base, sourceRate: source.rate, targetRate: target.rate
            )
        }
        for (key, sum) in converted {
            guard let units = sum.minorUnits(adding: native[key, default: 0]) else {
                failed.insert(base)
                continue
            }
            native[key] = units
        }
        return PeriodSummary(
            interval: interval, sums: native, isApproximate: isApproximate,
            hasRoundedToZero: converted.values.contains(where: \.hasRoundedToZero),
            unconvertedCurrencies: unconverted, missingRates: missing, overflowCurrencies: failed.isEmpty ? [] : [base]
        )
    }
}
