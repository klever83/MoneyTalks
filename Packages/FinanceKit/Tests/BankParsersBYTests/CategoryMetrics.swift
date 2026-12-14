import Domain
import Foundation
import Testing

struct CategorySample: Equatable {
    let key: String
    let bank: String
    let after: Bool
    let row: CategoryRow
    let amount: Money
    let mcc: Int?
    let actual: String?
}

/// Без кода и ответа по неоднозначному названию можно воздержаться. Канал и собственный
/// перевод требуют пустой категории. Любое другое отсутствие назначения — ошибка.
func checkCategories(_ samples: [CategorySample], set: MerchantSet, includeMCC: Bool) {
    var green: [String] = []
    var fee: [String] = []
    var gym: [String] = []
    for sample in samples {
        let row = sample.row
        if sample.actual == row.category { continue }
        if row.name == set.question, sample.mcc == nil, !sample.after, sample.actual == nil { continue }

        // Известна только конкретная подмена. Отказ, другой ответ или новая ошибка остаются красными.
        switch (row.name, row.category, sample.actual) {
        case ("GREEN CAFE", "cafes", "groceries"):
            green.append(sample.key)
        case ("Комиссия: LUNA", "fees", "cafes") where sample.after && sample.bank == "by.belinvestbank":
            fee.append(sample.key)
        case ("GYM TOPAZ", "sport", "entertainment") where sample.mcc == 7997:
            gym.append(sample.key)
        default:
            #expect(sample.actual == row.category, "\(sample.key) \(row.name), MCC \(String(describing: sample.mcc))")
        }
    }

    // Группируем одинаковые ошибки, чтобы не печатать десятки одинаковых трассировок.
    // После полного исправления сработает требование удалить устаревшее исключение.
    if set == .development {
        withKnownIssue("GREEN CAFE попадает в продукты вместо кафе") {
            #expect(green.isEmpty, "Ошибок \(green.count)")
        }
        withKnownIssue("Правило LUNA относит отдельную комиссию Белинвестбанка к кафе") {
            #expect(fee.isEmpty)
        }
    } else if includeMCC {
        withKnownIssue("MCC 7997 относит GYM TOPAZ к развлечениям вместо спорта") {
            #expect(gym.isEmpty, "Ошибок \(gym.count)")
        }
    }
}

/// Доли по расходам. Возвраты и переводы проверяем построчно, в знаменатель трат они не входят.
/// Списание через канал входит в расходы даже при обязательном отказе. Ошибочное назначение
/// увеличивает покрытие, но снижает точность. Известные ошибки учитываются наравне с остальными.
private struct Score {
    var count = 0
    var assigned = 0
    var correct = 0
    var totalMinor: Int64 = 0
    var assignedMinor: Int64 = 0

    mutating func add(_ sample: CategorySample) {
        guard sample.row.kind == .expense else { return }
        count += 1
        totalMinor += abs(sample.amount.minorUnits)
        if let actual = sample.actual {
            assigned += 1
            assignedMinor += abs(sample.amount.minorUnits)
            if actual == sample.row.category { correct += 1 }
        }
    }

    var precision: Decimal? { assigned == 0 ? nil : Decimal(correct) / Decimal(assigned) }
    var coverage: Decimal? { count == 0 ? nil : Decimal(assigned) / Decimal(count) }
    var amountCoverage: Decimal? { totalMinor == 0 ? nil : Decimal(assignedMinor) / Decimal(totalMinor) }
}

private struct BankScores {
    let banks: [String: Score]

    init(_ samples: [CategorySample]) {
        banks = Dictionary(grouping: samples, by: \.bank).mapValues { rows in
            rows.reduce(into: Score()) { $0.add($1) }
        }
    }

    /// Один банк — один голос, включая оба формата Приорбанка. Без назначений точность не определена.
    func mean(_ metric: KeyPath<Score, Decimal?>) -> Decimal? {
        let values = banks.values.compactMap { $0[keyPath: metric] }
        return values.isEmpty ? nil : values.reduce(0, +) / Decimal(values.count)
    }

    func report() -> [String] {
        func percent(_ value: Decimal?) -> String {
            guard let value else { return "—" }
            var scaled = value * 100
            var rounded = Decimal()
            NSDecimalRound(&rounded, &scaled, 2, .plain)
            return "\(rounded)%"
        }
        var lines: [String] = []
        for (bank, score) in banks.sorted(by: { $0.key < $1.key }) {
            lines.append("\(bank)  n=\(score.count)  \(percent(score.precision)) (\(score.correct)/\(score.assigned))"
                         + "  \(percent(score.coverage)) (\(score.assigned)/\(score.count))"
                         + "  \(percent(score.amountCoverage)) (\(score.assignedMinor)/\(score.totalMinor))")
        }
        lines.append("Среднее по банкам (\(banks.count))  \(percent(mean(\.precision)))"
                     + "  \(percent(mean(\.coverage)))  \(percent(mean(\.amountCoverage)))")
        return lines
    }
}

func categoryReport(_ samples: [CategorySample], set: MerchantSet, includeMCC: Bool) -> String {
    let mode = includeMCC ? "MCC в A" : "без MCC"
    var lines = ["#106 \(set.rawValue), \(mode), A→B и B→A",
                 "Банк  n расходов  точность  покрытие по количеству  по сумме (минимальные единицы)"]
    for after in [false, true] {
        let stage = samples.filter { $0.after == after }
        for currency in Currency.supported {
            let rows = stage.filter { $0.amount.currency == currency }
            let scores = BankScores(rows)
            let count = scores.banks.values.reduce(0) { $0 + $1.count }
            lines.append("\(after ? "После" : "До") анкеты, \(currency.code), строк \(rows.count), расходов \(count)")
            lines += scores.report()
        }
    }
    return lines.joined(separator: "\n")
}

extension CategoryImportTests {
    @Test("Метрики #106 учитывают ошибки, отказы и равный вес банков")
    func categoryMetrics() {
        func sample(_ bank: String, _ minor: Int64, _ actual: String?) -> CategorySample {
            CategorySample(key: "", bank: bank, after: false, row: CategoryRow("Тест", minor, "cafes"),
                           amount: Money(minorUnits: minor, currency: .byn), mcc: nil, actual: actual)
        }
        let scores = BankScores([
            sample("A", -100, "cafes"), sample("A", -200, "health"),
            sample("A", -900, nil), sample("A", 100, "cafes"), sample("A", -300, nil),
            sample("B", -50, "cafes"),
        ])
        #expect(scores.banks["A"]?.count == 4)
        #expect(scores.mean(\.precision) == Decimal(75) / 100)
        #expect(scores.mean(\.coverage) == Decimal(75) / 100)
        #expect(scores.mean(\.amountCoverage) == Decimal(60) / 100)
        let empty = BankScores([sample("A", -100, nil)])
        #expect(empty.mean(\.precision) == nil)
        #expect(empty.mean(\.coverage) == 0)
    }
}
