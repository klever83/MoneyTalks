import BankParsersBY
import Categorization
import Domain
import Foundation
import StatementImport
import Testing

@Suite("Одинаковые покупки в выписках разных банков")
struct MerchantTypeImportTests {
    @Test("С MCC и без него меняется источник решения, но не категория", arguments: CategoryPDF.allCases)
    func merchantTypes(_ format: CategoryPDF) throws {
        let samples: [CategoryRow] = [
            .init("TRANSPORT PAYBYCARD.BY", -120, "transport", 4111),
            .init("AVTOMOYKA NORD", -2150, "transport", 7542),
            .init("BISTRO LIME", -1090, "cafes", 5812),
            .init("STROYMARKET", -1430, "home", 5211),
            .init("PAYBYCARD.BY", -234, nil),
            .init("MOBILE BANK", -3420, nil),
        ]
        let catalog = ParserRegistry(parsers: BankParsersBY.all)
        let engine = RuleCategorizer(rules: BuiltInRules.all)
        let modes: [Bool] = format.hasMCC ? [false, true] : [false]
        for include in modes {
            let source = CategoryStatement(format: format, currency: .byn, set: .development,
                                           includeMCC: include, afterReview: false, customRows: samples)
            let pdf = try makePDF(source)
            let file = try PDFStatementReader.document(from: pdf.data(), fileName: source.fileName)
            let parser = try #require(catalog.bestMatch(for: file))
            #expect(parser.bank == format.bank)
            let statement = try parser.parse(file)
            #expect(statement.rows.count == samples.count)
            #expect(statement.warnings.isEmpty)
            let account = Account.ID()
            for item in samples {
                let row = try #require(statement.rows.first { $0.amount.minorUnits == item.minor })
                #expect(row.mcc == source.mcc(item))
                #expect(row.description.contains(item.name), "\(row.description)")
                let payment = FinanceTransaction(
                    accountID: account, bookedAt: row.bookedAt, amount: row.amount,
                    merchantRaw: row.description, mcc: row.mcc, source: .imported
                )
                if item.name == "PAYBYCARD.BY" {
                    #expect(AlwaysRule.merchantKey(for: payment) == nil, "\(row.description)")
                } else if item.name == "TRANSPORT PAYBYCARD.BY" {
                    #expect(AlwaysRule.merchantKey(for: payment) != nil, "\(row.description)")
                }
                let result = engine.suggest(for: payment)
                let expected = item.category.map { FinanceCategory.systemID(for: $0) }
                #expect(result?.categoryID == expected, "\(item.name)")
                if item.category != nil {
                    let reason: CategorySuggestion.Reason = include ? .mcc : .keyword
                    #expect(result?.reason == reason, "\(item.name)")
                }
            }
        }
    }

    /// В этих трёх бланках длинное название в одну строку наложится
    /// на соседнюю сумму. Переносим второе слово в той же колонке.
    private func makePDF(_ source: CategoryStatement) throws -> PDFFixture {
        var pdf = source.pdf()
        guard [.belarusbank, .bnb, .belinvestbank].contains(source.format) else { return pdf }
        let page = source.format == .bnb ? 1 : 0
        for name in ["TRANSPORT PAYBYCARD.BY", "AVTOMOYKA NORD"] {
            let index = try #require(pdf.pages[page].firstIndex { $0.text == name })
            let parts = name.components(separatedBy: " ")
            var second = pdf.pages[page][index]
            pdf.pages[page][index].text = parts[0]
            second.text = parts[1]
            if source.format == .belarusbank { pdf.pages[page][index].y -= 3 }
            second.y += source.format == .belarusbank ? 3 : 10
            pdf.pages[page].insert(second, at: index + 1)
        }
        return pdf
    }
}
