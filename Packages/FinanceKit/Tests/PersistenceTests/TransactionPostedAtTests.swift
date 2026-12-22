import Categorization
import Domain
import Foundation
import GRDB
@testable import Persistence
import Testing

@Suite("Дата проведения операции")
struct TransactionPostedAtTests {
    let card = Account(name: "Карта", kind: .card, currency: .byn)
    let booked = Date(timeIntervalSince1970: 1_790_000_000)

    @Test("Перенос границы допустим только для проведённой строки из партии того же банка и счёта",
          arguments: ["confirmed", "manual", "pending", "missing", "noSource", "bank", "account", "outside"])
    func historyBoundary(_ variant: String) async throws {
        let db = try AppDatabase.inMemory()
        let transactions = GRDBTransactionRepository(database: db)
        let other = Account(name: "Другой", kind: .current, currency: .byn)
        let posted = booked.addingTimeInterval(2 * 86_400)
        let period = DateInterval(start: posted, duration: 86_399)
        let batch = ImportBatch(
            id: UUID(), accountID: variant == "account" ? other.id : card.id,
            bankName: variant == "bank" ? "Другой банк" : "Банк", fileName: "Тест",
            period: variant == "outside" ? DateInterval(start: booked, duration: 1) : period, transactionCount: 1
        )
        let item = FinanceTransaction(
            accountID: card.id, bookedAt: booked, postedAt: variant == "missing" ? nil : posted,
            amount: Money(minorUnits: -500, currency: .byn), merchantRaw: "Тест",
            source: variant == "manual" ? .manual : .imported,
            importBatchID: variant == "noSource" ? nil : batch.id, isPending: variant == "pending"
        )
        try await GRDBImportRepository(database: db).commitImport(
            batch: batch, accounts: [card, other], transactions: [item], links: []
        )
        let history = try await transactions.postingHistory(accountID: card.id, bankName: "Банк", period: period)
        #expect(history.earliest == (variant == "confirmed" ? posted : booked))
        #expect(history.rows.map(\.id) == (variant == "confirmed" ? [item.id] : []))
        #expect(try await transactions.earliestBookedAt(accountID: card.id) == booked)
    }

    @Test("Копия v16 восстанавливается без подстановки даты операции в дату проведения")
    func legacyBackup() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        let source = try DatabaseQueue(path: file.path)
        try AppDatabase.migrator.migrate(source, upTo: "v16-category-evidence")
        let old = FinanceTransaction(
            accountID: card.id, bookedAt: booked, amount: Money(minorUnits: -500, currency: .byn),
            merchantRaw: "Кофе", source: .imported, createdAt: booked, updatedAt: booked
        )
        try await source.write { db in
            try AccountRecord(card).insert(db)
            try insertLegacyTransaction(old, in: db)
        }
        try source.close()

        let database = try AppDatabase.inMemory()
        try database.restoreBackup(from: file)
        let saved = try await GRDBTransactionRepository(database: database).transactions(TransactionQuery())
        #expect(saved == [old])
        #expect(saved.first?.postedAt == nil)
    }

    @Test("Импорт, пересчёт категории, сохранение и восстановление копии сохраняют обе даты")
    func roundTrip() async throws {
        let database = try AppDatabase.inMemory()
        let transactions = GRDBTransactionRepository(database: database)
        let posted = booked.addingTimeInterval(86_400)
        let payment = FinanceTransaction(
            accountID: card.id, bookedAt: booked, postedAt: posted, amount: Money(minorUnits: -500, currency: .byn),
            merchantRaw: "EVROOPT", source: .imported, fingerprint: "test"
        )
        try await GRDBImportRepository(database: database).commitImport(accounts: [card], transactions: [payment], links: [])
        let categorizer = RuleBasedTransactionCategorizer(repository: GRDBCategoryRuleRepository(database: database))
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: categorizer) == 1)
        var saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.postedAt == posted)
        saved.note = "Покупка"
        try await transactions.save([saved])

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        try database.exportBackup(to: file)
        let target = try AppDatabase.inMemory()
        try target.restoreBackup(from: file)
        let rows = try await GRDBTransactionRepository(database: target).transactions(TransactionQuery())
        let restored = try #require(rows.first)
        #expect(restored.bookedAt == booked && restored.postedAt == posted)
        #expect(restored.fingerprint == payment.fingerprint && restored.note == saved.note)
    }
}
