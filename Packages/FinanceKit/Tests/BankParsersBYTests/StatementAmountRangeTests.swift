@testable import BankParsersBY
import Domain
import Foundation
import StatementImport
import Testing

@Suite("Точный диапазон денежных сумм в выписках")
struct StatementAmountRangeTests {
    /// Берём разметку после PDFKit, чтобы длинное значение не меняло ширину
    /// ячеек и не смешивалось со столбцом по соседству.
    private func sample(_ format: CategoryPDF, replacing value: String) throws -> StatementDocument {
        let sample = CategoryStatement(format: format, currency: .byn, set: .development,
                                       includeMCC: true, afterReview: false)
        return try document(sample.pdf()) { text in
            text.replacingOccurrences(of: "12.84", with: value)
                .replacingOccurrences(of: "12,84", with: value)
        }
    }

    private func document(_ pdf: PDFFixture, changing replace: (String) -> String) throws -> StatementDocument {
        var file = try PDFStatementReader.document(from: pdf.data(), fileName: "amount.pdf")
        guard case var .layout(layout) = file.content else { throw ParseError.unsupportedFormat }
        var changes = 0
        for page in layout.pages.indices {
            for line in layout.pages[page].lines.indices {
                for word in layout.pages[page].lines[line].words.indices {
                    let old = layout.pages[page].lines[line].words[word].text
                    let new = replace(old)
                    if new != old {
                        changes += 1
                        layout.pages[page].lines[line].words[word].text = new
                    }
                }
            }
        }
        try #require(changes > 0)
        file.content = .layout(layout)
        return file
    }

    @Test("При потере разрядов разбор останавливается до записи", arguments: CategoryPDF.allCases)
    func overflow(_ format: CategoryPDF) throws {
        let parser = try #require(BankParsersBY.all.first { $0.bank.id == format.bank.id })
        let file = try sample(format, replacing: "184467440737095516.17")
        #expect(throws: ParseError.amountOutOfRange) { try parser.parse(file) }
    }

    @Test("Соседние операции остаются на месте при изменении копеек", arguments: CategoryPDF.allCases)
    func neighboringAmounts(_ format: CategoryPDF) throws {
        let parser = try #require(BankParsersBY.all.first { $0.bank.id == format.bank.id })
        let before = CategoryStatement(format: format, currency: .byn, set: .development,
                                       includeMCC: true, afterReview: false)
        let file = try PDFStatementReader.document(from: before.pdf().data(), fileName: "amount.pdf")
        let original = try parser.parse(file).rows
        let actual = try parser.parse(sample(format, replacing: "12.85")).rows
        let expected = original.map { $0.amount.minorUnits == -1284 ? -1285 : $0.amount.minorUnits }
        #expect(expected.contains(-1285))
        #expect(actual.map(\.amount.minorUnits) == expected)
        #expect(actual.map(\.description) == original.map(\.description))
    }

    @Test("Крайние допустимые суммы сохраняют копейки и знак")
    func boundaries() throws {
        let credit = try StatementAmount.money("92 233 720 368 547 758.07 BYN")
        let debit = try StatementAmount.money("-92233720368547758,07 BYN")
        #expect(credit?.minorUnits == Int64.max)
        #expect(debit?.minorUnits == -Int64.max)
        #expect(try StatementAmount.money("0 BYN") == .zero(.byn))
        #expect(try StatementAmount.balance(nil, currency: .byn) == nil)
        for text in ["92 233 720 368 547 758.08", "-92233720368547758.08", "-184467440737095516.17",
                     "184467440737095516.16"] {
            #expect(throws: ParseError.amountOutOfRange) { try StatementAmount.money(text + " BYN") }
        }
        #expect(throws: ParseError.amountOutOfRange) {
            try StatementAmount.checked(Decimal(1) / 1000, currency: .byn)
        }
    }

    @Test("Недопустимый остаток в PDF БНБ останавливает импорт")
    func bnbBalances() throws {
        let high = "92 233 720 368 547 758.08"
        for pdf in [BNBBankParserTests.statement(opening: high), BNBBankParserTests.statement(closing: "-" + high)] {
            #expect(throws: ParseError.amountOutOfRange) { try BNBBankParserTests.parse(pdf) }
        }
    }

    @Test("Лишние разряды в валюте операции не превращаются в копейки при допустимой сумме счёта")
    func bnbOriginalAmount() throws {
        var pdf = BNBBankParserTests.statement()
        let i = try #require(pdf.pages[1].firstIndex { $0.text == "- 11.45 BYN" })
        pdf.pages[1][i].text = "- 5.12 USD"
        let regular = try BNBBankParserTests.parse(pdf)
        #expect(regular.rows.first?.amount.minorUnits == -1145)
        #expect(regular.rows.first?.originalAmount == Money(minorUnits: -512, currency: .usd))
        let file = try document(pdf) { $0.replacingOccurrences(of: "5.12", with: "184467440737095516.17") }
        #expect(throws: ParseError.amountOutOfRange) { try BNBBankParser().parse(file) }
    }

    @Test("Приорбанк читает весь остаток, без потери старших разрядов",
          arguments: ["92,233,720,368,547,758.08", "92233720368547758.08", "92 233 720 368 547 800.00"])
    func priorOpening(_ value: String) throws {
        let source = CategoryStatement(format: .priorAccount, currency: .byn, set: .development,
                                       includeMCC: false, afterReview: false)
        let file = try document(source.pdf()) { $0.replacingOccurrences(of: "500.00", with: value) }
        #expect(throws: ParseError.amountOutOfRange) { try PriorbankParser().parse(file) }
    }

    @Test("Четыре и более цифр перед точкой не теряются без разделителей тысяч",
          arguments: ["1,500.47", "1500.47", "1 500.47", "1\u{00a0}500.47", "1.500,47", "1 500,47"])
    func priorOpeningValid(_ value: String) throws {
        let source = CategoryStatement(format: .priorAccount, currency: .byn, set: .development,
                                       includeMCC: false, afterReview: false)
        let file = try document(source.pdf()) { $0.replacingOccurrences(of: "500.00", with: value) }
        let statement = try PriorbankParser().parse(file)
        #expect(statement.openingBalance == Money(minorUnits: 150_047, currency: .byn))
    }

    @Test("Контракт Приорбанка не обрезает лишние дробные знаки в остатках")
    func priorCardBalances() throws {
        let start = PriorbankParserTests.statement(opening: "1 000.003")
        let end = PriorbankParserTests.statement(totals: "2 588.00 3 537.11 0.00 50.891")
        for pdf in [start, end] {
            let file = try PDFStatementReader.document(from: pdf.data(), fileName: "contract.pdf")
            #expect(throws: ParseError.amountOutOfRange) { try PriorbankParser().parse(file) }
        }
    }

    @Test("Знак в отдельном слове относится к целому остатку контракта",
          arguments: ["-", "−"])
    func detachedBalanceSign(_ minus: String) throws {
        let pdf = PriorbankParserTests.statement(
            opening: "\(minus) 1 000.00", totals: "2 588.00 3 537.11 0.00 \(minus) 1 949.11"
        )
        let file = try PDFStatementReader.document(from: pdf.data(), fileName: "contract.pdf")
        let statement = try PriorbankParser().parse(file)
        #expect(statement.openingBalance?.minorUnits == -100_000)
        #expect(statement.closingBalance?.minorUnits == -194_911)
    }

    @Test("Пробелы в обоих остатках счёта не должны скрыть потерю одной и той же тысячи")
    func spacedBalances() throws {
        let source = CategoryStatement(format: .priorAccount, currency: .byn, set: .development,
                                       includeMCC: false, afterReview: false)
        var pdf = source.pdf()
        for i in pdf.pages[0].indices {
            if pdf.pages[0][i].text.hasPrefix("Входящий остаток") {
                pdf.pages[0][i].text = "Входящий остаток 0.00 1 800.00"
            }
            if pdf.pages[0][i].text.hasPrefix("Исходящий остаток") {
                pdf.pages[0][i].text = "Исходящий остаток 0.00 1 752.54"
            }
        }
        let file = try PDFStatementReader.document(from: pdf.data(), fileName: "statement.pdf")
        let statement = try PriorbankParser().parse(file)
        #expect(statement.openingBalance?.minorUnits == 180_000)
        #expect(statement.closingBalance?.minorUnits == 175_254)
        #expect(!statement.warnings.contains {
            if case .balanceMismatch = $0.reason { return true }
            return false
        })
    }

    @Test("БНБ отклоняет неразрешимую точность исходной суммы при верном списании")
    func originalPrecision() throws {
        var pdf = BNBBankParserTests.statement()
        let i = try #require(pdf.pages[1].firstIndex { $0.text == "- 11.45 BYN" })
        pdf.pages[1][i].text = "- 5.123 USD"
        #expect(throws: ParseError.amountOutOfRange) { try BNBBankParserTests.parse(pdf) }
    }

    @Test("В итогах контракта проверяем каждое число целиком",
          arguments: ["1.000,50", "1,000.50", "1 000,50", "1 000.50", "1000,50"])
    func priorContractGrouping(_ amount: String) throws {
        let pdf = PriorbankParserTests.statement(opening: amount, totals: "2 588.00 3 537.11 0.00 - \(amount)")
        let file = try PDFStatementReader.document(from: pdf.data(), fileName: "contract.pdf")
        let statement = try PriorbankParser().parse(file)
        #expect(statement.openingBalance?.minorUnits == 100_050)
        #expect(statement.closingBalance?.minorUnits == -100_050)
    }

    @Test("Комиссия не подменяет отсутствующий последний столбец",
          arguments: ["2 588.00 3 537.11 0.00", "2 588.00 3 537.11 0.00 -", "2 588.00 3 537.11 0.00 н/д"])
    func missingContractBalance(_ text: String) throws {
        let pdf = PriorbankParserTests.statement(opening: "", totals: text)
        let file = try PDFStatementReader.document(from: pdf.data(), fileName: "contract.pdf")
        let statement = try PriorbankParser().parse(file)
        #expect(statement.openingBalance == nil)
        #expect(statement.closingBalance == nil)
        #expect(statement.warnings.contains { $0.reason == .noReconciliation })
    }

    @Test("Исходная сумма, склеенная с кодом валюты, тоже проверяется",
          arguments: [false, true])
    func gluedCurrency(_ wrapped: Bool) throws {
        let usd = try StatementAmount.money("-10.00USD", wrapped: wrapped, originalFor: .byn)
        #expect(usd == Money(minorUnits: -1000, currency: .usd))
        for value in ["-10.005USD", "184467440737095516.16USD"] {
            #expect(throws: ParseError.amountOutOfRange) {
                try StatementAmount.money(value, wrapped: wrapped, originalFor: .byn)
            }
        }
        #expect(try StatementAmount.money("-", wrapped: wrapped, originalFor: .byn) == nil)
    }
}
