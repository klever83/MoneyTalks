import Domain
import Foundation
import Observation

/// Текущие остатки по валютам и их стоимость в основной валюте на один день по Минску.
struct BalanceSummary {
    let totals: [Money]
    /// Отсутствует без счетов, в режиме отдельных валют, при неполном наборе курсов
    /// или если округлённая сумма выходит за диапазон Money.
    private(set) var overall: Money?
    /// Ключи для наблюдения за кэшем, включая уже известные курсы.
    private(set) var requiredRates: Set<ExchangeRateKey> = []
    /// Пока хотя бы одного курса нет, показываются только исходные суммы.
    private(set) var missingRates: Set<ExchangeRateKey> = []

    /// Для одного кода складываем остатки в основных единицах с учётом
    /// точности каждого счёта. Свой код, BYN и нулевой остаток не требуют котировки.
    /// Округление до минимальной единицы основной валюты выполняет Money один раз.
    init(totals: [Money], mode: AmountDisplayMode, day: String, rates: [ExchangeRateKey: Decimal]) {
        self.totals = totals
        guard case let .converted(base) = mode, !totals.isEmpty else { return }
        let native = totals.lazy.filter { $0.currency.code == base.code }
            .reduce(Decimal.zero) { $0 + $1.decimalValue }
        let foreign = totals.filter { $0.currency.code != base.code && !$0.isZero }

        func rate(for currency: Currency) -> Decimal? {
            if currency.code == Currency.byn.code { return 1 }
            let key = ExchangeRateKey(currency: currency, day: day)
            requiredRates.insert(key)
            guard let rate = rates[key], rate.isFinite, rate > 0 else {
                missingRates.insert(key)
                return nil
            }
            return rate
        }

        // Складываем без промежуточного округления. Доли копейки разных валют
        // могут дать целую копейку или погасить друг друга.
        var byn: Decimal = 0
        for amount in foreign {
            if let source = rate(for: amount.currency) {
                byn += amount.decimalValue * source
            }
        }
        let target = foreign.isEmpty ? 1 : rate(for: base)
        guard let target, missingRates.isEmpty else { return }
        let value = native + byn / target
        // Доля меньше половины минимальной единицы округлится к границе Int64.
        // Ровно половину Money округлит от нуля, поэтому обе границы открыты.
        let halfUnit = Money(minorUnits: 1, currency: base).decimalValue / 2
        guard value > Money(minorUnits: .min, currency: base).decimalValue - halfUnit,
              value < Money(minorUnits: .max, currency: base).decimalValue + halfUnit else { return }
        overall = Money(value, currency: base)
    }
}

/// Курсы текущих остатков. Новые пропуски загружаются автоматически, повтор после ошибки — по кнопке.
@MainActor
@Observable
final class BalanceRates {
    private(set) var values: [ExchangeRateKey: Decimal] = [:]
    private var missing: Set<ExchangeRateKey> = []
    private var inFlight: Set<ExchangeRateKey> = []
    private let cache: @Sendable (Set<ExchangeRateKey>) -> AsyncThrowingStream<[ExchangeRateKey: Decimal], any Error>
    private let load: @Sendable (Set<ExchangeRateKey>) async -> Void

    /// Загрузчик записывает полученные курсы в наблюдаемый кэш.
    init(
        cache: @escaping @Sendable (Set<ExchangeRateKey>) -> AsyncThrowingStream<[ExchangeRateKey: Decimal], any Error>,
        load: @escaping @Sendable (Set<ExchangeRateKey>) async -> Void
    ) {
        self.cache = cache
        self.load = load
    }

    /// До первого ответа кэша отсутствие курсов ещё не означает, что загрузка не удалась.
    func isLoading(_ keys: Set<ExchangeRateKey>) -> Bool {
        !keys.isSubset(of: missing) || !keys.isDisjoint(with: inFlight)
    }

    /// Переподписывается при смене дня или набора валют. Частичный ответ не запускает цикл запросов.
    func observe(_ keys: Set<ExchangeRateKey>) async throws {
        guard !Task.isCancelled else { return }
        values = [:]
        missing = []
        guard !keys.isEmpty else { return }
        do {
            for try await rates in cache(keys) {
                guard !Task.isCancelled else { return }
                values = rates.filter { $0.value > 0 }
                let previousMissing = missing
                missing = keys.subtracting(values.keys)
                request(missing.subtracting(previousMissing))
            }
        } catch {
            guard !Task.isCancelled else { return }
            values = [:]
            missing = keys
            throw error
        }
    }

    /// Не дублирует ещё не завершившиеся запросы при повторе или смене основной валюты.
    private func request(_ keys: Set<ExchangeRateKey>) {
        let pending = keys.subtracting(inFlight)
        guard !pending.isEmpty else { return }
        inFlight.formUnion(pending)
        Task { [weak self, load] in
            await load(pending)
            self?.inFlight.subtract(pending)
        }
    }
}
