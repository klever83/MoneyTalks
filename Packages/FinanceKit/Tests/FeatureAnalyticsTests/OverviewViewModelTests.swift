import Analytics
import Domain
@testable import FeatureAnalytics
import Foundation
import Persistence
import Testing

/// Без сети курсов нет. При восстановлении связи могут прийти не все.
actor RateRequests {
    private(set) var calls: [Set<ExchangeRateKey>] = []
    private var available: [ExchangeRateKey: Decimal] = [:]

    func respond(with rates: [ExchangeRateKey: Decimal]) {
        available = rates
    }

    func load(_ keys: Set<ExchangeRateKey>) -> [ExchangeRateKey: Decimal] {
        calls.append(keys)
        return available.filter { keys.contains($0.key) }
    }
}

@MainActor
@Suite("Обзор: view model")
struct OverviewViewModelTests {
    let database: AppDatabase
    let transactions: GRDBTransactionRepository
    let account = Account(name: "Карта", kind: .card, currency: .byn)
    let requests: RateRequests
    let model: OverviewViewModel

    init() throws {
        database = try AppDatabase.inMemory()
        transactions = GRDBTransactionRepository(database: database)
        let requests = RateRequests()
        self.requests = requests
        let cache = GRDBExchangeRateRepository(database: database)
        model = OverviewViewModel(
            analytics: GRDBAnalyticsRepository(database: database),
            categories: GRDBCategoryRepository(database: database),
            loadRates: { keys in
                do {
                    try await cache.save(requests.load(keys))
                } catch {
                    Issue.record(error)
                }
            }
        )
    }

    /// Ждёт, пока поток итогов доставит нужное состояние.
    func waitUntil(_ condition: () async -> Bool) async throws {
        var attempts = 0
        while await !condition(), attempts < 500 {
            try await Task.sleep(for: .milliseconds(10))
            attempts += 1
        }
        #expect(await condition())
    }

    func spend(_ minor: Int64, _ currency: Currency, at date: Date = .now) async throws {
        try await transactions.save([
            FinanceTransaction(
                accountID: account.id, bookedAt: date,
                amount: Money(minorUnits: -minor, currency: currency),
                merchantRaw: "Покупка", source: .manual
            ),
        ])
    }

    @Test("Итоги по каждой валюте: по умолчанию BYN, выбранная валюта переключает итоги")
    func perCurrency() async throws {
        try await GRDBAccountRepository(database: database).save(account)
        try await spend(1_000, .byn)
        try await spend(500, .usd)
        model.mode = .perCurrency
        let observing = Task { await model.observeSummaries() }
        defer { observing.cancel() }

        try await waitUntil { model.currencies == [.byn, .usd] }
        #expect(model.currency == .byn)
        #expect(model.totals.expense == Money(minorUnits: 1_000, currency: .byn))
        #expect(!model.isMonthEmpty)

        model.selectedCurrency = .usd
        #expect(model.currency == .usd)
        #expect(model.totals.expense == Money(minorUnits: 500, currency: .usd))
        #expect(model.history.count == OverviewViewModel.historyLength)
        #expect(model.missingRates.isEmpty)
        #expect(await requests.calls.isEmpty)
    }

    @Test("Курсы для выбранного месяца и остальных месяцев графика указываются отдельно")
    func separateMissingCurrencies() async throws {
        try await GRDBAccountRepository(database: database).save(account)
        let day = Date.now
        let last = try #require(Calendar.current.date(byAdding: .month, value: -1, to: day))
        try await spend(500, .usd, at: day)
        try await spend(600, .eur, at: last)
        model.mode = .converted(to: .byn)
        let observing = Task { await model.observeSummaries() }
        defer { observing.cancel() }
        try await waitUntil { model.missingRates.count == 2 }
        #expect(model.unconvertedCurrencies == [.usd])
        #expect(model.unconvertedHistory == [.eur])
        #expect(model.expenseChange == nil)
    }

    @Test("Без сети месяц не пустой, повтор после сбоя пересчитывает итоги и диаграмму без перезапуска")
    func missingRates() async throws {
        try await GRDBAccountRepository(database: database).save(account)
        let day = Date.now
        try await spend(500, .usd, at: day)
        model.mode = .converted(to: .byn)
        let observing = Task { await model.observeSummaries() }
        defer { observing.cancel() }

        try await waitUntil { model.unconvertedCurrencies == [.usd] && !model.isLoadingRates }
        #expect(model.currencies == [.byn])
        #expect(model.isMonthIncomplete && !model.isMonthEmpty)
        #expect(model.slices.isEmpty)
        #expect(model.totals.expense.minorUnits == 0)
        let key = ExchangeRateKey(currency: .usd, date: day)
        #expect(await requests.calls == [[key]])

        // Новые итоги без курса не запрашивают его снова.
        try await spend(1_000, .byn, at: day)
        try await waitUntil { model.totals.expense.minorUnits == 1_000 }
        #expect(model.isMonthIncomplete && model.slicesTotal.minorUnits == 1_000)
        #expect(await requests.calls == [[key]])

        await requests.respond(with: [key: 3.2])
        model.retryMissingRates()
        #expect(model.isLoadingRates)
        model.retryMissingRates()
        try await waitUntil { model.missingRates.isEmpty }
        #expect(model.totals.expense == Money(minorUnits: 2_600, currency: .byn))
        #expect(model.slicesTotal == model.totals.expense)
        #expect(!model.isMonthIncomplete && !model.isApproximate)
        #expect(await requests.calls == [[key], [key]])
    }

    @Test("Частичная загрузка не зацикливается, повтор запрашивает только недостающие дни и валюты")
    func partialRates() async throws {
        try await GRDBAccountRepository(database: database).save(account)
        let day = model.month
        let prior = try #require(Calendar.current.date(byAdding: .month, value: -1, to: day))
        try await spend(100, .usd, at: prior)
        try await spend(500, .usd, at: day)
        try await spend(200, .eur, at: day)
        try await spend(10_000, .rub, at: day)
        let usd = ExchangeRateKey(currency: .usd, date: day)
        let eur = ExchangeRateKey(currency: .eur, date: day)
        let rub = ExchangeRateKey(currency: .rub, date: day)
        let priorUSD = ExchangeRateKey(currency: .usd, date: prior)
        await requests.respond(with: [usd: 3, rub: 0.03])
        let observing = Task { await model.observeSummaries() }
        defer { observing.cancel() }

        try await waitUntil { model.unconvertedCurrencies == [.eur] && !model.isLoadingRates }
        #expect(model.slicesTotal.minorUnits == 1_800)
        #expect(model.isApproximate && model.expenseChange == nil)
        #expect(await requests.calls == [[usd, eur, rub, priorUSD]])

        await requests.respond(with: [eur: 4])
        model.retryMissingRates()
        try await waitUntil { model.missingRates == [priorUSD] && !model.isLoadingRates }
        #expect(!model.isMonthIncomplete && model.isApproximate)
        #expect(model.slicesTotal.minorUnits == 2_600)

        await requests.respond(with: [priorUSD: 3.1])
        model.retryMissingRates()
        try await waitUntil { model.missingRates.isEmpty }
        #expect(model.previous?.incomeExpense(in: .byn).expense.minorUnits == 310)
        #expect(!model.isApproximate)
        #expect(await requests.calls == [[usd, eur, rub, priorUSD], [eur, priorUSD], [priorUSD]])
    }

    @Test("Смена основной валюты повторяет нужный запрос, отдельные валюты обходятся без курсов", arguments: [
        (Currency.usd, Decimal(3), Int64(200)), (.eur, 3.75, 180), (.rub, 0.03, 10_100),
    ])
    func switchMode(base: Currency, rate: Decimal, expected: Int64) async throws {
        try await GRDBAccountRepository(database: database).save(account)
        try await spend(300, .byn, at: model.month)
        try await spend(100, base, at: model.month)
        let key = ExchangeRateKey(currency: base, date: model.month)
        let initial = Task { await model.observeSummaries() }
        try await waitUntil { model.isMonthIncomplete && !model.isLoadingRates }
        initial.cancel()

        model.mode = .perCurrency
        let separate = Task { await model.observeSummaries() }
        try await waitUntil { model.currencies == [.byn, base] }
        model.retryMissingRates()
        #expect(!model.isMonthIncomplete && model.missingRates.isEmpty)
        separate.cancel()

        await requests.respond(with: [key: rate])
        model.mode = .converted(to: base)
        let converted = Task { await model.observeSummaries() }
        defer { converted.cancel() }
        try await waitUntil { model.totals.expense == Money(minorUnits: expected, currency: base) }
        #expect(await requests.calls == [[key], [key]])
    }

    @Test("Восстановление копии без курсов заново запрашивает уже загруженный день")
    func restoreWithoutRates() async throws {
        try await GRDBAccountRepository(database: database).save(account)
        try await spend(100, .eur, at: model.month)
        let backup = GRDBBackupService(database: database)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        try await backup.exportBackup(to: file)

        let key = ExchangeRateKey(currency: .eur, date: model.month)
        await requests.respond(with: [key: 3.5])
        let observing = Task { await model.observeSummaries() }
        defer { observing.cancel() }
        try await waitUntil { model.slicesTotal.minorUnits == 350 }
        await requests.respond(with: [key: 3.6])
        try await backup.restoreBackup(from: file)
        try await waitUntil { model.slicesTotal.minorUnits == 360 }
        #expect(await requests.calls == [[key], [key]])
    }

    @Test("Пустой месяц предлагает импорт; следующий месяц после текущего недоступен")
    func emptyMonthAndNavigation() async throws {
        let observing = Task { await model.observeSummaries() }
        defer { observing.cancel() }
        try await waitUntil { model.summaries.count == OverviewViewModel.historyLength }
        #expect(model.isMonthEmpty)
        #expect(model.slices.isEmpty)
        #expect(model.expenseChange == nil)

        #expect(model.isCurrentMonth)
        model.shiftMonth(by: -1)
        #expect(!model.isCurrentMonth)
        model.shiftMonth(by: 1)
        #expect(model.isCurrentMonth)
    }

    /// Экран переподписывается на итоги через `.task(id:)` при смене месяца; здесь то же вручную.
    @Test("Сдвиг на прошлый месяц: итоги и сравнение считаются по нему")
    func previousMonth() async throws {
        try await GRDBAccountRepository(database: database).save(account)
        let lastMonth = try #require(Calendar.current.date(byAdding: .month, value: -1, to: .now))
        try await spend(700, .byn, at: lastMonth)

        let current = Task { await model.observeSummaries() }
        try await waitUntil { model.summaries.count == OverviewViewModel.historyLength }
        #expect(model.isMonthEmpty)
        current.cancel()

        model.shiftMonth(by: -1)
        let previous = Task { await model.observeSummaries() }
        defer { previous.cancel() }
        try await waitUntil { model.totals.expense.minorUnits == 700 }
        #expect(!model.isMonthEmpty)
        #expect(model.history.last?.expense.minorUnits == 700)
    }
}
