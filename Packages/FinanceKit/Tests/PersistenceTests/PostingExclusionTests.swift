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
        let query = TransactionQuery.postings(in: [batch.id])
        #expect(try await transactions.transactions(query) == [saved])
    }

    @Test("Копия v18 сохраняет решения, уникальность платежа после обновления ограничена одной партией")
    func migrateConfirmedPostings() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        let source = try DatabaseQueue(path: file.path)
        try AppDatabase.migrator.migrate(source, upTo: "v18-import-posting-exclusions")
        let day = Date(timeIntervalSince1970: 1_790_000_000)
        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let original = ImportBatch(id: UUID(), accountID: account.id, bankName: "Тестбанк",
                                   fileName: "Карта.csv", transactionCount: 1)
        let saved = FinanceTransaction(
            accountID: account.id, bookedAt: day, postedAt: day, amount: Money(minorUnits: -500, currency: .byn),
            merchantRaw: "Кофе", source: .imported, importBatchID: original.id, fingerprint: "h:card"
        )
        let previous = ImportBatch(id: UUID(), accountID: account.id, bankName: original.bankName,
                                   fileName: "Счёт.csv", transactionCount: 0, duplicateCount: 1)
        let insert = """
            INSERT INTO importPostingExclusions (batchID, accountID, fingerprint, transactionID)
            VALUES (?, ?, ?, ?)
            """
        try await source.write { db in
            try AccountRecord(account).insert(db)
            try ImportBatchRecord(original).insert(db)
            try TransactionRecord(saved).insert(db)
            try ImportBatchRecord(previous).insert(db)
            try db.execute(sql: insert, arguments: [previous.id, account.id.rawValue, "h:v1", saved.id.rawValue])
            let old = try db.indexes(on: "importPostingExclusions")
            #expect(old.contains { $0.isUnique && $0.columns == ["transactionID"] })
        }
        try source.close()

        let queue = try DatabaseQueue()
        let database = try AppDatabase(queue)
        try database.restoreBackup(from: file)
        let transactions = GRDBTransactionRepository(database: database)
        let history = try await transactions.importFingerprints(accountID: account.id)
        #expect(history.exact == ["h:card"])
        #expect(history.confirmed["h:v1"]?.transactionID == saved.id)
        #expect(history.confirmed["h:v1"]?.batchID == previous.id)
        try await queue.read { db in
            let indexes = try db.indexes(on: "importPostingExclusions")
            #expect(indexes.contains { $0.isUnique && $0.columns == ["accountID", "fingerprint"] })
            #expect(indexes.contains { $0.isUnique && $0.columns == ["batchID", "transactionID"] })
            #expect(indexes.contains { !$0.isUnique && $0.columns == ["transactionID"] })
            #expect(!indexes.contains { $0.isUnique && $0.columns == ["transactionID"] })
            try db.checkForeignKeys()
        }
        // Даже при обходе превью одна партия не может зачесть две строки за один платёж.
        do {
            try await queue.write { db in
                try db.execute(sql: insert, arguments: [previous.id, account.id.rawValue, "h:v2", saved.id.rawValue])
            }
            Issue.record("Индекс пропустил вторую связь с тем же платежом в одной партии")
        } catch let error as DatabaseError {
            #expect(error.extendedResultCode == .SQLITE_CONSTRAINT_UNIQUE)
        }
        #expect(try await transactions.importFingerprints(accountID: account.id) == history)
    }
}
