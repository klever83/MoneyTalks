import Analytics
import Domain
import Foundation
import Testing

@Suite("Итоги")
struct TotalsTests {
    @Test("Итоги по валютам без переводов")
    func byCurrency() throws {
        let account = Account.ID()
        func tx(_ minor: Int64, _ currency: Currency, kind: FinanceTransaction.Kind? = nil) -> FinanceTransaction {
            FinanceTransaction(
                accountID: account, bookedAt: .now,
                amount: Money(minorUnits: minor, currency: currency),
                merchantRaw: "x", kind: kind, source: .manual
            )
        }
        let totals = try Totals.byCurrency([
            tx(-1000, .byn), tx(-500, .byn), tx(300_000, .byn),
            tx(-2000, .byn, kind: .transfer),
            tx(-1500, .usd),
        ])
        #expect(totals[.byn]?.expense.minorUnits == 1500)
        #expect(totals[.byn]?.income.minorUnits == 300_000)
        #expect(totals[.byn]?.balance.minorUnits == 298_500)
        #expect(totals[.usd]?.expense.minorUnits == 1500)
    }
}

@Suite("Возвраты и стороны (#36)")
struct RefundTests {
    let account = Account.ID()
    let groceries = FinanceCategory.ID()
    let salary = FinanceCategory.ID()

    func tx(_ minor: Int64, category: FinanceCategory.ID? = nil) -> FinanceTransaction {
        FinanceTransaction(
            accountID: account, bookedAt: .now,
            amount: Money(minorUnits: minor, currency: .byn),
            merchantRaw: "x", categoryID: category, source: .imported
        )
    }

    @Test("Возврат с категорией расходов уменьшает расходы и не попадает в доходы")
    func refundReducesExpense() throws {
        let totals = try Totals.byCurrency(
            [tx(-5000, category: groceries), tx(1500, category: groceries), tx(200_000, category: salary), tx(700)],
            categoryKinds: [groceries: .expense, salary: .income]
        )
        #expect(totals[.byn]?.expense.minorUnits == 3500)
        #expect(totals[.byn]?.income.minorUnits == 200_700)
    }

    @Test("Знак меняется после расширения, а диапазон проверяется после возврата")
    func wideContributions() throws {
        let minimum = tx(.min, category: groceries)
        let refund = tx(1, category: groceries)
        #expect(AnalyticsSide.contribution(amount: minimum.amount, side: .expense) == Int128(Int64.max) + 1)
        #expect(throws: MoneyError.outOfRange) {
            try Totals.byCurrency([minimum], categoryKinds: [groceries: .expense])
        }
        let result = try Totals.byCurrency([minimum, refund], categoryKinds: [groceries: .expense])
        #expect(result[.byn]?.expense.minorUnits == .max)
        #expect(result[.byn]?.balance.minorUnits == -Int64.max)
    }

    @Test("Доходы и расходы отдельно помещаются, разность выходит за любую из границ")
    func balanceOverflow() throws {
        let kinds: [FinanceCategory.ID: FinanceCategory.Kind] = [groceries: .expense, salary: .income]
        for (income, refund) in [(Int64.max, Int64(1)), (-Int64.max, -2)] {
            let entries = [tx(income, category: salary), tx(refund, category: groceries)]
            #expect(throws: MoneyError.outOfRange) {
                try Totals.byCurrency(entries, categoryKinds: kinds)
            }
        }
        let boundary = try Totals.byCurrency([tx(-Int64.max, category: salary), tx(-1)], categoryKinds: kinds)
        #expect(boundary[.byn]?.balance.minorUnits == .min)
    }

    @Test("Разность для доли может быть шире Int64, соседние крупные суммы отличаются на копейку")
    func wideChange() {
        let large = Money(minorUnits: .max, currency: .byn)
        let nearby = Money(minorUnits: Int64.max - 1, currency: .byn)
        #expect(Totals.change(current: Money(minorUnits: .min, currency: .byn), previous: large) == -2)
        #expect(Totals.change(current: nearby, previous: large) == -1 / Double(Int64.max))
        #expect(Totals.change(current: .zero(.usd), previous: large) == nil)
    }

    @Test("Сравнение с прошлым периодом")
    func change() {
        #expect(Totals.change(current: Money(minorUnits: 1200, currency: .byn), previous: Money(minorUnits: 1000, currency: .byn)) == 0.2)
        #expect(Totals.change(current: Money(minorUnits: 1200, currency: .byn), previous: .zero(.byn)) == nil)
    }

    @Test("Последние месяцы от старых к новым")
    func months() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Minsk"))
        let date = try #require(calendar.date(from: DateComponents(year: 2026, month: 2, day: 15)))
        let months = Totals.months(endingAt: date, count: 3, calendar: calendar)
        #expect(months.map { calendar.component(.month, from: $0.start) } == [12, 1, 2])
        #expect(months.last?.contains(date) == true)
    }
}

@Suite("Круговая диаграмма расходов")
struct ExpenseBreakdownTests {
    func total(_ minor: Int64, side: FinanceCategory.Kind = .expense) -> CategoryTotal {
        CategoryTotal(categoryID: FinanceCategory.ID(), side: side, amount: Money(minorUnits: minor, currency: .byn))
    }

    @Test("Крупные категории отдельно, мелкие в «Остальное», доли в сумме дают 1")
    func slices() throws {
        let totals = [total(100), total(500), total(300), total(50), total(1000, side: .income), total(-20)]
        let slices = try #require(ExpenseBreakdown(totals, currency: .byn, limit: 2)).slices
        #expect(slices.map(\.amount.minorUnits) == [500, 300, 150])
        #expect(slices.last?.isOther == true)
        #expect(abs(slices.map(\.share).reduce(0, +) - 1) < 0.000_001)
    }

    @Test("Диаграмма объединяет один код до вычета возврата и расчёта «Остального»")
    func mixedPrecisionBreakdown() throws {
        let mills = Currency(code: "BYN", minorUnitDigits: 3)
        let payment = total(2)
        var refund = payment
        refund.amount = Money(minorUnits: -5, currency: mills)
        let entries = [payment, refund, total(1)]
        let chart = try #require(ExpenseBreakdown(entries, currency: .byn, limit: 1))
        #expect(chart.total == Money(minorUnits: 25, currency: mills))
        #expect(chart.slices.map(\.amount.minorUnits) == [15, 10])
        #expect(chart.slices.map(\.share) == [0.6, 0.4])
        #expect(chart.slices.last?.isOther == true)
        #expect(ExpenseBreakdown([total(.max), refund], currency: .byn) == nil)
    }

    @Test("Переполнение положительных категорий не портит чистые расходы после возврата")
    func wideChart() throws {
        let entries = [total(.max), total(1), total(-1)]
        let period = DateInterval(start: Date(timeIntervalSince1970: 0), duration: 86_400)
        let summary = PeriodSummary(interval: period, totals: entries)
        #expect(summary.incomeExpense(in: .byn)?.expense.minorUnits == .max)
        #expect(ExpenseBreakdown(entries, currency: .byn) == nil)
        #expect(ExpenseBreakdown(entries, currency: .byn, limit: 0) == nil)
        let chart = try #require(ExpenseBreakdown([total(.max - 1), total(1)], currency: .byn, limit: 0))
        #expect(chart.total.minorUnits == .max)
        #expect(chart.slices.count == 1 && chart.slices.first?.isOther == true)
        #expect(chart.slices.first?.amount == chart.total)
        #expect(chart.slices.first?.share == 1)
    }

    @Test("Возврат в другой категории не делает переполнившуюся категорию доступной")
    func categoryOverflow() {
        let period = DateInterval(start: Date(timeIntervalSince1970: 0), duration: 86_400)
        let first = total(.max)
        var extra = first
        extra.amount.minorUnits = 1
        var refund = total(-1)
        let failed = PeriodSummary(interval: period, totals: [first, extra, refund])
        #expect(failed.overflowCurrencies == [.byn] && failed.incomeExpense(in: .byn) == nil)
        refund.categoryID = first.categoryID
        let valid = PeriodSummary(interval: period, totals: [first, extra, refund])
        #expect(valid.totals == [first])
        #expect(valid.incomeExpense(in: .byn)?.expense.minorUnits == .max)
    }

    @Test("При переполнении одной стороны или баланса недоступен весь итог этой валюты")
    func unavailable() {
        let period = DateInterval(start: Date(timeIntervalSince1970: 0), duration: 86_400)
        for entries in [
            [total(.max), total(1)],
            [total(.max, side: .income), total(1, side: .income)],
            [total(-1), total(.max, side: .income)],
            [total(1), total(.min, side: .income)],
        ] {
            let summary = PeriodSummary(interval: period, totals: entries)
            #expect(summary.currencies == [.byn] && summary.overflowCurrencies == [.byn])
            #expect(summary.incomeExpense(in: .byn) == nil && summary.expenses(in: .byn) == nil)
            #expect(summary.incomeExpense(in: .usd) == IncomeExpense(currency: .usd))
        }
    }

    @Test("Нет расходов — нет диаграммы")
    func empty() {
        #expect(ExpenseBreakdown([total(1000, side: .income), total(-50)], currency: .byn)?.slices.isEmpty == true)
    }
}
