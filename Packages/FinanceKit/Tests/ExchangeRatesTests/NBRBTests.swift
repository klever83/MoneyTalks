@testable import ExchangeRates
import Domain
import Foundation
import Testing

@Suite("Курсы НБ РБ")
struct NBRBTests {
    @Test("Сверяем цифры корневой котировки независимо от вложенных одноимённых полей", arguments: [
        #"{"Cur_Scale":1,"Cur_OfficialRate":3.1,"previous":{"Cur_OfficialRate":3.0}}"#,
        #"{"previous":[{"Cur_OfficialRate":3.0,"note":"} \" {"}],"Cur_OfficialRate":31e-1,"Cur_Scale":1}"#,
    ])
    func nestedQuote(json: String) throws {
        #expect(try NBRBExchangeRateProvider.decodeRate(from: Data(json.utf8)) == 3.1)
    }

    @Test("Точная вложенная котировка не скрывает усечение корневой")
    func nestedQuoteTruncation() {
        let json = #"{"previous":{"Cur_OfficialRate":0.5},"Cur_Scale":1,"Cur_OfficialRate":0.50000000000000000000000000000000000000001}"#
        #expect(throws: (any Error).self) { try NBRBExchangeRateProvider.decodeRate(from: Data(json.utf8)) }
    }

    @Test("Курс делится на масштаб")
    func decodeWithScale() throws {
        let json = #"{"Cur_ID":456,"Date":"2026-11-06T00:00:00","Cur_Abbreviation":"RUB","Cur_Scale":100,"Cur_Name":"Российских рублей","Cur_OfficialRate":3.8512}"#
        let rate = try NBRBExchangeRateProvider.decodeRate(from: Data(json.utf8))
        #expect(rate == Decimal(string: "0.038512"))
    }

    @Test("Длинный десятичный курс сохраняется при делении на масштаб, включая запись с порядком")
    func preciseRate() throws {
        for token in ["0.49999999999999999999999999999999999999", "49999999999999999999999999999999999999e-38"] {
            let json = #"{"Cur_Scale":100,"Cur_OfficialRate": \#(token)}"#
            let rate = try NBRBExchangeRateProvider.decodeRate(from: Data(json.utf8))
            #expect(rate == Decimal(string: "0.0049999999999999999999999999999999999999"))
        }
    }

    @Test("Неверный масштаб, усечение и выход за точность Decimal не дают курс", arguments: [
        #"{"Cur_Scale":1,"previous":{"Cur_OfficialRate":3.1}}"#,
        #"{"Cur_Scale":1,"Cur_OfficialRate":0,"previous":{"Cur_OfficialRate":3.1}}"#,
        #"{"Cur_Scale":0,"Cur_OfficialRate":3.1}"#,
        #"{"Cur_Scale":-1,"Cur_OfficialRate":3.1}"#,
        #"{"Cur_Scale":1,"Cur_OfficialRate":0.50000000000000000000000000000000000000001}"#,
        #"{"Cur_Scale":100,"Cur_OfficialRate":1e-128}"#,
    ])
    func invalidRate(json: String) {
        #expect(throws: (any Error).self) { try NBRBExchangeRateProvider.decodeRate(from: Data(json.utf8)) }
    }

    @Test("URL с датой по Минску")
    func url() {
        // 2026-11-05 22:30 UTC = 2026-11-06 01:30 в Минске.
        let date = Date(timeIntervalSince1970: 1_793_917_800)
        let url = NBRBExchangeRateProvider.url(for: .usd, on: date)
        #expect(url.absoluteString == "https://api.nbrb.by/exrates/rates/USD?parammode=2&ondate=2026-11-06")
    }
}

/// Кэш курсов в памяти.
actor MemoryRateRepository: ExchangeRateRepository {
    private(set) var saved: [ExchangeRateKey: Decimal] = [:]

    func save(_ rates: [ExchangeRateKey: Decimal]) async throws {
        saved.merge(rates) { $1 }
    }
}

@Suite("Загрузка курсов")
struct ExchangeRateLoaderTests {
    @Test("Сохраняются полученные курсы; BYN и ошибки сети пропускаются")
    func load() async {
        let repository = MemoryRateRepository()
        let loader = ExchangeRateLoader(repository: repository, concurrency: 2) { currency, day in
            if currency == .eur { throw URLError(.notConnectedToInternet) }
            return day == "2026-10-05" ? 3.2 : 3.3
        }
        let keys: Set<ExchangeRateKey> = [
            ExchangeRateKey(currency: .usd, day: "2026-10-05"),
            ExchangeRateKey(currency: .usd, day: "2026-10-06"),
            ExchangeRateKey(currency: .eur, day: "2026-10-05"),
            ExchangeRateKey(currency: .byn, day: "2026-10-05"),
        ]
        #expect(await loader.load(keys) == 2)
        #expect(await repository.saved == [
            ExchangeRateKey(currency: .usd, day: "2026-10-05"): 3.2,
            ExchangeRateKey(currency: .usd, day: "2026-10-06"): 3.3,
        ])
    }

    @Test("Число знаков платежа не меняет ключ курса и не требует загрузки для BYN")
    func currencyPrecision() async {
        let day = "2026-10-10"
        let mills = Currency(code: "USD", minorUnitDigits: 3)
        let byn = Currency(code: "BYN", minorUnitDigits: 4)
        let keys: Set<ExchangeRateKey> = [
            ExchangeRateKey(currency: .usd, day: day), ExchangeRateKey(currency: mills, day: day),
            ExchangeRateKey(currency: byn, day: day),
        ]
        let repository = MemoryRateRepository()
        let loader = ExchangeRateLoader(repository: repository, concurrency: 2) { currency, _ in
            #expect(currency.code == "USD")
            return 3
        }
        #expect(await loader.load(keys) == 1)
        #expect(await repository.saved == [ExchangeRateKey(currency: .usd, day: day): 3])
    }

    @Test("День по Минску")
    func day() {
        // 2026-11-05 22:30 UTC = 2026-11-06 01:30 в Минске.
        #expect(ExchangeRateKey.day(for: Date(timeIntervalSince1970: 1_793_917_800)) == "2026-11-06")
    }
}
