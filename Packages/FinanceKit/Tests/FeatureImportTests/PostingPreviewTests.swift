import Domain
import Foundation
@testable import FeatureImport
import StatementImport
import Testing

extension ImportModelTests {
    @Test("Две выписки: совпадение показано, строки не исключены, при смене счёта старый ответ сброшен",
          arguments: [false, true])
    func postingPreview(contractFirst: Bool) async throws {
        let bank = BankInfo(id: "test.bank", name: "Тестбанк", country: "BY", hasOverlappingFormats: true)
        let date = Self.day.addingTimeInterval(2 * 86400)
        let contract = ParsedRow(bookedAt: Self.day, postedAt: date, amount: Self.rows[0].amount, description: "SHOP")
        let byAccount = ParsedRow(bookedAt: date, postedAt: date, amount: Self.rows[0].amount, description: "Покупка")
        let end = ParsedRow(bookedAt: date, postedAt: date, amount: Self.rows[1].amount, description: "Кофе")
        let first = makeModel(FakeParser(bank: bank, rows: [contractFirst ? contract : byAccount, end]))
        let a = Task { await first.observeAccounts() }
        let b = Task { await first.observeBatches() }
        defer { a.cancel(); b.cancel() }
        await first.open(try file())
        try await waitUntil { !first.overlapBlocksImport }
        await first.confirm()
        try await waitUntil { first.accounts.count == 1 && first.batches.count == 1 }
        let batch = try #require(first.batches.first)
        let now = makeModel(FakeParser(bank: bank, rows: [contractFirst ? byAccount : contract, end]))
        let c = Task { await now.observeAccounts() }
        let d = Task { await now.observeBatches() }
        defer { c.cancel(); d.cancel() }
        try await waitUntil { now.accounts.count == 1 && now.batches.count == 1 }
        await now.open(try file("other.csv", "Вторая выписка"))
        #expect(now.overlapBlocksImport)
        #expect(now.plan?.newTransactions.count == 1)
        let watching = Task { await now.observePostingMatches() }
        defer { watching.cancel() }
        try await waitUntil { now.postingCounts[batch.id] == 1 }
        #expect(now.plan?.newTransactions.count == 1)
        #expect(now.overlapBlocksImport)
        now.overlapAccepted = true
        await now.setTarget(.new)
        #expect(now.postingCounts[batch.id] == nil)
        #expect(now.overlapBlocksImport)
        let changed = Task { await now.observePostingMatches() }
        defer { changed.cancel() }
        try await waitUntil { now.postingCounts[batch.id] == 2 }
        var query = TransactionQuery()
        query.importBatchIDs = []
        #expect(try await transactions.transactions(query).isEmpty)
        query.importBatchIDs = [UUID()]
        #expect(try await transactions.transactions(query).isEmpty)
        query.importBatchIDs = [batch.id]
        let rows = try await transactions.transactions(query)
        #expect(rows.count == 2)
        let item = try #require(rows.first)
        try await transactions.delete(item.id)
        try await waitUntil { now.postingCounts[batch.id] == 1 }
        now.reset()
        #expect(now.postingCounts[batch.id] == nil)
    }

    @Test("Выписки без периода и по одной покупке пересекаются по дню проведения", arguments: [false, true])
    func postingWithoutPeriod(contractFirst: Bool) async throws {
        let bank = BankInfo(id: "test.bank", name: "Тестбанк", country: "BY", hasOverlappingFormats: true)
        let date = Self.day.addingTimeInterval(2 * 86400)
        let contract = ParsedRow(bookedAt: Self.day, postedAt: date, amount: Self.rows[0].amount, description: "SHOP")
        let byAccount = ParsedRow(bookedAt: date, postedAt: date, amount: Self.rows[0].amount, description: "Покупка")
        let first = makeModel(FakeParser(bank: bank, rows: [contractFirst ? contract : byAccount]))
        let a = Task { await first.observeAccounts() }
        let b = Task { await first.observeBatches() }
        defer { a.cancel(); b.cancel() }
        await first.open(try file())
        try await waitUntil { !first.overlapBlocksImport }
        await first.confirm()
        try await waitUntil { first.accounts.count == 1 && first.batches.count == 1 }
        let batch = try #require(first.batches.first)
        let second = makeModel(FakeParser(bank: bank, rows: [contractFirst ? byAccount : contract]))
        let c = Task { await second.observeAccounts() }
        let d = Task { await second.observeBatches() }
        defer { c.cancel(); d.cancel() }
        try await waitUntil { second.accounts.count == 1 && second.batches.count == 1 }
        await second.open(try file("other.csv", "Вторая выписка"))
        #expect(second.overlapBlocksImport)
        let observing = Task { await second.observePostingMatches() }
        defer { observing.cancel() }
        try await waitUntil { second.postingCounts[batch.id] == 1 }
        await second.confirm()
        #expect(second.phase == .preview)
        second.overlapAccepted = true
        await second.confirm()
        #expect(second.phase == .done(imported: 1))
    }
}
