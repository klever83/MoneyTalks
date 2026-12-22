import Analytics
import Domain
import Foundation
import Testing

@Suite("Пересчёт в основную валюту")
struct CurrencyConversionTests {
    let interval = DateInterval(start: Date(timeIntervalSince1970: 0), duration: 86_400 * 31)
    let food = FinanceCategory.ID()

    func key(_ currency: Currency, _ day: String) -> ExchangeRateKey {
        ExchangeRateKey(currency: currency, day: day)
    }

    @Test("Курс на день, иначе ближайший ранний, иначе ближайший поздний; BYN всегда 1")
    func rateLookup() throws {
        let table = RateTable([
            key(.usd, "2026-10-05"): 3.2,
            key(.usd, "2026-10-07"): 3.3,
        ])
        #expect(table.rate(for: .usd, on: "2026-10-05")?.rate == 3.2)
        #expect(table.rate(for: .usd, on: "2026-10-05")?.isExact == true)
        let between = try #require(table.rate(for: .usd, on: "2026-10-06"))
        #expect(between.rate == 3.2 && !between.isExact)
        #expect(table.rate(for: .usd, on: "2026-10-09")?.rate == 3.3)
        #expect(table.rate(for: .usd, on: "2026-10-01")?.rate == 3.2)
        #expect(table.rate(for: .eur, on: "2026-10-05") == nil)
        #expect(table.rate(for: .byn, on: "2026-10-05")?.rate == 1)
    }

    @Test("Один код с разной точностью не требует курса ни в одном направлении",
          arguments: ["BYN", "USD"])
    func nativePrecision(code: String) {
        let cents = Currency(code: code)
        let mills = Currency(code: code, minorUnitDigits: 3)
        for (from, to, units, expected) in [(mills, cents, Int64(1_000), Int64(100)), (cents, mills, 100, 1_000)] {
            let item = CategoryTotal(categoryID: food, side: .income, amount: Money(minorUnits: units, currency: from))
            for asDaily in [false, true] {
                let report = CurrencyConversion.summary(
                    interval: interval, base: to, totals: asDaily ? [] : [item],
                    daily: asDaily ? [daily(units, currency: from)] : [], rates: RateTable([:])
                )
                #expect(report.currencies == [to] && !report.isIncomplete)
                #expect(report.incomeExpense(in: to)?.income == Money(minorUnits: expected, currency: to))
            }
        }
    }

    @Test("Разные единицы одного кода складываются до округления, включая возврат больше покупки")
    func mixedPrecisionRounding() {
        let mills = Currency(code: "BYN", minorUnitDigits: 3)
        let fine = Currency(code: "BYN", minorUnitDigits: 4)
        for sign: Int64 in [1, -1] {
            let native = CategoryTotal(categoryID: food, side: .income, amount: Money(minorUnits: sign, currency: .byn))
            let rows = [daily(-sign * 6, currency: mills), daily(sign * 10, currency: fine, day: "2026-10-06")]
            // 0,01 − 0,006 + 0,001 = 0,005. Округление до сложения дало бы ноль.
            let result = CurrencyConversion.summary(
                interval: interval, base: .byn, totals: [native], daily: rows, rates: RateTable([:])
            )
            #expect(!result.isIncomplete && result.totals == [native])
            let foreign = CurrencyConversion.summary(
                interval: interval, base: .usd, totals: [],
                daily: [daily(sign, currency: .byn), daily(-sign * 5, currency: mills)],
                rates: RateTable([key(.usd, "2026-10-05"): 1])
            )
            #expect(!foreign.isIncomplete && foreign.incomeExpense(in: .usd)?.income.minorUnits == sign)
        }
    }

    @Test("Отличаем округление ненулевой суммы к нулю от полного возврата")
    func roundedToZero() {
        let mills = Currency(code: "BYN", minorUnitDigits: 3)
        for units: Int64 in [-5, -4, 0, 4, 5] {
            let result = CurrencyConversion.summary(
                interval: interval, base: .byn, totals: [],
                daily: [daily(10, currency: mills), daily(units - 10, currency: mills)], rates: RateTable([:])
            )
            #expect(result.hasRoundedToZero == (abs(units) == 4))
            #expect(result.incomeExpense(in: .byn)?.income.minorUnits == (abs(units) == 5 ? units.signum() : 0))
        }
    }

    @Test("Расходы в долларах пересчитываются по курсу на день и складываются с рублёвыми")
    func convertsToBYN() {
        let summary = CurrencyConversion.summary(
            interval: interval,
            base: .byn,
            totals: [CategoryTotal(categoryID: food, side: .expense, amount: Money(minorUnits: 1_000, currency: .byn))],
            daily: [
                DailyCategoryTotal(categoryID: food, side: .expense, amount: Money(minorUnits: 500, currency: .usd), day: "2026-10-05"),
                DailyCategoryTotal(categoryID: food, side: .expense, amount: Money(minorUnits: 100, currency: .usd), day: "2026-10-07"),
            ],
            rates: RateTable([key(.usd, "2026-10-05"): 3.2, key(.usd, "2026-10-07"): 3.3])
        )
        // 10 BYN + 5 USD × 3,2 + 1 USD × 3,3 = 29,30 BYN.
        #expect(summary.totals == [CategoryTotal(categoryID: food, side: .expense, amount: Money(minorUnits: 2_930, currency: .byn))])
        #expect(!summary.isApproximate && summary.missingRates.isEmpty && summary.unconvertedCurrencies.isEmpty)
    }

    @Test("Нет курса основной валюты: не учтённой считается она, а не валюта операции")
    func missingBaseRate() {
        let summary = CurrencyConversion.summary(
            interval: interval,
            base: .usd,
            totals: [],
            daily: [DailyCategoryTotal(categoryID: nil, side: .expense, amount: Money(minorUnits: 500, currency: .byn), day: "2026-10-06")],
            rates: RateTable([:])
        )
        #expect(summary.totals.isEmpty && !summary.isApproximate)
        #expect(summary.incomeExpense(in: .usd) == nil && summary.expenses(in: .usd) == nil)
        #expect(summary.unconvertedCurrencies == [.usd])
        #expect(summary.missingRates == [key(.usd, "2026-10-06")])
    }

    @Test("Нет курса на день — ближайший и пометка; нет курса совсем — операция не входит в итог")
    func approximate() {
        let summary = CurrencyConversion.summary(
            interval: interval,
            base: .byn,
            totals: [],
            daily: [
                DailyCategoryTotal(categoryID: nil, side: .expense, amount: Money(minorUnits: 500, currency: .usd), day: "2026-10-06"),
                DailyCategoryTotal(categoryID: nil, side: .expense, amount: Money(minorUnits: 900, currency: .eur), day: "2026-10-06"),
            ],
            rates: RateTable([key(.usd, "2026-10-05"): 3.2])
        )
        #expect(summary.totals == [CategoryTotal(categoryID: nil, side: .expense, amount: Money(minorUnits: 1_600, currency: .byn))])
        #expect(summary.isApproximate)
        #expect(summary.unconvertedCurrencies == [.eur])
        #expect(summary.missingRates == [key(.usd, "2026-10-06"), key(.eur, "2026-10-06")])
    }

    @Test("Основная валюта не BYN: рубли и евро пересчитываются через курс основной на тот же день")
    func convertsToUSD() {
        let summary = CurrencyConversion.summary(
            interval: interval,
            base: .usd,
            totals: [CategoryTotal(categoryID: food, side: .income, amount: Money(minorUnits: 200, currency: .usd))],
            daily: [
                DailyCategoryTotal(categoryID: food, side: .income, amount: Money(minorUnits: 3_200, currency: .byn), day: "2026-10-05"),
                DailyCategoryTotal(categoryID: food, side: .income, amount: Money(minorUnits: 1_000, currency: .eur), day: "2026-10-05"),
            ],
            rates: RateTable([key(.usd, "2026-10-05"): 3.2, key(.eur, "2026-10-05"): 3.52])
        )
        // 2 USD + 32 BYN / 3,2 + 10 EUR × 3,52 / 3,2 = 2 + 10 + 11 = 23 USD.
        #expect(summary.totals == [CategoryTotal(categoryID: food, side: .income, amount: Money(minorUnits: 2_300, currency: .usd))])
        #expect(!summary.isApproximate)
    }

    private func daily(_ units: Int64, currency: Currency = .usd, day: String = "2026-10-05") -> DailyCategoryTotal {
        DailyCategoryTotal(categoryID: food, side: .income, amount: Money(minorUnits: units, currency: currency), day: day)
    }

    @Test("Граница проверяется после округления до копейки в обе стороны", arguments: [
        (Int64(1), "9223372036854775807.49", Optional(Int64.max)),
        (1, "9223372036854775807.5", nil),
        (-1, "9223372036854775808.49", .some(.min)),
        (-1, "9223372036854775808.5", nil),
        (1, "1e90", nil),
    ])
    func roundedLimits(units: Int64, text: String, expected: Int64?) throws {
        let rate = try #require(Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")))
        let result = CurrencyConversion.summary(
            interval: interval, base: .byn, totals: [], daily: [daily(units)],
            rates: RateTable([key(.usd, "2026-10-05"): rate])
        )
        #expect(result.incomeExpense(in: .byn)?.income.minorUnits == expected)
        #expect(result.overflowCurrencies.contains(.byn) == (expected == nil))
    }

    @Test("Кросс-курс округляет точную половину от нуля, учитывает разрядность и длинные курсы")
    func exactRatio() throws {
        for units: Int64 in [-3, 3] {
            let result = CurrencyConversion.summary(
                interval: interval, base: .eur, totals: [], daily: [daily(units)],
                rates: RateTable([key(.usd, "2026-10-05"): 1, key(.eur, "2026-10-05"): 6])
            )
            #expect(result.incomeExpense(in: .eur)?.income.minorUnits == units.signum())
        }
        func rounded(
            _ units: Int128, from: Currency, to: Currency, sourceRate: Decimal, targetRate: Decimal
        ) -> Int128? {
            var sum = Money.ConversionSum()
            sum.add(units, from: from, to: to, sourceRate: sourceRate, targetRate: targetRate)
            return sum.minorUnits()
        }
        let whole = Currency(code: "JPY", minorUnitDigits: 0)
        #expect(rounded(1, from: whole, to: .usd, sourceRate: 1, targetRate: 6) == 17)
        #expect(rounded(-50, from: .usd, to: whole, sourceRate: 1, targetRate: 1) == -1)
        let rate = try #require(Decimal(string: "12345678901234567890123456789012345678"))
        let units = Int128(Int64.max)
        #expect(rounded(units, from: .usd, to: .eur, sourceRate: rate, targetRate: rate) == units)
    }

    @Test("Переполнение отдельного дня и суммы с основной валютой устраняется возвратом")
    func convertedRefund() {
        let native = CategoryTotal(categoryID: food, side: .income, amount: Money(minorUnits: 1, currency: .byn))
        let rows = [daily(.max), daily(-Int64.max + 1, day: "2026-10-06")]
        let rates = RateTable([key(.usd, "2026-10-05"): 2, key(.usd, "2026-10-06"): 2])
        for daily in [rows, Array(rows.reversed())] {
            let result = CurrencyConversion.summary(interval: interval, base: .byn, totals: [native], daily: daily, rates: rates)
            #expect(result.incomeExpense(in: .byn)?.income.minorUnits == 3)
        }
        let failed = CurrencyConversion.summary(
            interval: interval, base: .byn, totals: [native], daily: [daily(Int64.max / 2 + 1)], rates: rates
        )
        #expect(failed.totals.isEmpty && failed.overflowCurrencies == [.byn])
        #expect(failed.incomeExpense(in: .byn) == nil)
    }

    @Test("Допустимые по отдельности итоги превышают границу вместе с основной валютой")
    func nativePlusConverted() {
        let native = CategoryTotal(categoryID: food, side: .income, amount: Money(minorUnits: .max, currency: .byn))
        let rates = RateTable([key(.usd, "2026-10-05"): 1, key(.usd, "2026-10-06"): 1])
        let failed = CurrencyConversion.summary(
            interval: interval, base: .byn, totals: [native], daily: [daily(1)], rates: rates
        )
        #expect(failed.overflowCurrencies == [.byn] && failed.incomeExpense(in: .byn) == nil)
        let restored = CurrencyConversion.summary(
            interval: interval, base: .byn, totals: [native], daily: [daily(1), daily(-1, day: "2026-10-06")], rates: rates
        )
        #expect(restored.incomeExpense(in: .byn)?.income.minorUnits == .max)
    }

    @Test("Даже пересчёты за пределами Int128 могут взаимно погаситься до копейки")
    func veryLargeRefund() throws {
        let huge = try #require(Decimal(string: "1e90"))
        let rates = RateTable([key(.usd, "2026-10-05"): huge, key(.usd, "2026-10-06"): huge])
        let native = CategoryTotal(categoryID: food, side: .income, amount: Money(minorUnits: 1, currency: .byn))
        let rows = [daily(.max), daily(-Int64.max, day: "2026-10-06")]
        let result = CurrencyConversion.summary(interval: interval, base: .byn, totals: [native], daily: rows, rates: rates)
        #expect(result.incomeExpense(in: .byn)?.income.minorUnits == 1)
    }

    @Test("При отсутствии обоих курсов остаётся только явно неполный итог основной валюты")
    func bothRatesMissing() {
        let native = CategoryTotal(categoryID: food, side: .income, amount: Money(minorUnits: 1, currency: .eur))
        let day = "2026-10-05"
        let result = CurrencyConversion.summary(
            interval: interval, base: .eur, totals: [native], daily: [daily(500)],
            rates: RateTable([key(.usd, day): .nan, key(.eur, day): -1])
        )
        #expect(result.isIncomplete && !result.isApproximate && result.overflowCurrencies.isEmpty)
        #expect(result.unconvertedCurrencies == [.usd, .eur])
        #expect(result.missingRates == [key(.usd, day), key(.eur, day)])
        #expect(result.incomeExpense(in: .eur)?.income == native.amount)
    }

    @Test("Ошибка суммы сохраняет запрос точного курса, неверный курс не превращается в нулевой итог")
    func rateRecovery() {
        let rates = RateTable([key(.usd, "2026-10-04"): 3, key(.eur, "2026-10-05"): 0])
        let summary = CurrencyConversion.summary(
            interval: interval, base: .byn, totals: [], daily: [daily(.max), daily(100, currency: .eur)], rates: rates
        )
        #expect(summary.overflowCurrencies == [.byn] && summary.isApproximate)
        #expect(summary.missingRates == [key(.usd, "2026-10-05"), key(.eur, "2026-10-05")])
        #expect(summary.unconvertedCurrencies == [.eur])
    }
}
