import BankParsersBY
import Domain
import Foundation
import StatementImport

/// A — форматы с колонкой MCC, B — без неё. В контрольном прогоне убираем коды и из A.
/// У Приорбанка два разных счёта, но один голос при усреднении.
enum CategoryPDF: String, CaseIterable {
    case belarusbank, bnb, belinvestbank, priorCard, priorAccount, alfa, bsb, oplati

    var bank: BankInfo {
        switch self {
        case .belarusbank: BankParsersBY.belarusbank
        case .bnb: BankParsersBY.bnb
        case .belinvestbank: BankParsersBY.belinvestbank
        case .priorCard, .priorAccount: BankParsersBY.priorbank
        case .alfa: BankParsersBY.alfabank
        case .bsb: BankParsersBY.bsb
        case .oplati: BankParsersBY.oplati
        }
    }

    var hasMCC: Bool { [.belarusbank, .bnb, .belinvestbank].contains(self) }

    var currencies: [Currency] {
        switch self {
        case .bnb, .priorCard: Currency.supported
        default: [.byn]
        }
    }
}

enum MerchantSet: String, CaseIterable {
    case development = "разработка"
    case holdout = "проверка"

    var question: String { self == .development ? "LUNA" : "ORBITA" }
    var answer: String { self == .development ? "cafes" : "health" }

    /// Разметка задана вручную, независимо от нормализатора, справочника MCC и правил.
    /// У двух одинаковых покупок должны сохраниться обе строки и ровно один возврат.
    var merchants: [CategoryRow] {
        switch self {
        case .development:
            [
                .init("KAFE LUNA", -701, "cafes", 5812, family: "luna"),
                .init("KAFE LUNA", -701, "cafes", 5812, family: "luna"),
                .init("GREEN CAFE", -923, "cafes", 5812, family: "green"),
                .init("LUNA", -1284, "cafes", 5812, family: "luna"),
                .init("NAIL BAR", -2150, "beauty", 7230, family: "nail"),
                .init("KAFE LUNA", 701, "cafes", 5812, family: "luna"),
                .init("LUNA", 312, "cafes", 5812, family: "luna"),
            ]
        case .holdout:
            [
                .init("HOTEL LARCH", -3561, "travel", 7011, family: "larch"),
                .init("APTEKA IRIS", -463, "health", 5912, family: "iris"),
                .init("ORBITA", -1427, "health", 5912, family: "orbita"),
                .init("AZS VEGA", -1990, "transport", 5541, family: "vega"),
                .init("GYM TOPAZ", -932, "sport", 7997, family: "topaz"),
                .init("ORBITA", 207, "health", 5912, family: "orbita"),
            ]
        }
    }
}

struct CategoryRow: Equatable {
    let name: String
    let minor: Int64
    let category: String?
    let mcc: Int?
    let family: String?
    let kind: FinanceTransaction.Kind
    var fee: Int64 = 0
    // Поступления пришли на следующий день, дата отражения в банке ещё позже.
    var day: String { minor > 0 ? "09" : "08" }

    init(_ name: String, _ minor: Int64, _ category: String?, _ mcc: Int? = nil,
         family: String? = nil, transfer: Bool = false) {
        self.name = name
        self.minor = minor
        self.category = category
        self.mcc = mcc
        self.family = family
        kind = transfer ? .transfer : (minor < 0 ? .expense : .income)
    }
}

struct CategoryStatement {
    let format: CategoryPDF
    let currency: Currency
    let set: MerchantSet
    let includeMCC: Bool
    let afterReview: Bool

    var month: Int { afterReview ? 12 : 10 }
    func date(_ row: CategoryRow) -> String { "\(row.day).\(month).2026" }
    var code: String { currency.code }
    var fileName: String { "\(format.rawValue)-\(code)-\(month).pdf" }

    func bookedAt(_ row: CategoryRow) -> Date {
        let time: (Int, Int, Int) = switch format {
        case .priorAccount, .alfa, .bsb: (0, 0, 0)
        case .belarusbank, .oplati: (11, 24, 0)
        default: (11, 24, 37)
        }
        // Заданный момент по Минску, независимо от часового пояса машины и BYDate.
        return DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: TimeZone(secondsFromGMT: 10_800),
                              year: 2026, month: month, day: row.minor > 0 ? 9 : 8, hour: time.0, minute: time.1, second: time.2).date!
    }

    /// Отдельный набор операций для проверки переноса ответов на следующий месяц.
    var reviewRows: [CategoryRow]?

    var rows: [CategoryRow] {
        if let reviewRows { return reviewRows }
        var rows = set.merchants
        guard set == .development, currency == .byn else { return rows }
        switch format {
        case .priorCard:
            rows += [
                .init("MOBILE BANK", -811, nil),
                .init("MOBILE BANK", -812, nil),
                .init("MOBILE BANK", -813, nil),
                .init("Перевод на свою карту", -4500, nil, transfer: true),
            ]
        case .bnb:
            rows.append(.init("Перевод на свою карту", 4500, nil, 4829, transfer: true))
        case .alfa:
            rows.append(.init("Перевод на копилку", -1823, nil, transfer: true))
            rows.append(.init("Комиссия за перевод на свою карту", -123, "fees"))
        case .bsb:
            rows += [
                .init("Списание P2P", -1750, "transfers_people"),
                .init("Плата за P2P", -110, "fees"),
                .init("Отмена списания P2P", 1750, "transfers_people"),
            ]
        case .belinvestbank:
            // Банк указывает комиссию через дробь в ячейке покупки, в базе это отдельная строка.
            for index in rows.indices where rows[index].name == "LUNA" && rows[index].minor < 0 {
                rows[index].fee = 37
            }
        default: break
        }
        return rows
    }

    var expected: [CategoryRow] {
        rows.flatMap { row in
            row.fee == 0 ? [row] : [row, CategoryRow("Комиссия: \(row.name)", -row.fee, "fees")]
        }
    }

    func mcc(_ row: CategoryRow) -> Int? { includeMCC && format.hasMCC ? row.mcc : nil }

    func original(_ row: CategoryRow) -> Money? {
        // Один и тот же платёж в валюте операции и счёта не должен дважды попасть в метрики.
        guard format == .alfa, row.name == "NAIL BAR" else { return nil }
        return Money(minorUnits: -650, currency: .usd)
    }
}
