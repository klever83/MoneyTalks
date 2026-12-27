import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Persistence
import Testing

extension CategoryImportTests {
    @Test("Подтверждённое решение между Альфой и Приором в обоих направлениях", arguments: [false, true])
    @MainActor
    func merchantIdentityImport(reverse: Bool) async throws {
        let run = try ImportRun()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Merchant-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let accounts = Task { await run.model.observeAccounts() }
        let batches = Task { await run.model.observeBatches() }
        defer {
            accounts.cancel()
            batches.cancel()
            try? FileManager.default.removeItem(at: folder)
        }
        let catalog = try await run.categories.categories()
        func load(_ format: CategoryPDF, _ entries: [CategoryRow]) async throws -> [FinanceTransaction] {
            let source = CategoryStatement(format: format, currency: .byn, set: .development,
                                           includeMCC: false, afterReview: false, reviewRows: entries)
            let batch = try await run.load(source, in: folder)
            let rows = try await run.transactions.transactions(TransactionQuery()).filter { $0.importBatchID == batch }
            for sample in try run.check(rows, against: source, catalog: catalog) {
                #expect(sample.actual == sample.row.category, "\(sample.row.name)")
            }
            return rows
        }

        let first = try await load(reverse ? .alfa : .priorCard, [
            .init("BISTRO LIME", -301, "cafes"),
            .init(reverse ? "Яндекс Еда" : "YANDEX.EDA", -302, "cafes")
        ])
        let gifts = FinanceCategory.systemID(for: "gifts")
        for payment in first {
            let rule = try #require(AlwaysRule.make(for: payment, categoryID: gifts, existing: []))
            try await run.rules.save(rule)
        }
        let next = try await load(reverse ? .priorCard : .alfa, [
            .init("BISTRO LIME BANK", -401, nil),
            .init("BANK CARD PAYMENT BISTRO LIME", -402, "gifts"),
            .init(reverse ? "YANDEX.EDA" : "Яндекс Еда", -403, "gifts"),
            .init("YANDEX GO", -404, "taxi"), .init("YANDEX PLUS", -405, "subscriptions"),
            .init("MOBILE BANK", -406, nil),
            .init("Retail BLR BANK CARD PAYMENT BISTRO LIME", -407, "gifts"),
            .init("REFUND: BANK CARD PAYMENT BISTRO LIME", 408, "gifts"),
            .init("Возврат покупки PAYMENT BY BANK CARD BISTRO LIME", 409, "gifts"),
            .init("Retail RUS BANK CARD PAYMENT BISTRO LIME", -410, "gifts"),
            .init("Retail GEO PAYMENT BY BANK CARD BISTRO LIME", -411, "gifts"),
            .init("Retail NLD BANK CARD PAYMENT BISTRO LIME", -412, "gifts")
        ])
        #expect(next.filter { $0.categoryEvidence?.reason == .user }.count == 8)
        let history = try await run.transactions.transactions(TransactionQuery())
        #expect(first.allSatisfy(history.contains))
    }
}
