import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    @Test("Решение по одному холду MOBILE BANK переходит только на его проведение и переживает откат",
          arguments: [false, true])
    func postedChannelDecision(undo: Bool) async throws {
        let pending = ParsedRow(
            bookedAt: Self.day, amount: Money(minorUnits: -700, currency: .byn),
            description: "MOBILE BANK", isPending: true
        )
        let first = makeModel(FakeParser(rows: [pending, pending]))
        await first.open(try file("holds.csv", "Холды"))
        await first.confirm()
        try #require(first.phase == .done(imported: 2))

        let holds = try await transactions.transactions(TransactionQuery())
        let accountID = try #require(holds.first?.accountID)
        let key = ImportDeduplicator.fingerprint(for: pending, accountID: accountID, occurrence: 1)
        let chosen = try #require(holds.first { $0.fingerprint == key })
        let channel = try #require(QuickReview.channelGroups(holds).first?.selecting([chosen.id]))
        var answer = try #require(QuickReview.markAsTransfers(channel).first)
        if undo { answer = try #require(QuickReview.undoTransfer(answer)) }
        answer.note = "Ручной выбор"
        try await transactions.saveReview([answer], replacing: [chosen], rule: nil)

        var posted = pending
        posted.isPending = false
        var next = posted
        next.bookedAt = Self.day.addingTimeInterval(3600)
        let second = makeModel(FakeParser(rows: [posted, posted, next]))
        let observing = Task { await second.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { second.accounts.count == 1 }
        let url = try file("posted.csv", "Проведение")
        await second.open(url)
        let plan = try #require(second.plan)
        #expect(plan.replacedHolds.count == 2 && plan.links.isEmpty)
        let fingerprint = ImportDeduplicator.fingerprint(for: posted, accountID: accountID, occurrence: 1)
        let replacement = try #require(plan.newTransactions.first { $0.fingerprint == fingerprint })
        #expect(plan.replacedHoldByTransactionID[replacement.id]?.id == chosen.id)
        #expect(replacement.kind == (undo ? .expense : .transfer))
        #expect(replacement.transferDeclined == undo && replacement.transferPairID == nil)
        #expect(replacement.categoryID == nil && replacement.note == answer.note)
        await second.confirm()
        try #require(second.phase == .done(imported: 3))

        let saved = try await transactions.transactions(TransactionQuery())
        let row = try #require(saved.first { $0.id == replacement.id })
        #expect(!row.isPending && row.kind == answer.kind && row.transferDeclined == undo)
        let others = saved.filter { $0.id != row.id }
        #expect(others.count == 2 && others.allSatisfy {
            $0.kind == .expense && !$0.transferDeclined && $0.categoryID == nil && $0.note.isEmpty
        })
        #expect(QuickReview.progress(saved).byCurrency.first?.count == (undo ? 3 : 2))
        #expect(try await GRDBCategoryRuleRepository(database: database).rules().isEmpty)

        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        let restored = try await transactions.transactions(TransactionQuery())
        let original = try #require(restored.first { $0.id == chosen.id })
        #expect(restored.count == 2 && original.isPending)
        #expect(original.kind == answer.kind && original.transferDeclined == undo)
        await second.open(url)
        let repeated = try #require(second.plan?.newTransactions.first { $0.fingerprint == fingerprint })
        #expect(repeated.kind == answer.kind && repeated.transferDeclined == undo)
    }
}
