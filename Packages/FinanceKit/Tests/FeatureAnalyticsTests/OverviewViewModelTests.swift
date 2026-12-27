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

    @Test("Выбор декабря совпадает с кнопкой из января, повторный тап не сдвигает окно")
    func selectDecember() async throws {
        model.month = try #require(Calendar.current.date(from: DateComponents(year: 2026, month: 1, day: 15)))
        let anchor = model.historyEnd
        let months = Totals.months(endingAt: anchor, count: 6).map(\.start)
        let december = months[4]
        let january = months[5]
        try await GRDBAccountRepository(database: database).save(account)
        let groceries = FinanceCategory.systemID(for: "groceries")
        try await transactions.save([
            FinanceTransaction(
                accountID: account.id, bookedAt: december, amount: Money(minorUnits: -175, currency: .byn),
                merchantRaw: "Тест", categoryID: groceries, source: .manual
            ),
        ])
        try await spend(200, .byn, at: months[3])
        try await spend(125, .byn, at: december)
        try await spend(450, .byn, at: january)
        let observing = Task { await model.observeSummaries() }
        defer { observing.cancel() }
        try await waitUntil { model.current != nil }

        model.selectMonth(december)
        model.selectMonth(december)
        #expect(model.month == december && model.historyEnd == anchor)
        #expect(model.history?.map(\.month) == months)
        #expect(model.totals?.expense.minorUnits == 300 && model.expenseChange == 0.5)
        #expect(model.breakdown?.slices.first?.categoryID == groceries)
        let totals = model.totals
        let slices = model.breakdown?.slices
        let previous = model.previous

        model.selectMonth(january)
        #expect(model.month == january && model.historyEnd == anchor)
        #expect(model.totals?.expense.minorUnits == 450 && model.previous?.interval.start == december)
        observing.cancel()
        model.shiftMonth(by: -1)
        #expect(model.current == nil && model.summaries.isEmpty)
        let shifted = Task { await model.observeSummaries() }
        defer { shifted.cancel() }
        try await waitUntil { model.current != nil }
        #expect(model.history?.last?.month == december)
        #expect(model.totals == totals && model.previous == previous)
        #expect(model.breakdown?.slices == slices && model.expenseChange == 0.5)
    }

    @Test("Первый столбец сравнивается со скрытым месяцем, его валюты не входят в выбор")
    func firstMonthAndCurrencies() async throws {
        model.mode = .perCurrency
        model.selectedCurrency = .usd
        let months = Totals.months(endingAt: model.month, count: 7).map(\.start)
        try await GRDBAccountRepository(database: database).save(account)
        try await spend(50, .eur, at: months[0])
        try await spend(100, .usd, at: months[0])
        try await spend(125, .usd, at: months[1])
        try await spend(1, .usd, at: months[2])
        try await spend(300, .byn, at: months[6])
        let observing = Task { await model.observeSummaries() }
        defer { observing.cancel() }
        try await waitUntil { model.current != nil }
        #expect(model.currencies == [.byn, .usd])
        #expect(model.history?.map(\.expense.minorUnits) == [125, 1, 0, 0, 0, 0])

        model.selectMonth(months[1])
        #expect(model.previous?.interval.start == months[0] && model.expenseChange == 0.25)
        model.selectMonth(months[0])
        #expect(model.month == months[1] && model.currencies == [.byn, .usd])
        model.selectMonth(months[2])
        #expect(model.totals?.expense == Money(minorUnits: 1, currency: .usd))
        model.selectMonth(months[3])
        #expect(model.isMonthEmpty && model.totals?.expense == .zero(.usd))
        #expect(model.breakdown?.slices.isEmpty == true)
        #expect(model.history?.map(\.month) == Array(months.dropFirst()))
        #expect(model.mode == .perCurrency && model.currency == .usd && model.selectedCurrency == .usd)
        #expect(await requests.calls.isEmpty)

        model.shiftMonth(by: 1)
        #expect(model.month == months[4] && model.historyEnd == months[4])
    }

    @Test("Курс скрытого месяца нужен только при выборе первого столбца, неполный итог отмечен отдельно")
    func selectionWithMissingRates() async throws {
        let months = Totals.months(endingAt: model.month, count: 7).map(\.start)
        try await GRDBAccountRepository(database: database).save(account)
        try await spend(100, .eur, at: months[0])
        try await spend(450, .byn, at: months[1])
        try await spend(100, .usd, at: months[4])
        try await spend(175, .byn, at: months[4])
        let hidden = ExchangeRateKey(currency: .eur, date: months[0])
        let visible = ExchangeRateKey(currency: .usd, date: months[4])
        let observing = Task { await model.observeSummaries() }
        defer { observing.cancel() }
        try await waitUntil { model.current != nil && !model.isLoadingRates }
        #expect(model.missingRates == [visible] && model.unconvertedHistory == [.usd])
        #expect(model.history?[3].isIncomplete == true)
        model.selectMonth(months[4])
        #expect(model.isMonthIncomplete && model.unconvertedCurrencies == [.usd])
        #expect(model.unconvertedHistory.isEmpty && model.expenseChange == nil)
        #expect(model.totals?.expense == Money(minorUnits: 175, currency: .byn))
        #expect(await requests.calls == [[visible]])

        await requests.respond(with: [hidden: 3])
        model.selectMonth(months[1])
        model.selectMonth(months[1])
        #expect(model.expenseChange == nil && !model.isMonthIncomplete)
        #expect(model.unconvertedCurrencies.isEmpty && model.unconvertedHistory == [.usd])
        try await waitUntil { model.expenseChange == 0.5 }
        #expect(model.mode == .converted(to: .byn) && model.currencies == [.byn])
        #expect(model.month == months[1] && model.history?.first?.month == months[1])
        #expect(await requests.calls == [[visible], [hidden]])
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
        #expect(model.totals?.expense == Money(minorUnits: 1_000, currency: .byn))
        #expect(!model.isMonthEmpty)

        model.selectedCurrency = .usd
        #expect(model.currency == .usd)
        #expect(model.totals?.expense == Money(minorUnits: 500, currency: .usd))
        #expect(model.history?.count == OverviewViewModel.historyLength)
        #expect(model.missingRates.isEmpty)
        #expect(await requests.calls.isEmpty)
    }

    @Test("В истории один пункт на код, доли и сравнение учитывают разный масштаб месяцев")
    func mixedPrecisionHistory() async throws {
        model.mode = .perCurrency
        model.month = Date(timeIntervalSince1970: 1_792_065_600)
        let mills = Currency(code: "BYN", minorUnitDigits: 3)
        let cash = Account(name: "Наличные", kind: .cash, currency: mills)
        for item in [account, cash] { try await GRDBAccountRepository(database: database).save(item) }
        let previous = try #require(Calendar.current.date(byAdding: .month, value: -1, to: model.month))
        try await transactions.save([
            FinanceTransaction(
                accountID: cash.id, bookedAt: previous, amount: Money(minorUnits: -1_000, currency: mills),
                merchantRaw: "Тест", source: .manual
            ),
        ])
        try await spend(125, .byn, at: model.month)
        let observing = Task { await model.observeSummaries() }
        defer { observing.cancel() }
        try await waitUntil { model.current != nil }
        #expect(model.currencies.map(\.code) == ["BYN"])
        #expect(model.expenseChange == 0.25)
        #expect(model.breakdown?.total == Money(minorUnits: 125, currency: .byn))
        #expect(model.history?.suffix(2).map(\.expense.decimalValue) == [1, 1.25])
        #expect(await requests.calls.isEmpty)
    }

    @Test("Переполнение в разных категориях видно в одной валюте, возврат восстанавливает только итог")
    func perCurrencyOverflow() async throws {
        model.mode = .perCurrency
        model.month = Date(timeIntervalSince1970: 1_792_065_600)
        let cash = Account(name: "Наличные", kind: .cash, currency: .byn)
        let usd = Account(name: "Карта USD", kind: .card, currency: .usd)
        for item in [account, cash, usd] { try await GRDBAccountRepository(database: database).save(item) }
        func entry(_ units: Int64, on item: Account, category: String? = nil) -> FinanceTransaction {
            FinanceTransaction(
                accountID: item.id, bookedAt: model.month,
                amount: Money(minorUnits: units, currency: item.currency), merchantRaw: "Тест",
                categoryID: category.map { FinanceCategory.systemID(for: $0) }, source: .manual
            )
        }
        let extra = entry(-1, on: cash)
        try await transactions.save([entry(-Int64.max, on: account, category: "groceries"), extra, entry(-300, on: usd)])
        let observing = Task { await model.observeSummaries() }
        defer { observing.cancel() }
        try await waitUntil { model.isMonthOverflow }
        #expect(model.currencies == [.byn, .usd] && !model.isMonthEmpty)
        #expect(model.totals == nil && model.breakdown == nil && model.history == nil)
        #expect(model.expenseChange == nil && model.errorMessage == nil)
        model.selectedCurrency = .usd
        #expect(!model.isMonthOverflow && model.totals?.expense.minorUnits == 300)
        #expect(model.breakdown?.total.minorUnits == 300)
        #expect(model.isMonthIncomplete && model.overflowCurrencies == [.byn])
        #expect(model.unconvertedCurrencies.isEmpty && model.missingRates.isEmpty)
        model.selectedCurrency = .byn

        try await transactions.save([entry(1, on: cash, category: "transport")])
        try await waitUntil { model.totals?.expense.minorUnits == .max }
        #expect(model.breakdown == nil && !model.isMonthOverflow && !model.isMonthIncomplete)
        #expect(model.history?.last?.expense.minorUnits == .max)
        try await transactions.delete(extra.id)
        try await waitUntil { model.breakdown?.total.minorUnits == .max }
        #expect(model.totals?.expense.minorUnits == Int64.max - 1)
        #expect(await requests.calls.isEmpty)
    }

    @Test("Неверный или пропущенный курс оставляет только помеченную часть сумм до исправления",
          arguments: [nil, Decimal(0), Decimal(-1), Decimal.nan] as [Decimal?])
    func incompleteConversion(invalid: Decimal?) async throws {
        model.month = Date(timeIntervalSince1970: 1_792_065_600)
        let usd = Account(name: "Карта USD", kind: .card, currency: .usd)
        for item in [account, usd] { try await GRDBAccountRepository(database: database).save(item) }
        let cache = GRDBExchangeRateRepository(database: database)
        let key = ExchangeRateKey(currency: .usd, date: model.month)
        if let invalid { try await cache.save([key: invalid]) }
        try await spend(150, .byn, at: model.month)
        try await transactions.save([
            FinanceTransaction(
                accountID: usd.id, bookedAt: model.month, amount: Money(minorUnits: -100, currency: .usd),
                merchantRaw: "Тест", source: .manual
            )
        ])
        let observing = Task { await model.observeSummaries() }
        defer { observing.cancel() }
        try await waitUntil { model.unconvertedCurrencies == [.usd] && !model.isLoadingRates }
        #expect(model.isMonthIncomplete && !model.isMonthOverflow && model.missingRates == [key])
        #expect(model.totals?.expense.minorUnits == 150 && model.breakdown?.total.minorUnits == 150)
        #expect(await requests.calls == [[key]])

        let prior = ExchangeRateKey(currency: .usd, date: model.month.addingTimeInterval(-86_400))
        try await cache.save([prior: 2])
        try await waitUntil { model.totals?.expense.minorUnits == 350 }
        #expect(model.isMonthIncomplete && model.isApproximate && model.unconvertedCurrencies.isEmpty)
        #expect(model.missingRates == [key] && model.overflowCurrencies.isEmpty)

        try await cache.save([key: 3])
        try await waitUntil { model.totals?.expense.minorUnits == 450 }
        #expect(!model.isMonthIncomplete && model.missingRates.isEmpty)
    }

    @Test("Переполнение другой валюты в истории не скрывает выбранный месяц и снимается после правки")
    func incompleteHistory() async throws {
        model.mode = .perCurrency
        model.month = Date(timeIntervalSince1970: 1_792_065_600)
        let previous = try #require(Calendar.current.date(byAdding: .month, value: -1, to: model.month))
        let card = Account(name: "Карта USD", kind: .card, currency: .usd)
        let cash = Account(name: "Наличные", kind: .cash, currency: .usd)
        for item in [account, card, cash] { try await GRDBAccountRepository(database: database).save(item) }
        try await spend(100, .byn, at: previous)
        try await spend(150, .byn, at: model.month)
        let extra = FinanceTransaction(
            accountID: cash.id, bookedAt: previous, amount: Money(minorUnits: -1, currency: .usd),
            merchantRaw: "Тест", source: .manual
        )
        try await transactions.save([
            extra, FinanceTransaction(
                accountID: card.id, bookedAt: previous, amount: Money(minorUnits: -Int64.max, currency: .usd),
                merchantRaw: "Тест", source: .manual
            )
        ])
        let observing = Task { await model.observeSummaries() }
        defer { observing.cancel() }
        try await waitUntil { model.overflowHistory == [.usd] }
        #expect(!model.isMonthIncomplete && model.previous?.isIncomplete == true)
        #expect(model.totals?.expense.minorUnits == 150 && model.expenseChange == nil)
        #expect(!model.hasHistoryOverflow && model.history?.count == OverviewViewModel.historyLength)
        let last = try #require(model.current?.interval.start)
        model.selectMonth(try #require(model.previous?.interval.start))
        #expect(model.overflowCurrencies == [.usd] && model.overflowHistory.isEmpty)
        #expect(model.totals?.expense.minorUnits == 100 && model.isMonthIncomplete)
        model.selectMonth(last)
        #expect(model.overflowHistory == [.usd] && !model.isMonthIncomplete)
        model.selectedCurrency = .usd
        #expect(model.hasHistoryOverflow && model.history == nil)
        model.selectedCurrency = .byn

        try await transactions.delete(extra.id)
        try await waitUntil { model.expenseChange == 0.5 }
        #expect(model.overflowHistory.isEmpty && model.previous?.isIncomplete == false)
    }

    @Test("Курс прошлой даты восстанавливает график и сравнение без смены месяца")
    func historyOverflow() async throws {
        model.mode = .converted(to: .byn)
        model.month = Date(timeIntervalSince1970: 1_792_065_600)
        let previous = try #require(Calendar.current.date(byAdding: .month, value: -1, to: model.month))
        let usd = Account(name: "Карта USD", kind: .card, currency: .usd)
        for item in [account, usd] { try await GRDBAccountRepository(database: database).save(item) }
        try await spend(150, .byn, at: model.month)
        try await transactions.save([
            FinanceTransaction(
                accountID: usd.id, bookedAt: previous, amount: Money(minorUnits: -100, currency: .usd),
                merchantRaw: "Тест", source: .manual
            )
        ])
        let key = ExchangeRateKey(currency: .usd, date: previous)
        let approximate = ExchangeRateKey(currency: .usd, date: model.month)
        try await GRDBExchangeRateRepository(database: database).save([approximate: Decimal(Int64.max)])
        let observing = Task { await model.observeSummaries() }
        defer { observing.cancel() }
        try await waitUntil { model.previous?.overflowCurrencies == [.byn] && !model.isLoadingRates }
        #expect(model.hasHistoryOverflow && model.expenseChange == nil && model.history == nil)
        #expect(!model.isMonthOverflow && model.totals?.expense.minorUnits == 150)
        #expect(model.isApproximate && model.missingRates == [key])
        #expect(await requests.calls == [[key]])

        await requests.respond(with: [key: 1])
        model.retryMissingRates()
        try await waitUntil { model.history?.count == OverviewViewModel.historyLength }
        #expect(!model.hasHistoryOverflow && model.expenseChange == 0.5)
        #expect(!model.isApproximate && model.missingRates.isEmpty && model.errorMessage == nil)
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
        #expect(model.breakdown == nil)
        #expect(model.history == nil)
        #expect(model.totals == nil)
        let key = ExchangeRateKey(currency: .usd, date: day)
        #expect(await requests.calls == [[key]])

        // Новые итоги без курса не запрашивают его снова.
        try await spend(1_000, .byn, at: day)
        try await waitUntil { model.totals?.expense.minorUnits == 1_000 }
        #expect(model.isMonthIncomplete && model.breakdown?.total.minorUnits == 1_000)
        #expect(await requests.calls == [[key]])

        await requests.respond(with: [key: 3.2])
        model.retryMissingRates()
        #expect(model.isLoadingRates)
        model.retryMissingRates()
        try await waitUntil { model.missingRates.isEmpty }
        #expect(model.totals?.expense == Money(minorUnits: 2_600, currency: .byn))
        #expect(model.breakdown?.total == model.totals?.expense)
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
        #expect(model.breakdown?.total.minorUnits == 1_800)
        #expect(model.isApproximate && model.expenseChange == nil)
        #expect(await requests.calls == [[usd, eur, rub, priorUSD]])

        await requests.respond(with: [eur: 4])
        model.retryMissingRates()
        try await waitUntil { model.missingRates == [priorUSD] && !model.isLoadingRates }
        #expect(!model.isMonthIncomplete && model.isApproximate)
        #expect(model.breakdown?.total.minorUnits == 2_600)

        await requests.respond(with: [priorUSD: 3.1])
        model.retryMissingRates()
        try await waitUntil { model.missingRates.isEmpty }
        #expect(model.previous?.incomeExpense(in: .byn)?.expense.minorUnits == 310)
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
        try await waitUntil { model.totals?.expense == Money(minorUnits: expected, currency: base) }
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
        try await waitUntil { model.breakdown?.total.minorUnits == 350 }
        await requests.respond(with: [key: 3.6])
        try await backup.restoreBackup(from: file)
        try await waitUntil { model.breakdown?.total.minorUnits == 360 }
        #expect(await requests.calls == [[key], [key]])
    }

    @Test("Пустой месяц предлагает импорт; следующий месяц после текущего недоступен")
    func emptyMonthAndNavigation() async throws {
        let observing = Task { await model.observeSummaries() }
        defer { observing.cancel() }
        try await waitUntil { model.summaries.count == OverviewViewModel.historyLength }
        #expect(model.isMonthEmpty)
        #expect(model.breakdown?.slices.isEmpty == true)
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
        try await waitUntil { model.totals?.expense.minorUnits == 700 }
        #expect(!model.isMonthEmpty)
        #expect(model.history?.last?.expense.minorUnits == 700)
    }
}
