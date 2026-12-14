import Domain
import Foundation
import GRDB
@testable import Persistence
import Testing

@Suite("Сохранение решений по пересекающимся выпискам")
struct PostingExclusionTests {
    @Test("Обновление v17 не создаёт решений задним числом и сохраняет старые отпечатки")
    func migration() async throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: "v17-transaction-posted-at")
        let day = Date(timeIntervalSince1970: 1_790_000_000)
        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let batch = ImportBatch(id: UUID(), accountID: account.id, bankName: "Тестбанк", fileName: "Старая.csv",
                                period: DateInterval(start: day, duration: 1), transactionCount: 1)
        let saved = FinanceTransaction(
            accountID: account.id, bookedAt: day, postedAt: day, amount: Money(minorUnits: -500, currency: .byn),
            merchantRaw: "Кофе", source: .imported, importBatchID: batch.id, fingerprint: "h:1",
            createdAt: day, updatedAt: day
        )
        try await queue.write { db in
            try AccountRecord(account).insert(db)
            try ImportBatchRecord(batch).insert(db)
            try TransactionRecord(saved).insert(db)
        }
        let database = try AppDatabase(queue)
        let transactions = GRDBTransactionRepository(database: database)
        #expect(try await transactions.fingerprints(accountID: account.id) == ["h:1"])
        let query = TransactionQuery.unmatchedPostings(in: [batch.id])
        #expect(try await transactions.transactions(query) == [saved])
    }
}
