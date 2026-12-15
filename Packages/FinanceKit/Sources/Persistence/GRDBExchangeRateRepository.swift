import Domain
import Foundation
import GRDB

/// Кэш курсов НБ РБ (#10). Аналитика читает его в той же наблюдаемой выборке, поэтому
/// новые курсы сразу пересчитывают итоги на экране.
public struct GRDBExchangeRateRepository: ExchangeRateRepository {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func save(_ rates: [ExchangeRateKey: Decimal]) async throws {
        guard !rates.isEmpty else { return }
        let rows = rates.map { key, rate in (key.currency.code, key.day, "\(rate)") }
        try await database.writer.write { db in
            for (code, day, rate) in rows {
                try db.execute(
                    sql: "INSERT OR REPLACE INTO exchangeRates (currencyCode, day, bynRate) VALUES (?, ?, ?)",
                    arguments: [code, day, rate]
                )
            }
        }
    }

    /// В кэше хранится положительное десятичное число с точкой или целое число.
    /// Сверяем формат и значащие цифры. Усечённый курс считаем пропуском для дозагрузки.
    private static func cachedRate(_ text: String) -> Decimal? {
        guard text.wholeMatch(of: /[0-9]+(?:\.[0-9]+)?/) != nil,
              let rate = Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")),
              rate.hasExactRateDigits(text[...]) else { return nil }
        return rate
    }

    /// Наблюдает за корректными курсами по точной дате. Повреждённая запись
    /// считается пропуском, поэтому загрузчик сможет заменить её курсом на этот день.
    package func observeRates(_ keys: Set<ExchangeRateKey>) -> AsyncThrowingStream<[ExchangeRateKey: Decimal], any Error> {
        database.stream(ValueObservation.tracking { db in
            var rates: [ExchangeRateKey: Decimal] = [:]
            for key in keys {
                let text = try String.fetchOne(
                    db, sql: "SELECT bynRate FROM exchangeRates WHERE currencyCode = ? AND day = ?",
                    arguments: [key.currency.code, key.day]
                )
                if let text { rates[key] = Self.cachedRate(text) }
            }
            return rates
        })
    }

    /// Все даты с корректными курсами для пересчёта истории операций.
    static func rates(_ db: Database, currencies: Set<String>) throws -> [ExchangeRateKey: Decimal] {
        guard !currencies.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: currencies.count).joined(separator: ", ")
        let rows = try Row.fetchAll(
            db,
            sql: "SELECT currencyCode, day, bynRate FROM exchangeRates WHERE currencyCode IN (\(placeholders))",
            arguments: StatementArguments(Array(currencies))
        )
        var result: [ExchangeRateKey: Decimal] = [:]
        for row in rows {
            let code: String = row["currencyCode"]
            let text: String = row["bynRate"]
            guard let rate = cachedRate(text) else { continue }
            result[ExchangeRateKey(currency: Currency(code: code), day: row["day"])] = rate
        }
        return result
    }
}
