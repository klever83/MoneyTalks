import Domain
@testable import FeatureAccounts
import Foundation
import Testing

@Suite("Общий остаток на счетах")
struct BalanceSummaryTests {
    let day = "2026-12-15"
    let usd = ExchangeRateKey(currency: .usd, day: "2026-12-15")
    let eur = ExchangeRateKey(currency: .eur, day: "2026-12-15")
    let rub = ExchangeRateKey(currency: .rub, day: "2026-12-15")

    @Test("В отдельных валютах и без счетов нет общего итога и запросов")
    func separateOrEmpty() {
        let totals = [Money(minorUnits: 1_234, currency: .usd), Money(minorUnits: -125, currency: .eur)]
        let separate = BalanceSummary(totals: totals, mode: .perCurrency, day: day, rates: [usd: 3, eur: 4])
        #expect(separate.totals == totals)
        #expect(separate.overall == nil && separate.requiredRates.isEmpty)
        let empty = BalanceSummary(totals: [], mode: .converted(to: .usd), day: day, rates: [:])
        #expect(empty.overall == nil && empty.requiredRates.isEmpty)
    }

    @Test("Разные точности одного кода складываются без курса до единственного округления",
          arguments: [Currency.byn, Currency.usd])
    @MainActor
    func nativeCodePrecision(currency: Currency) {
        let mills = Currency(code: currency.code, minorUnitDigits: 3)
        let totals = AccountsViewModel.totals([
            Money(minorUnits: 1, currency: currency), Money(minorUnits: -5, currency: mills),
        ])
        for base in [currency, mills] {
            let summary = BalanceSummary(totals: totals, mode: .converted(to: base), day: day, rates: [:])
            #expect(summary.requiredRates.isEmpty && summary.missingRates.isEmpty)
            #expect(summary.overall == Money(minorUnits: base == currency ? 1 : 5, currency: base))
        }
    }

    @Test("У BYN с тремя знаками курс единица, без действительного курса USD общий остаток недоступен")
    func bynPrecisionRate() {
        let mills = Currency(code: "BYN", minorUnitDigits: 3)
        let amounts = [Money(3, currency: mills), Money(1, currency: .usd)]
        for base in [mills, .usd] {
            for rates in [[:], [usd: Decimal.zero]] {
                let partial = BalanceSummary(totals: amounts, mode: .converted(to: base), day: day, rates: rates)
                #expect(partial.overall == nil && partial.totals == amounts)
                #expect(partial.requiredRates == [usd] && partial.missingRates == [usd])
            }
            let valid = BalanceSummary(totals: amounts, mode: .converted(to: base), day: day, rates: [usd: 3])
            #expect(valid.requiredRates == [usd] && valid.missingRates.isEmpty)
            #expect(valid.overall == Money(base == mills ? 6 : 2, currency: base))
        }
    }

    @Test("Счёт в основной валюте и нулевые остатки обходятся без курсов")
    func nativeAndZero() {
        let debt = Money(minorUnits: -125, currency: .usd)
        let summary = BalanceSummary(totals: [debt, .zero(.rub)], mode: .converted(to: .usd), day: day, rates: [:])
        #expect(summary.overall == debt)
        #expect(summary.requiredRates.isEmpty)
        let zero = BalanceSummary(totals: [.zero(.byn)], mode: .converted(to: .eur), day: day, rates: [:])
        #expect(zero.overall == .zero(.eur))
        #expect(zero.requiredRates.isEmpty)
    }

    @Test("Все валюты переводятся через BYN в выбранную основную валюту", arguments: [
        (Currency.byn, Int64(750)), (.usd, 250), (.eur, 200), (.rub, 25_000),
    ])
    func changeBase(base: Currency, expected: Int64) {
        let totals = [Money(3, currency: .byn), Money(4, currency: .usd), Money(-2, currency: .eur)]
        let summary = BalanceSummary(
            totals: totals, mode: .converted(to: base), day: day, rates: [usd: 3, eur: 3.75, rub: 0.03]
        )
        #expect(summary.overall == Money(minorUnits: expected, currency: base))
        #expect(summary.requiredRates == (base == .rub ? [usd, eur, rub] : [usd, eur]))
        #expect(summary.missingRates.isEmpty)
    }

    @Test("Без сегодняшнего курса исходной или основной валюты частичная сумма не становится балансом")
    func missingRates() {
        let totals = [Money(1, currency: .usd), Money(5, currency: .eur), Money(15, currency: .byn)]
        let yesterday = ExchangeRateKey(currency: .usd, day: "2026-12-14")
        let mode = AmountDisplayMode.converted(to: .eur)
        let missing = BalanceSummary(totals: totals, mode: mode, day: day, rates: [yesterday: 3, eur: 0, usd: -1])
        #expect(missing.overall == nil)
        #expect(missing.totals == totals)
        #expect(missing.missingRates == [usd, eur])
        let source = BalanceSummary(totals: totals, mode: mode, day: day, rates: [yesterday: 3, eur: 4])
        #expect(source.overall == nil && source.missingRates == [usd])
        let target = BalanceSummary(totals: totals, mode: mode, day: day, rates: [usd: 3])
        #expect(target.overall == nil && target.missingRates == [eur])
    }

    @Test("Частичная загрузка не зацикливается, повтор запрашивает только пропуски")
    @MainActor
    func partialLoadAndRetry() async throws {
        let cache = TestRateCache()
        let rates = BalanceRates(
            cache: { _ in AsyncThrowingStream(unfolding: { await cache.next() }) },
            load: { await cache.record($0) }
        )
        let keys: Set<ExchangeRateKey> = [usd, eur]
        #expect(rates.isLoading(keys))

        func observe(_ snapshots: [[ExchangeRateKey: Decimal]]) async throws {
            await cache.prepare(snapshots)
            try await rates.observe(keys)
            for _ in 0..<500 {
                if !rates.isLoading(keys.subtracting(rates.values.keys)) { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            Issue.record("Не дождались обновления курсов")
        }

        try await observe([[:], [usd: 3]])
        #expect(await cache.requests == [keys])
        let partial = BalanceSummary(
            totals: [Money(1, currency: .usd), Money(1, currency: .eur)],
            mode: .converted(to: .byn), day: day, rates: rates.values
        )
        #expect(partial.overall == nil && partial.missingRates == [eur])

        // Повтор заново читает кэш. В нём остался курс USD с первой попытки.
        try await observe([[usd: 3], [usd: 3, eur: 4]])
        let complete = BalanceSummary(totals: partial.totals, mode: .converted(to: .byn), day: day, rates: rates.values)
        #expect(complete.overall == Money(7, currency: .byn))

        // Восстановили базу без ранее известного курса.
        try await observe([[usd: 3, eur: 4], [eur: 4]])
        #expect(await cache.requests == [keys, [eur], [usd]])
    }

    @Test("При переводе между своими счетами округляется только окончательная сумма", arguments: [Int64(1), -1])
    @MainActor
    func roundOnce(sign: Int64) {
        // По 0,1 RUB на двух счетах и 0,01 BYN при пересчёте по отдельности дали бы ноль.
        let accounts = [
            Money(minorUnits: 10 * sign, currency: .rub), Money(minorUnits: 10 * sign, currency: .rub),
            Money(minorUnits: sign, currency: .byn),
        ]
        let totals = AccountsViewModel.totals(accounts)
        let summary = BalanceSummary(totals: totals, mode: .converted(to: .usd), day: day, rates: [rub: 0.03, usd: 3])
        #expect(summary.overall == Money(minorUnits: sign, currency: .usd))

        // После переноса 0,1 RUB со второго счёта на первый результат тот же.
        let moved = [Money(minorUnits: 20 * sign, currency: .rub), Money.zero(.rub), accounts[2]]
        #expect(AccountsViewModel.totals(moved) == totals)
    }

    @Test("Крупный остаток сохраняет копейки, а выход за диапазон Money не меняет знак баланса")
    @MainActor
    func largeBalances() {
        let large = Money(minorUnits: .max, currency: .usd)
        let cent = Money(minorUnits: 1, currency: .usd)
        #expect(AccountsViewModel.totals([large, cent, cent.negated]) == [large])
        #expect(AccountsViewModel.totals([large, cent]).isEmpty)
        let overflow = BalanceSummary(totals: [large], mode: .converted(to: .byn), day: day, rates: [usd: 3])
        #expect(overflow.overall == nil)
        let exact = BalanceSummary(totals: [large], mode: .converted(to: .byn), day: day, rates: [usd: 1])
        #expect(exact.overall == Money(minorUnits: .max, currency: .byn))
    }

    @Test("Диапазон Money проверяется с учётом округления на обеих границах", arguments: [Int64.max, Int64.min])
    func roundedRange(limit: Int64) {
        let edge = Money(minorUnits: limit, currency: .byn)
        let foreign = Money(minorUnits: limit.signum(), currency: .rub)
        func total(rate: Decimal) -> Money? {
            BalanceSummary(
                totals: [edge, foreign], mode: .converted(to: .byn), day: day, rates: [rub: rate]
            ).overall
        }

        #expect(total(rate: 0.03) == edge)
        #expect(total(rate: 0.4999) == edge)
        #expect(total(rate: 0.5) == nil)
        #expect(total(rate: 0.5001) == nil)
    }

    @Test("Половина копейки округляется от нуля даже при периодической десятичной дроби кросс-курса")
    func halfMinorUnit() {
        let totals = [Money(minorUnits: -3, currency: .byn)]
        let summary = BalanceSummary(totals: totals, mode: .converted(to: .usd), day: day, rates: [usd: 6])
        #expect(summary.overall == Money(minorUnits: -1, currency: .usd))
    }
}

/// Воспроизводит ответы кэша и фиксирует запросы без обращения к сети.
private actor TestRateCache {
    private var snapshots: [[ExchangeRateKey: Decimal]] = []
    private(set) var requests: [Set<ExchangeRateKey>] = []

    func prepare(_ snapshots: [[ExchangeRateKey: Decimal]]) {
        self.snapshots = snapshots
    }

    func next() -> [ExchangeRateKey: Decimal]? {
        snapshots.isEmpty ? nil : snapshots.removeFirst()
    }

    func record(_ keys: Set<ExchangeRateKey>) {
        requests.append(keys)
    }
}
