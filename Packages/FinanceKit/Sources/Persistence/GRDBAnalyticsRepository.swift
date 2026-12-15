import Analytics
import Domain
import Foundation
import GRDB

/// Агрегаты аналитики в SQL: суммы по категориям верхнего уровня за период.
///
/// Сторона операции — по категории (#36): возврат с категорией расходов уменьшает расходы.
/// Подкатегории сворачиваются в родителя. Переводы и удалённые операции не учитываются.
/// С основной валютой операции в других валютах суммируются по дням и пересчитываются
/// по курсу НБ РБ на день (`CurrencyConversion`); курсы читаются в той же выборке.
public struct GRDBAnalyticsRepository: AnalyticsRepository {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    /// Передаёт ошибку диапазона в итогах месяца и продолжает следить за данными и курсами.
    public func observeSummaries(
        _ intervals: [DateInterval], convertingTo base: Currency?
    ) -> AsyncThrowingStream<[PeriodSummary], any Error> {
        database.stream(ValueObservation.tracking { db in
            try intervals.map { try Self.summary(db, interval: $0, base: base) }
        })
    }

    /// Считывает месяц и курсы в одном снимке. Переполнение одного месяца
    /// возвращается в данных, чтобы следующая запись могла исправить отчёт.
    static func summary(_ db: Database, interval: DateInterval, base: Currency? = nil) throws -> PeriodSummary {
        var arguments: StatementArguments = [interval.start, interval.end]
        if let base { arguments += [base.code] }
        var totals = try sums(db, sql: totalsSQL(onlyCurrency: base != nil), arguments: arguments)
        guard let base else { return PeriodSummary(interval: interval, sums: totals) }

        let daily = try sums(db, sql: dailyTotalsSQL, arguments: arguments)
        var codes = Set(daily.keys.map(\.currency.code))
        if !daily.isEmpty { codes.insert(base.code) }
        codes.remove(Currency.byn.code)
        let rates = RateTable(try GRDBExchangeRateRepository.rates(db, currencies: codes))
        totals.merge(daily, uniquingKeysWith: +)
        return CurrencyConversion.summary(interval: interval, base: base, sums: totals, rates: rates)
    }

    /// Минское время круглый год UTC+3, а `bookedAt` хранится в UTC: день курса — дата со сдвигом.
    private static let minskDay = "date(t.bookedAt, '+3 hours')"

    private static let side = """
        CASE
            WHEN c.kind IS NOT NULL THEN c.kind
            WHEN t.amountMinor < 0 THEN 'expense'
            ELSE 'income'
        END
        """

    private static let filter = """
        FROM transactions t
        LEFT JOIN categories c ON c.id = t.categoryID
        LEFT JOIN categories p ON p.id = c.parentID
        WHERE t.deletedAt IS NULL
          AND t.kind != 'transfer'
          AND t.bookedAt >= ? AND t.bookedAt < ?
        """

    /// Суммируем отдельно частное и остаток от деления на 2³². В одной группе
    /// не более 2³¹ разных rowid, поэтому даже 2³¹ остатков по 2³² − 1
    /// помещаются в Int64 при любом порядке строк. Обычный SUM может упасть
    /// на промежуточной сумме до компенсирующего возврата.
    private static let radix: Int64 = 1 << 32

    /// Коды ISO в старой копии могут быть строчными. Сравниваем без учёта
    /// регистра уже при выборе между месяцем и днём, до создания Currency.
    private static let currencyCode = "t.currencyCode COLLATE NOCASE"

    /// Оба запроса используют одно разбиение на группы. План проверяет бенчмарк.
    private static func query(byDay: Bool, condition: String) -> String {
        """
        SELECT t.currencyCode, t.currencyDigits,
               COALESCE(p.id, c.id) AS categoryID,
               \(side) AS side,
               \(byDay ? minskDay : "NULL") AS day,
               SUM(t.amountMinor / \(radix)) AS high,
               SUM(t.amountMinor % \(radix)) AS low
        \(filter)
        \(condition)
        GROUP BY \(currencyCode), t.currencyDigits, COALESCE(p.id, c.id), side, day, t.rowid >> 31
        """
    }

    /// Отбираем основную валюту по коду при любой точности. В SQL складываем
    /// только одинаковые единицы, общий масштаб выбираем в CurrencyConversion.
    static func totalsSQL(onlyCurrency: Bool) -> String {
        query(byDay: false, condition: onlyCurrency ? "AND \(currencyCode) = ?" : "")
    }

    /// По дням группируем только другие коды, для которых действительно нужен курс.
    static let dailyTotalsSQL = query(byDay: true, condition: "AND \(currencyCode) != ?")

    /// Соединяем части до пересчёта, чтобы округлять один раз за день и категорию.
    private static func sums(
        _ db: Database, sql: String, arguments: StatementArguments
    ) throws -> [CategoryGroup: Int128] {
        var result: [CategoryGroup: Int128] = [:]
        let rows = try Row.fetchCursor(db, sql: sql, arguments: arguments)
        while let row = try rows.next() {
            guard let side = FinanceCategory.Kind(rawValue: row["side"]) else {
                throw DatabaseError(resultCode: .SQLITE_CORRUPT)
            }
            let categoryID: UUID? = row["categoryID"]
            let key = CategoryGroup(
                categoryID: categoryID.map { FinanceCategory.ID($0) }, side: side,
                currency: Currency(code: row["currencyCode"], minorUnitDigits: row["currencyDigits"]),
                day: row["day"]
            )
            let high: Int64 = row["high"]
            let low: Int64 = row["low"]
            let units = Int128(high) * Int128(radix) + Int128(low)
            result[key, default: 0] += side == .expense ? -units : units
        }
        return result
    }
}
