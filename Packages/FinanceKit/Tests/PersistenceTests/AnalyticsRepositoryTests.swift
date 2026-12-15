import Analytics
import Domain
import Foundation
import GRDB
@testable import Persistence
import Testing

@Suite("Аналитика в SQL")
struct AnalyticsRepositoryTests {
    let database: AppDatabase
    let analytics: GRDBAnalyticsRepository
    let transactions: GRDBTransactionRepository
    let categories: GRDBCategoryRepository
    let account = Account(name: "Карта", kind: .card, currency: .byn)
    let groceries = FinanceCategory.systemID(for: "groceries")
    let salary = FinanceCategory.systemID(for: "salary")
    let month: DateInterval
    let calendar: Calendar

    init() async throws {
        database = try AppDatabase.inMemory()
        analytics = GRDBAnalyticsRepository(database: database)
        transactions = GRDBTransactionRepository(database: database)
        categories = GRDBCategoryRepository(database: database)
        try await GRDBAccountRepository(database: database).save(account)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Minsk"))
        self.calendar = calendar
        let date = try #require(calendar.date(from: DateComponents(year: 2026, month: 10, day: 15)))
        month = try #require(calendar.dateInterval(of: .month, for: date))
    }

    func tx(
        _ minor: Int64,
        category: FinanceCategory.ID? = nil,
        currency: Currency = .byn,
        day: Int = 10,
        kind: FinanceTransaction.Kind? = nil,
        deleted: Bool = false
    ) throws -> FinanceTransaction {
        let date = try #require(calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: 12)))
        return FinanceTransaction(
            accountID: account.id, bookedAt: date,
            amount: Money(minorUnits: minor, currency: currency),
            merchantRaw: "x", categoryID: category, kind: kind, source: .manual,
            deletedAt: deleted ? .now : nil
        )
    }

    func summary() async throws -> PeriodSummary {
        for try await summaries in analytics.observeSummaries([month]) {
            return try #require(summaries.first)
        }
        throw CancellationError()
    }

    @Test("Возвраты уменьшают расходы, переводы и удалённые не считаются, подкатегории сворачиваются")
    func totals() async throws {
        let food = FinanceCategory(name: "Еда", systemImage: "tag", colorHex: "#000000", kind: .expense)
        let lunch = FinanceCategory(name: "Обеды", systemImage: "tag", colorHex: "#000000", parentID: food.id, kind: .expense)
        try await categories.save(food)
        try await categories.save(lunch)

        try await transactions.save([
            try tx(-5000, category: groceries),
            try tx(1500, category: groceries),          // возврат
            try tx(-1000, category: lunch.id),
            try tx(-300, category: food.id),
            try tx(200_000, category: salary),
            try tx(-700),                               // без категории
            try tx(400),                                // без категории, доход
            try tx(-9999, kind: .transfer),
            try tx(-8888, category: groceries, deleted: true),
            try tx(-2000, category: groceries, currency: .usd),
            try tx(-7777, category: groceries, day: 1).with { $0.bookedAt = month.start.addingTimeInterval(-1) },
        ])

        let summary = try await summary()
        let byn = try #require(summary.incomeExpense(in: .byn))
        #expect(byn.expense.minorUnits == 3500 + 1300 + 700)
        #expect(byn.income.minorUnits == 200_400)
        let expenseRows = try #require(summary.expenses(in: .byn))
        let expenses = Dictionary(uniqueKeysWithValues: expenseRows.map { ($0.categoryID, $0.amount.minorUnits) })
        #expect(expenses[groceries] == 3500)
        #expect(expenses[food.id] == 1300)
        #expect(expenses[nil] == 700)
        #expect(summary.incomeExpense(in: .usd)?.expense.minorUnits == 2000)
        #expect(summary.currencies == [.byn, .usd])
    }

    @Test("Остатки с открытия включают обе стороны переводов и холд, месяц в Обзоре учитывает только оборот")
    func currentBalancesAndMonthlyFlow() async throws {
        let accounts = GRDBAccountRepository(database: database)
        var card = account
        card.openingBalance = Money(100, currency: .byn)
        let cash = Account(name: "Наличные", kind: .cash, currency: .byn)
        let usd = Account(name: "Вклад", kind: .savings, currency: .usd, openingBalance: Money(2, currency: .usd))
        for item in [card, cash, usd] { try await accounts.save(item) }

        var balances = accounts.observeBalances().makeAsyncIterator()
        let opening = try #require(try await balances.next())
        #expect(opening == [card.id: card.openingBalance, cash.id: .zero(.byn), usd.id: usd.openingBalance])
        #expect(try await summary().totals.isEmpty)

        let withdrawal = UUID()
        let exchange = UUID()
        let hold = try tx(-123).with { $0.isPending = true }
        let removed = try tx(-999)
        try await transactions.save([
            try tx(-1_000).with { $0.bookedAt = month.start.addingTimeInterval(-1) },
            try tx(-2_000, kind: .transfer).with { $0.transferPairID = withdrawal },
            try tx(2_000, kind: .transfer).with { $0.accountID = cash.id; $0.transferPairID = withdrawal },
            try tx(-301, kind: .transfer).with { $0.transferPairID = exchange },
            try tx(100, currency: .usd, kind: .transfer).with { $0.accountID = usd.id; $0.transferPairID = exchange },
            try tx(-100, currency: .usd).with { $0.accountID = usd.id },
            hold, removed,
        ])
        _ = try await balances.next()
        try await transactions.delete(removed.id)
        let current = try #require(try await balances.next())
        #expect(current == [
            card.id: Money(minorUnits: 6_576, currency: .byn),
            cash.id: Money(20, currency: .byn),
            usd.id: Money(2, currency: .usd),
        ])

        let rates = GRDBExchangeRateRepository(database: database)
        let purchase = ExchangeRateKey(currency: .usd, day: "2026-10-10")
        let today = ExchangeRateKey(currency: .usd, day: "2026-10-15")
        try await rates.save([purchase: 3, today: 3.5])
        var months = analytics.observeSummaries([month], convertingTo: .byn).makeAsyncIterator()
        let october = try #require(try await months.next()?.first)
        // Холд 1,23 BYN и покупка 1 USD по курсу 3 на день покупки.
        #expect(october.incomeExpense(in: .byn)?.balance == Money(minorUnits: -423, currency: .byn))
        var daily = rates.observeRates([today]).makeAsyncIterator()
        #expect(try await daily.next() == [today: 3.5])

        try await transactions.delete(hold.id)
        #expect(try await balances.next()?[card.id] == Money(minorUnits: 6_699, currency: .byn))
        try await accounts.delete(cash.id)
        let remaining = try #require(try await balances.next())
        #expect(remaining[cash.id] == nil)
        #expect(remaining[card.id] == Money(minorUnits: 8_699, currency: .byn))
    }

    @Test("Кэш остатка отдаёт только положительные курсы за запрошенный день и обновляется после загрузки")
    func currentRateObservation() async throws {
        let cache = GRDBExchangeRateRepository(database: database)
        let yesterday = ExchangeRateKey(currency: .usd, day: "2026-10-14")
        let usd = ExchangeRateKey(currency: .usd, day: "2026-10-15")
        let eur = ExchangeRateKey(currency: .eur, day: usd.day)
        try await cache.save([yesterday: 3, eur: 0])
        var rates = cache.observeRates([usd, eur]).makeAsyncIterator()
        #expect(try await rates.next() == [:])
        try await cache.save([usd: 3.1234])
        #expect(try await rates.next() == [usd: 3.1234])
        try await cache.save([eur: 3.75])
        #expect(try await rates.next() == [usd: 3.1234, eur: 3.75])
    }

    @Test("Итоги обновляются после изменения операций")
    func updates() async throws {
        var iterator = analytics.observeSummaries([month]).makeAsyncIterator()
        let empty = try #require(try await iterator.next())
        #expect(empty.first?.totals.isEmpty == true)
        try await transactions.save([try tx(-1000, category: groceries)])
        let updated = try #require(try await iterator.next())
        #expect(updated.first?.incomeExpense(in: .byn)?.expense.minorUnits == 1000)
    }

    @Test("После миграции Int64.min допустим для отчёта, но запрещён для остатка счёта",
          arguments: ["v14-import-prior-transfers", "v18-import-posting-exclusions"])
    func migratedBalanceLimits(version: String) async throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: version)
        let cash = Account(name: "Наличные", kind: .cash, currency: .byn)
        let debit = try tx(-Int64.max, category: groceries)
        let reversal = try tx(-1, category: salary).with { $0.accountID = cash.id }
        try await queue.write { db in
            try AccountRecord(account).insert(db)
            try AccountRecord(cash).insert(db)
            // Используем только столбцы старой схемы, до появления postedAt и categoryEvidence.
            for row in [debit, reversal] {
                try db.execute(sql: """
                    INSERT INTO transactions (
                        id, accountID, bookedAt, amountMinor, currencyCode, currencyDigits,
                        merchantRaw, merchantNormalized, categoryID, kind, source, createdAt, updatedAt
                    ) VALUES (?, ?, ?, ?, 'BYN', 2, 'Тест', 'тест', ?, 'expense', 'manual', ?, ?)
                    """, arguments: [
                        row.id.rawValue, row.accountID.rawValue, row.bookedAt, row.amount.minorUnits,
                        row.categoryID?.rawValue, row.bookedAt, row.bookedAt
                    ])
            }
        }

        let migrated = try AppDatabase(queue)
        let accounts = GRDBAccountRepository(database: migrated)
        let report = GRDBAnalyticsRepository(database: migrated)
        var months = report.observeSummaries([month]).makeAsyncIterator()
        let initial = try #require(try await months.next()?.first)
        #expect(initial.incomeExpense(in: .byn)?.balance.minorUnits == .min)
        #expect(initial.overflowCurrencies.isEmpty)

        // Одна лишняя копейка дала бы такой же остаток уже на первом счёте.
        let payments = GRDBTransactionRepository(database: migrated)
        let extra = try tx(-1, category: groceries)
        await #expect(throws: MoneyError.outOfRange) { try await payments.save([extra]) }
        var balances = accounts.observeBalances().makeAsyncIterator()
        let stored = try #require(try await balances.next())
        #expect(stored[account.id] == debit.amount && stored[cash.id] == reversal.amount)
        #expect(try await payments.transactions(TransactionQuery()).count == 2)

        try await payments.delete(reversal.id)
        let restored = try #require(try await months.next()?.first)
        #expect(restored.incomeExpense(in: .byn)?.balance.minorUnits == -Int64.max)
    }

    @Test("Два счёта дают Int64.min в SQL, исправление восстанавливает ту же подписку", arguments: [false, true])
    func recoverFromOverflow(convert: Bool) async throws {
        let cash = Account(name: "Наличные", kind: .cash, currency: .byn)
        try await GRDBAccountRepository(database: database).save(cash)
        let extra = try tx(-1, category: groceries).with { $0.accountID = cash.id }
        try await transactions.save([try tx(-Int64.max, category: groceries), extra])
        var iterator = analytics.observeSummaries([month], convertingTo: convert ? .byn : nil).makeAsyncIterator()
        let failed = try #require(try await iterator.next()?.first)
        #expect(failed.overflowCurrencies == [.byn])
        #expect(failed.incomeExpense(in: .byn) == nil && failed.expenses(in: .byn) == nil)

        try await transactions.delete(extra.id)
        let restored = try #require(try await iterator.next()?.first)
        #expect(restored.overflowCurrencies.isEmpty)
        #expect(restored.incomeExpense(in: .byn)?.expense.minorUnits == .max)
        #expect(restored.incomeExpense(in: .byn)?.balance.minorUnits == -Int64.max)
    }

    @Test("SQL суммирует обе стороны за пределами Int64 до компенсирующих возвратов")
    func intermediateOverflow() async throws {
        let cash = Account(name: "Наличные", kind: .cash, currency: .byn)
        try await GRDBAccountRepository(database: database).save(cash)
        let entries = [
            try tx(-Int64.max, category: groceries, day: 1), try tx(Int64.max, category: salary, day: 1),
            try tx(-3, category: groceries, day: 2), try tx(3, category: salary, day: 2),
        ]
        try await transactions.save(entries + [
            try tx(5, category: groceries, day: 3).with { $0.accountID = cash.id },
            try tx(-4, category: salary, day: 3).with { $0.accountID = cash.id },
        ])
        let result = try await summary()
        let totals = try #require(result.incomeExpense(in: .byn))
        #expect(totals.income.minorUnits == Int64.max - 1)
        #expect(totals.expense.minorUnits == Int64.max - 2)
        #expect(totals.balance.minorUnits == 1)
    }

    @Test("Сумма за день шире Int64, части SQL округляются вместе, новый курс исправляет переполнение")
    func wideDailyAmount() async throws {
        let cash = Account(name: "Наличные", kind: .cash, currency: .byn)
        try await GRDBAccountRepository(database: database).save(cash)
        let first = try tx(-Int64.max, category: groceries)
        let extra = try tx(-3, category: groceries).with { $0.accountID = cash.id }
        try await transactions.save([first, extra])
        // Разные блоки rowid. При раздельном округлении двух нечётных сумм вышло бы на копейку больше.
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE transactions SET rowid = 2147483648 WHERE id = ?", arguments: [extra.id.rawValue])
        }
        let cache = GRDBExchangeRateRepository(database: database)
        let key = ExchangeRateKey(currency: .usd, day: "2026-10-10")
        try await cache.save([key: 1])
        var iterator = analytics.observeSummaries([month], convertingTo: .usd).makeAsyncIterator()
        let failed = try #require(try await iterator.next()?.first)
        #expect(failed.overflowCurrencies == [.usd])
        #expect(failed.incomeExpense(in: .usd) == nil)

        try await cache.save([key: 2])
        let recovered = try #require(try await iterator.next()?.first)
        #expect(recovered.overflowCurrencies.isEmpty)
        #expect(recovered.incomeExpense(in: .usd)?.expense.minorUnits == 4_611_686_018_427_387_905)
    }

    @Test("Пересчёт в BYN по курсу на день из кэша; новый курс сразу пересчитывает итоги")
    func converted() async throws {
        let rates = GRDBExchangeRateRepository(database: database)
        try await transactions.save([
            try tx(-1000, category: groceries),
            try tx(-500, category: groceries, currency: .usd, day: 10),
            try tx(-200, category: groceries, currency: .usd, day: 12),
        ])
        try await rates.save([ExchangeRateKey(currency: .usd, day: "2026-10-10"): Decimal(string: "3.2")!])

        var iterator = analytics.observeSummaries([month], convertingTo: .byn).makeAsyncIterator()
        let first = try #require(try await iterator.next()?.first)
        // 12-го курса нет: берётся курс 10-го, итог приблизительный, курс 12-го просится к загрузке.
        let firstTotals = try #require(first.incomeExpense(in: .byn))
        #expect(firstTotals.expense.minorUnits == 1000 + 1600 + 640)
        #expect(first.currencies == [.byn])
        #expect(first.isApproximate)
        #expect(first.missingRates == [ExchangeRateKey(currency: .usd, day: "2026-10-12")])

        try await rates.save([ExchangeRateKey(currency: .usd, day: "2026-10-12"): Decimal(string: "3.25")!])
        let second = try #require(try await iterator.next()?.first)
        let secondTotals = try #require(second.incomeExpense(in: .byn))
        #expect(secondTotals.expense.minorUnits == 1000 + 1600 + 650)
        #expect(!second.isApproximate && second.missingRates.isEmpty)

        // 22:30 UTC 12-го — уже 01:30 13-го в Минске: курс берётся на 13-е.
        let lateEvening = try tx(-100, category: groceries, currency: .usd, day: 12).with {
            $0.bookedAt = Date(timeIntervalSince1970: 1_791_844_200) // 2026-10-12 22:30 UTC
        }
        try await transactions.save([lateEvening])
        let third = try #require(try await iterator.next()?.first)
        #expect(third.missingRates == [ExchangeRateKey(currency: .usd, day: "2026-10-13")])
        try await rates.save([ExchangeRateKey(currency: .usd, day: "2026-10-13"): Decimal(string: "3.4")!])
        let fourth = try #require(try await iterator.next()?.first)
        let fourthTotals = try #require(fourth.incomeExpense(in: .byn))
        #expect(fourthTotals.expense.minorUnits == 1000 + 1600 + 650 + 340)
        #expect(!fourth.isApproximate)

        // Без пересчёта — по валютам, как раньше.
        let perCurrency = try await summary()
        #expect(perCurrency.currencies == [.byn, .usd])
    }
}

private extension FinanceTransaction {
    func with(_ change: (inout FinanceTransaction) -> Void) -> FinanceTransaction {
        var copy = self
        change(&copy)
        return copy
    }
}
