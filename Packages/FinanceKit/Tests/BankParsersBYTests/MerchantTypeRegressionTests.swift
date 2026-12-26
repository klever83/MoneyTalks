import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Persistence
import Testing

extension CategoryImportTests {
    @Test("Сохранённый выбор для проезда, одноимённый банк, комиссии и канал без получателя")
    @MainActor
    func reviewMerchantTypes() async throws {
        let run = try ImportRun()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MerchantReview-\(UUID())")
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
                                           includeMCC: true, afterReview: false, reviewRows: entries)
            var pdf = source.pdf()
            if format == .bnb || format == .belinvestbank {
                // В узкой колонке БНБ переносим название, в Белинвестбанке — город.
                let page = format == .bnb ? 1 : 0
                for index in pdf.pages[page].indices {
                    let cell = pdf.pages[page][index]
                    if format == .bnb, cell.text == "Возврат" {
                        // БНБ может указать MCC и у обычного поступления.
                        pdf.pages[page][index].text = "Зачисление на счет"
                    }
                    guard cell.text.contains(" "), entries.contains(where: { $0.name == cell.text }) else { continue }
                    let split = format == .bnb ? cell.text.lastIndex(of: " ") : cell.text.firstIndex(of: " ")
                    let space = try #require(split)
                    pdf.pages[page][index].text = String(cell.text[..<space])
                    pdf.text(String(cell.text[cell.text.index(after: space)...]), x: cell.x, y: cell.y + 10)
                }
            }
            let batch = try await run.load(source, in: folder, pdf: pdf.data())
            let rows = try await run.transactions.transactions(TransactionQuery()).filter { $0.importBatchID == batch }
            for sample in try run.check(rows, against: source, catalog: catalog) {
                #expect(sample.actual == sample.row.category, "\(sample.row.name)")
            }
            return rows
        }

        let old = CategoryRule(conditions: [.merchantKey("paybycard"), .merchantSide(.expense)],
                               categoryID: FinanceCategory.systemID(for: "gifts"), origin: .user)
        try await run.rules.save(old)
        let prior = try await load(.priorCard, [
            .init("Retail BLR TRANSPORT PAYBYCARD.BY", -120, "gifts"),
            .init("TRANSPORT PAYBYCARD.BY", -121, "transport"),
            .init("Retail BLR PAYBYCARD.BY", -230, nil)
        ])
        #expect(prior.first { $0.amount.minorUnits == -120 }?.categoryEvidence?.ruleID == old.id)

        let trip = try #require(prior.first { $0.merchantRaw == "TRANSPORT PAYBYCARD.BY" })
        let current = try #require(AlwaysRule.make(for: trip, categoryID: FinanceCategory.systemID(for: "travel"),
                                                  existing: [old]))
        try await run.rules.save(current)
        _ = try await load(.alfa, [
            .init("Retail BLR TRANSPORT PAYBYCARD.BY", -123, "travel"),
            .init("Retail BLR TRANSPORT PAYBYCARD.BY BANK", -122, nil)
        ])
        _ = try await load(.bnb, [
            .init("FEE AVTOMOYKA", -150, nil, 7542),
            .init("Плата за услуги AVTOMOYKA", -151, nil, 7542),
            .init("AVTOMOYKA", 200, nil, 7542)
        ])
        let channel = try await load(.belinvestbank, [
            .init("PAYBYCARD.BY >g PINSK BY", -240, nil), .init("PAYBYCARD.BY >g PINSK BY", -241, nil)
        ])
        let groups = UncategorizedReview.groups(channel)
        #expect(groups.count == 2)
        #expect(groups.allSatisfy { !$0.canCreateRule })
    }
}
