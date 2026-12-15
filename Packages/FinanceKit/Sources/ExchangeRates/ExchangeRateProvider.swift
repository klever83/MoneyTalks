import Domain
import Foundation

public protocol ExchangeRateProvider: Sendable {
    /// Сколько единиц `to` стоит одна единица `from` на дату.
    func rate(from: Currency, to: Currency, on date: Date) async throws -> Decimal
}

/// Официальные курсы Национального банка Республики Беларусь (api.nbrb.by).
/// Каждый запрос идёт в сеть; кэш в базе — `ExchangeRateLoader` и `ExchangeRateRepository`.
public struct NBRBExchangeRateProvider: ExchangeRateProvider {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    /// Для одного кода курс равен единице при любой точности минимальной единицы.
    public func rate(from: Currency, to: Currency, on date: Date) async throws -> Decimal {
        if from.code == to.code { return 1 }
        let fromInBYN = try await bynRate(for: from, on: date)
        let toInBYN = try await bynRate(for: to, on: date)
        return fromInBYN / toInBYN
    }

    /// Сколько BYN стоит одна единица валюты.
    func bynRate(for currency: Currency, on date: Date) async throws -> Decimal {
        try await bynRate(for: currency, day: ExchangeRateKey.day(for: date))
    }

    /// Сколько BYN стоит одна единица валюты на день `yyyy-MM-dd`.
    public func bynRate(for currency: Currency, day: String) async throws -> Decimal {
        if currency.code == Currency.byn.code { return 1 }
        let (data, response) = try await session.data(from: Self.url(for: currency, day: day))
        // На неизвестную валюту или день без курса API отвечает 404 с пустым телом.
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw URLError(.badServerResponse)
        }
        return try Self.decodeRate(from: data)
    }

    static func url(for currency: Currency, on date: Date) -> URL {
        url(for: currency, day: ExchangeRateKey.day(for: date))
    }

    static func url(for currency: Currency, day: String) -> URL {
        var components = URLComponents(string: "https://api.nbrb.by/exrates/rates/\(currency.code)")!
        components.queryItems = [
            URLQueryItem(name: "parammode", value: "2"),
            URLQueryItem(name: "ondate", value: day),
        ]
        return components.url!
    }

    /// Принимает только положительную котировку и масштаб. Если Decimal
    /// потерял значащие цифры при чтении или делении, курс не попадает в кэш.
    static func decodeRate(from data: Data) throws -> Decimal {
        struct Response: Decodable {
            let scale: Int
            let officialRate: Decimal

            enum CodingKeys: String, CodingKey {
                case scale = "Cur_Scale"
                case officialRate = "Cur_OfficialRate"
            }
        }
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.scale > 0, let digits = rootRateDigits(in: data),
              response.officialRate.hasExactRateDigits(digits) else { throw URLError(.cannotParseResponse) }
        let scale = Decimal(response.scale)
        let rate = response.officialRate / scale
        guard rate.isFinite, rate > 0, rate * scale == response.officialRate else {
            throw URLError(.cannotParseResponse)
        }
        return rate
    }

    /// После проверки JSONDecoder нужны только исходные цифры корневой котировки.
    /// Строки пропускаем целиком, чтобы кавычки и скобки в тексте не меняли
    /// глубину объекта. Одноимённые поля вложенных объектов нас не интересуют.
    private static func rootRateDigits(in data: Data) -> Substring? {
        let json = String(decoding: data, as: UTF8.self)
        let token = /"Cur_OfficialRate"\s*:\s*([0-9]+(?:\.[0-9]+)?)|"(?:\\.|[^"\\])*"|[{}]/
        var depth = 0
        var digits: Substring?
        for match in json.matches(of: token) {
            switch match.0 {
            case "{": depth += 1
            case "}": depth -= 1
            default:
                if depth == 1, let coefficient = match.1 {
                    guard digits == nil else { return nil }
                    digits = coefficient
                }
            }
        }
        return digits
    }
}
