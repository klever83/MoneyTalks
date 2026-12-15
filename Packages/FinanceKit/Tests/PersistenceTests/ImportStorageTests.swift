import Domain
import Foundation
import GRDB
import Persistence
import Testing

@Suite("Ошибки хранилища при импорте")
struct ImportStorageTests {
    /// Ограничиваем только число страниц в отдельной базе WAL. Обычные строки помещаются,
    /// а последняя операция требует больше страниц, чем осталось, даже с учётом свободных.
    @Test("SQLITE_FULL отменяет всю партию, после снятия лимита повторный импорт успешен")
    func fullDatabase() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ImportStorage-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pool = try DatabasePool(path: folder.appendingPathComponent("test.sqlite").path)
        defer { try? pool.close() }
        let database = try AppDatabase(pool)
        let imports = GRDBImportRepository(database: database)
        let (length, originalLimit) = try await pool.writeWithoutTransaction { db in
            let originalLimit = try #require(try Int.fetchOne(db, sql: "PRAGMA max_page_count"))
            let pages = try #require(try Int.fetchOne(db, sql: "PRAGMA page_count"))
            let free = try #require(try Int.fetchOne(db, sql: "PRAGMA freelist_count"))
            let size = try #require(try Int.fetchOne(db, sql: "PRAGMA page_size"))
            let limit = try Int.fetchOne(db, sql: "PRAGMA max_page_count = \(pages + 2)")
            try #require(limit == pages + 2)
            return ((free + 8) * size, originalLimit)
        }
        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let batch = ImportBatch(id: UUID(), accountID: account.id, bankName: "Банк", fileName: "test.csv",
                                fileHash: "synthetic", transactionCount: 2, createdAccount: true)
        let rows = ["Кофе", String(repeating: "A", count: length)].map { name in
            FinanceTransaction(accountID: account.id, bookedAt: .now, amount: Money(-1, currency: .byn),
                               merchantRaw: name, source: .imported, importBatchID: batch.id)
        }
        await #expect(throws: ImportCommitError.outOfSpace) {
            try await imports.commitImport(batch: batch, accounts: [account], transactions: rows, links: [])
        }
        let counts = try await pool.read { db in
            try Int.fetchAll(db, sql: """
                SELECT COUNT(*) FROM accounts
                UNION ALL SELECT COUNT(*) FROM importBatches
                UNION ALL SELECT COUNT(*) FROM transactions
                """)
        }
        #expect(counts == [0, 0, 0])

        try await pool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA max_page_count = \(originalLimit)")
        }
        try await imports.commitImport(batch: batch, accounts: [account], transactions: rows, links: [])
        #expect(try await imports.batch(fileHash: "synthetic")?.id == batch.id)
        let saved = try await GRDBTransactionRepository(database: database).transactions(TransactionQuery())
        #expect(Set(saved.map(\.id)) == Set(rows.map(\.id)))
    }

    @Test("Ошибка ссылки на отсутствующий счёт сохраняет код SQLite")
    func foreignKeyFailure() async throws {
        let imports = GRDBImportRepository(database: try AppDatabase.inMemory())
        let batch = ImportBatch(id: UUID(), accountID: Account.ID(), bankName: "Банк",
                                fileName: "test.csv", transactionCount: 0)
        do {
            try await imports.commitImport(batch: batch, accounts: [], transactions: [], links: [])
            Issue.record("Партия без счёта не должна сохраняться")
        } catch let error as DatabaseError {
            #expect(error.extendedResultCode == .SQLITE_CONSTRAINT_FOREIGNKEY)
        }
    }
}
