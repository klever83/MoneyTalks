import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Persistence
import Testing

extension CategoryImportTests {
    @Test("Тип места в восьми форматах PDF и в трёх из них с MCC", arguments: [false, true])
    @MainActor
    func merchantTypes(includeMCC: Bool) async throws {
        let run = try ImportRun()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MerchantType-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let observing = Task { await run.model.observeAccounts() }
        let histories = Task { await run.model.observeBatches() }
        defer {
            observing.cancel()
            histories.cancel()
            try? FileManager.default.removeItem(at: folder)
        }
        let catalog = try await run.categories.categories()
        for format in CategoryPDF.allCases where !includeMCC || format.hasMCC {
            var trip = CategoryRow("TRANSPORT PAYBYCARD.BY", -120, "transport", 4111)
            if format == .belinvestbank { trip.fee = 37 }
            let channel = CategoryRow("PAYBYCARD.BY", -232, nil)
            let source = CategoryStatement(
                format: format, currency: .byn, set: .development, includeMCC: includeMCC, afterReview: false,
                reviewRows: [
                    trip, .init("AVTOMOYKA", -2150, "transport", 7542),
                    .init("BISTRO LIME", -1090, "cafes", 5812), .init("STROYMARKET", -1430, "home", 5211),
                    .init("TRANSPORT", -231, nil), channel,
                    .init("MOBILE BANK", -233, nil), .init("BISTRO BANK", -234, nil)
                ]
            )
            var pdf = source.pdf()
            if format.hasMCC {
                // В узкой колонке переносим второе слово, чтобы не перекрыть сумму.
                let page = format == .bnb ? 1 : 0
                let index = try #require(pdf.pages[page].firstIndex { $0.text == trip.name })
                var second = pdf.pages[page][index]
                pdf.pages[page][index].text = "TRANSPORT"
                second.text = "PAYBYCARD.BY"
                if format == .belarusbank { pdf.pages[page][index].y -= 3 }
                second.y += format == .belarusbank ? 3 : 10
                pdf.pages[page].insert(second, at: index + 1)
            }
            let id = try await run.load(source, in: folder, pdf: pdf.data())
            let rows = try await run.transactions.transactions(TransactionQuery()).filter { $0.importBatchID == id }
            let samples = try run.check(rows, against: source, catalog: catalog)
            for sample in samples {
                #expect(sample.actual == sample.row.category, "\(sample.key) \(sample.row.name)")
            }
            let reason: CategoryEvidence.Reason = includeMCC ? .mcc : .keyword
            #expect(rows.filter { $0.categoryEvidence?.reason == reason }.count == 4)
            let payment = try #require(rows.first { $0.amount.minorUnits == channel.minor })
            #expect(AlwaysRule.merchantKey(for: payment) == nil, "\(payment.merchantRaw)")
        }
    }
}
