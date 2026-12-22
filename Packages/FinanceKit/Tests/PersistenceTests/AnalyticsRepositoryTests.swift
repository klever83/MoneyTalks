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

    @Test("Кэш не принимает усечённый курс за точный, исправление восстанавливает подписку")
    func ratePrecision() async throws {
        let cash = Account(name: "Наличные", kind: .cash, currency: .usd)
        try await GRDBAccountRepository(database: database).save(cash)
        try await transactions.save([try tx(-3, currency: .usd).with { $0.accountID = cash.id }])
        let key = ExchangeRateKey(currency: .usd, day: "2026-10-10")
        let cache = GRDBExchangeRateRepository(database: database)
        let excess = "0.5" + String(repeating: "0", count: 40) + "1"
        try await database.writer.write { db in
            try db.execute(sql: "INSERT INTO exchangeRates (currencyCode, day, bynRate) VALUES ('USD', ?, ?)",
                           arguments: [key.day, excess])
        }
        var rates = cache.observeRates([key]).makeAsyncIterator()
        var months = analytics.observeSummaries([month], convertingTo: .byn).makeAsyncIterator()
        let incomplete = try #require(try await months.next()?.first)
        #expect(incomplete.isIncomplete && incomplete.missingRates == [key])
        #expect(incomplete.incomeExpense(in: .byn) == nil)
        #expect(try await rates.next() == [:])

        // Чуть меньше половины. При потере значащих цифр итог был бы две копейки.
        let rate = try #require(Decimal(string: "0.49999999999999999999999999999999999999"))
        try await cache.save([key: rate])
        let recovered = try #require(try await months.next()?.first)
        #expect(try await rates.next() == [key: rate])
        #expect(!recovered.isIncomplete && recovered.incomeExpense(in: .byn)?.expense.minorUnits == 1)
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

    /// В копии может сохраниться исходный регистр, а конструктор Currency уже меняет его.
    private func storedCode(_ code: String, on item: Account) async throws {
        try await database.write { db in
            try db.execute(sql: "UPDATE accounts SET currencyCode = ? WHERE id = ?", arguments: [code, item.id.rawValue])
            try db.execute(sql: "UPDATE transactions SET currencyCode = ? WHERE accountID = ?", arguments: [code, item.id.rawValue])
        }
    }

    @Test("В восстановленной копии оба дня одной категории входят в итог для byn и BYN",
          arguments: ["byn", "BYN"])
    func restoredCodeCase(code: String) async throws {
        try await transactions.save([try tx(-100, category: groceries), try tx(-200, category: groceries, day: 11)])
        try await storedCode(code, on: account)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        try await GRDBBackupService(database: database).exportBackup(to: file)
        let restored = try AppDatabase.inMemory()
        try await GRDBBackupService(database: restored).restoreBackup(from: file)

        let report = GRDBAnalyticsRepository(database: restored)
        for base in [nil, Currency.byn] {
            var stream = report.observeSummaries([month], convertingTo: base).makeAsyncIterator()
            let result = try #require(try await stream.next()?.first)
            #expect(result.currencies == [.byn] && !result.isIncomplete)
            #expect(result.incomeExpense(in: .byn)?.expense.minorUnits == 300)
            #expect(result.expenses(in: .byn)?.map(\.amount.minorUnits) == [300])
        }

        // После восстановления новая операция запишется как BYN даже на счёте byn.
        let payments = GRDBTransactionRepository(database: restored)
        try await payments.save([try tx(-25, category: groceries)])
        var balances = GRDBAccountRepository(database: restored).observeBalances().makeAsyncIterator()
        let current = try #require(try await balances.next()?[account.id])
        #expect(current.minorUnits == -325)
        let extra = try tx(-(Int64.max - 324), category: groceries)
        await #expect(throws: MoneyError.outOfRange) { try await payments.save([extra]) }
        #expect(try await payments.transactions(TransactionQuery()).count == 3)
    }

    @Test("Разный регистр и точность одной категории не меняют месяц и даты иностранных курсов")
    func mixedCodeCase() async throws {
        let cash = Account(name: "Наличные", kind: .cash, currency: .byn)
        let mills = Account(name: "Кошелёк", kind: .cash, currency: Currency(code: "BYN", minorUnitDigits: 3))
        let card = Account(name: "Карта", kind: .card, currency: .usd)
        for item in [cash, mills, card] { try await GRDBAccountRepository(database: database).save(item) }
        func entry(_ units: Int64, on item: Account, day: Int) throws -> FinanceTransaction {
            try tx(units, category: groceries, currency: item.currency, day: day).with { $0.accountID = item.id }
        }
        try await transactions.save([
            try entry(-100, on: cash, day: 10), try entry(-200, on: cash, day: 11),
            try entry(-50, on: account, day: 10), try entry(25, on: account, day: 12),
            try entry(-100, on: card, day: 10), try entry(25, on: card, day: 11),
        ])
        try await storedCode("byn", on: cash)
        try await storedCode("usd", on: card)
        let first = ExchangeRateKey(currency: .usd, day: "2026-10-10")
        let second = ExchangeRateKey(currency: .usd, day: "2026-10-11")
        let cache = GRDBExchangeRateRepository(database: database)
        try await cache.save([first: 0])
        var stream = analytics.observeSummaries([month], convertingTo: .byn).makeAsyncIterator()
        let partial = try #require(try await stream.next()?.first)
        #expect(partial.isIncomplete && partial.missingRates == [first, second])
        #expect(partial.unconvertedCurrencies == [.usd])
        #expect(partial.incomeExpense(in: .byn)?.expense.minorUnits == 325)

        try await cache.save([first: 3, second: 4])
        let complete = try #require(try await stream.next()?.first)
        // 3,25 BYN + 1 USD × 3 − 0,25 USD × 4.
        #expect(!complete.isIncomplete && complete.incomeExpense(in: .byn)?.expense.minorUnits == 525)

        try await transactions.save([try entry(-4, on: mills, day: 10), try entry(-4, on: mills, day: 11)])
        try await storedCode("bYn", on: mills)
        // Две доли по 0,004 BYN вместе дают копейку. Округление по дням потеряло бы обе.
        var updated = analytics.observeSummaries([month], convertingTo: .byn).makeAsyncIterator()
        let rounded = try #require(try await updated.next()?.first)
        #expect(!rounded.isIncomplete && !rounded.hasRoundedToZero)
        #expect(rounded.expenses(in: .byn)?.map(\.amount.minorUnits) == [526])
        let separate = try await summary()
        #expect(separate.incomeExpense(in: .byn)?.expense == Money(minorUnits: 3_258, currency: mills.currency))
        #expect(separate.incomeExpense(in: .usd)?.expense.minorUnits == 75)
    }

    @Test("Другой масштаб BYN не скрывает расход, переполнение и последующий возврат")
    func nativePrecision() async throws {
        let mills = Currency(code: "BYN", minorUnitDigits: 3)
        let cash = Account(name: "Наличные", kind: .cash, currency: mills)
        try await GRDBAccountRepository(database: database).save(cash)
        let payment = try tx(-1_000, category: groceries, currency: mills).with { $0.accountID = cash.id }
        try await transactions.save([payment])
        var months = analytics.observeSummaries([month], convertingTo: .byn).makeAsyncIterator()
        let first = try #require(try await months.next()?.first)
        #expect(first.currencies == [.byn] && !first.isIncomplete)
        #expect(first.incomeExpense(in: .byn)?.expense == Money(1, currency: .byn))

        try await transactions.save([try tx(-Int64.max, category: groceries)])
        let failed = try #require(try await months.next()?.first)
        #expect(failed.isIncomplete && failed.overflowCurrencies == [.byn])
        #expect(failed.totals.isEmpty && failed.incomeExpense(in: .byn) == nil)

        let refund = try tx(1_010, category: groceries, currency: mills, day: 11).with { $0.accountID = cash.id }
        try await transactions.save([refund])
        let recovered = try #require(try await months.next()?.first)
        #expect(!recovered.isIncomplete && recovered.currencies == [.byn])
        #expect(recovered.incomeExpense(in: .byn)?.expense.minorUnits == Int64.max - 1)
        #expect(recovered.expenses(in: .byn)?.first?.amount.minorUnits == Int64.max - 1)
    }

    @Test("При увеличении точности возврат в другой единице восстанавливает точный итог без курса")
    func finerBase() async throws {
        let whole = Currency(code: "USD", minorUnitDigits: 0)
        let fine = Currency(code: "USD", minorUnitDigits: 4)
        let card = Account(name: "Карта", kind: .card, currency: whole)
        let cash = Account(name: "Наличные", kind: .cash, currency: fine)
        for item in [card, cash] { try await GRDBAccountRepository(database: database).save(item) }
        let payment = try tx(-(Int64.max / 10_000 + 1), category: groceries, currency: whole).with { $0.accountID = card.id }
        let refund = try tx(10_000 - Int64.max % 10_000, category: groceries, currency: fine).with { $0.accountID = cash.id }
        try await transactions.save([payment])
        var months = analytics.observeSummaries([month], convertingTo: fine).makeAsyncIterator()
        let failed = try #require(try await months.next()?.first)
        #expect(failed.overflowCurrencies == [fine] && failed.missingRates.isEmpty)
        #expect(failed.incomeExpense(in: fine) == nil)

        try await transactions.save([refund])
        let recovered = try #require(try await months.next()?.first)
        let separate = try await summary()
        let swift = try Totals.byCurrency([refund, payment], categoryKinds: [groceries: .expense])
        #expect(recovered == separate && !recovered.isIncomplete)
        #expect(separate.currencies == [fine] && swift.count == 1)
        #expect(separate.incomeExpense(in: .usd) == swift[fine])
        #expect(swift[fine]?.expense.minorUnits == .max)
    }

    @Test("Одна котировка на код, платёж и возврат разной точности округляются вместе")
    func mixedDailyPrecision() async throws {
        let mills = Currency(code: "USD", minorUnitDigits: 3)
        let card = Account(name: "Карта", kind: .card, currency: .usd)
        let cash = Account(name: "Наличные", kind: .cash, currency: mills)
        for item in [card, cash] { try await GRDBAccountRepository(database: database).save(item) }
        try await transactions.save([
            try tx(-1, category: groceries, currency: .usd).with { $0.accountID = card.id },
            try tx(5, category: groceries, currency: mills).with { $0.accountID = cash.id },
        ])
        let key = ExchangeRateKey(currency: .usd, day: "2026-10-10")
        try await GRDBExchangeRateRepository(database: database).save([key: 1])
        for precision in [2, 3] {
            let base = Currency(code: "BYN", minorUnitDigits: precision)
            var stream = analytics.observeSummaries([month], convertingTo: base).makeAsyncIterator()
            let result = try #require(try await stream.next()?.first)
            #expect(!result.isIncomplete && result.currencies == [base])
            // 0,01 − 0,005 = 0,005 USD. В копейках половина округляется от нуля.
            #expect(result.incomeExpense(in: base)?.expense.minorUnits == (precision == 2 ? 1 : 5))
        }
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
