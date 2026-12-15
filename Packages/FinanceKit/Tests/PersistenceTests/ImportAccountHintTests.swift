import Domain
import Foundation
import GRDB
@testable import Persistence
import Testing

@Suite("Подсказки счетов в базе")
struct ImportAccountHintTests {
    private let day = Date(timeIntervalSince1970: 1_790_000_000)

    /// Ключ одной синтетической карты. Ведущие нули должны пережить копирование и миграции.
    private func key() throws -> ImportAccountKey {
        try #require(ImportAccountKey(bankID: "by.priorbank", bankName: "Приорбанк", currency: .byn,
                                      source: .card, digits: "0042"))
    }

    /// Проверяем отказ до первой записи и откат уже записанных изменений.
    enum Failure: CaseIterable { case unverifiedLink, missingHold }

    /// Связь без основания отклоняется до вставки партии. Отсутствие холда
    /// обнаруживается в конце транзакции, после замены подсказки.
    @discardableResult
    private func save(
        _ database: AppDatabase, bankID: String = "by.priorbank", currency: Currency = .byn,
        failure: Failure? = nil
    ) async throws -> ImportBatch {
        let imports = GRDBImportRepository(database: database)
        let selection = try await imports.accountSelection(for: key())
        let account = Account(name: "Карта", kind: .card, currency: currency, bankID: bankID, maskedNumber: "•• 0042")
        let batch = ImportBatch(id: UUID(), accountID: account.id, bankName: selection.key.bankName,
                                fileName: "Тест.pdf", period: DateInterval(start: day, duration: 1),
                                transactionCount: 1, createdAccount: true)
        let row = FinanceTransaction(accountID: account.id, bookedAt: day, amount: Money(-1, currency: currency),
                                     merchantRaw: "Чай", source: .imported, importBatchID: batch.id)
        var snapshot = ImportSnapshot(account: nil, fingerprints: [], earliest: nil,
                                      relatedAccounts: selection.candidates, supersededHolds: [])
        snapshot.acceptedOverlap = Set(try await imports.observeBatches().first { _ in true }?.map(\.id) ?? [])
        snapshot.accountSelection = selection
        snapshot.rememberAccount = true
        let links = failure == .unverifiedLink ? [TransferLink(transactionID: FinanceTransaction.ID(), pairID: UUID())] : []
        let holds = failure == .missingHold ? [FinanceTransaction.ID()] : []
        try await imports.commitImport(batch: batch, accounts: [account], transactions: [row],
                                       links: links, supersededHolds: holds, snapshot: snapshot)
        return batch
    }

    @Test("Ошибка перевода или снятия холда отменяет замену подсказки, вставку счёта, платежа и партии",
          arguments: Failure.allCases)
    func atomicReplacement(failure: Failure) async throws {
        let database = try AppDatabase.inMemory()
        let imports = GRDBImportRepository(database: database)
        let first = try await save(database)
        let before = try await imports.accountSelection(for: key())
        try #require(before.hint?.batchID == first.id)
        await #expect(throws: ImportCommitError.transactionChanged) {
            try await save(database, failure: failure)
        }
        #expect(try await imports.accountSelection(for: key()) == before)
        #expect(try await GRDBTransactionRepository(database: database).transactions(TransactionQuery()).count == 1)
        try await database.writer.read { db in
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM importBatches") == 1)
            #expect(try String.fetchAll(db, sql: "SELECT digits FROM importAccountHints") == ["0042"])
            try db.checkForeignKeys()
        }
        try await imports.rollback(first.id)
        let rolledBack = try await imports.accountSelection(for: key())
        #expect(rolledBack.hint == nil && rolledBack.originals.isEmpty)
    }

    @Test("База отвергает привязку к чужому банку или валюте, включая неверную точность")
    func invalidTarget() async throws {
        let database = try AppDatabase.inMemory()
        await #expect(throws: ImportCommitError.stalePreview) { try await save(database, bankID: "by.other") }
        await #expect(throws: ImportCommitError.stalePreview) { try await save(database, currency: .usd) }
        await #expect(throws: ImportCommitError.stalePreview) {
            try await save(database, currency: Currency(code: "BYN", minorUnitDigits: 3))
        }
        let selection = try await GRDBImportRepository(database: database).accountSelection(for: key())
        #expect(selection.candidates.isEmpty && selection.hint == nil)
    }

    @Test("Изменения реквизитов и мягкое удаление снимают подсказку, переименование её сохраняет",
          arguments: ["currency", "bank", "cash", "delete", "mask"])
    func accountChanges(change: String) async throws {
        let database = try AppDatabase.inMemory()
        let batch = try await save(database)
        let imports = GRDBImportRepository(database: database)
        let accounts = GRDBAccountRepository(database: database)
        var original = try #require(try await imports.accountSelection(for: key()).candidates.first)
        original.name = "Зарплатная"
        try await accounts.save(original)
        #expect(try await imports.accountSelection(for: key()).hint?.accountID == batch.accountID)
        var changed = original
        switch change {
        case "currency":
            changed.currency = .usd
            changed.openingBalance = .zero(.usd)
        case "bank": changed.bankID = "by.other"
        case "cash": changed.kind = .cash
        case "mask": changed.maskedNumber = "•• 1234"
        default: try await accounts.delete(original.id)
        }
        if change != "delete" { try await accounts.save(changed) }
        #expect(try await imports.accountSelection(for: key()).hint == nil)
        // Даже обратная смена реквизитов не является новым согласием.
        if change != "delete" {
            try await accounts.save(original)
            #expect(try await imports.accountSelection(for: key()).hint == nil)
        }
    }

    @Test("Подмена валюты или исходной маски в подсказке не заменяет рабочую базу",
          arguments: ["currency", "digits"])
    func restore(change: String) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        let database = try AppDatabase.inMemory()
        let imports = GRDBImportRepository(database: database)
        try await save(database)
        let initial = try await imports.accountSelection(for: key())
        try database.exportBackup(to: file)
        try await imports.forgetAccountHint(initial)
        let forgotten = try await imports.accountSelection(for: key())
        #expect(forgotten.hint == nil)
        try database.restoreBackup(from: file)
        #expect(try await imports.accountSelection(for: key()) == initial)
        await #expect(throws: ImportCommitError.stalePreview) { try await imports.forgetAccountHint(forgotten) }
        let queue = try DatabaseQueue(path: file.path)
        await #expect(throws: DatabaseError.self) {
            try await queue.write { db in
                try db.execute(sql: "UPDATE importAccountHints SET digits = '0000000000000042'")
            }
        }
        try await queue.write { db in
            if change == "digits" {
                try db.execute(sql: "UPDATE importAccountHints SET digits = '7777'")
            } else {
                try db.execute(sql: "UPDATE importAccountHints SET currencyCode = 'USD'")
            }
        }
        try queue.close()
        #expect(throws: BackupError.notBackup) { try database.restoreBackup(from: file) }
        #expect(try await imports.accountSelection(for: key()) == initial)
    }

    /// В #141 подтверждение категории хранится внутри существующих полей JSON схемы v19.
    /// Проверяем сам текст, чтобы миграция не отбросила поля незнакомой ей версии правила.
    @Test("Миграция подсказок сохраняет подтверждение и основание категории из #141")
    func confirmedCategoryBackup() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        let queue = try DatabaseQueue(path: file.path)
        try AppDatabase.migrator.migrate(queue, upTo: "v19-posting-exclusions-per-batch")
        let account = Account(name: "Карта", kind: .card, currency: .byn, bankID: "by.priorbank", maskedNumber: "•• 0042")
        let category = FinanceCategory.systemID(for: "cafes")
        let rule = UUID()
        let conditions = """
            {"conditions":[{"merchantKey":{"_0":"luna"}},{"merchantSide":{"_0":"expense"}}],
             "confirmation":{"keyVersion":6,"contexts":[{"accountID":"\(account.id.rawValue)","mcc":5812}]}}
            """
        let evidence = """
            {"categoryID":"\(category.rawValue)","reason":"user","ruleID":"\(rule)",
             "merchantKeyVersion":6,"userConfirmed":true}
            """
        let row = FinanceTransaction(accountID: account.id, bookedAt: day, amount: Money(-1, currency: .byn),
                                     merchantRaw: "LUNA", mcc: 5812, categoryID: category, source: .imported)
        try await queue.write { db in
            try AccountRecord(account).insert(db)
            try db.execute(sql: """
                INSERT INTO categoryRules (id, conditions, categoryID, priority, origin, createdAt, updatedAt)
                VALUES (?, ?, ?, 0, 'user', ?, ?)
                """, arguments: [rule, conditions, category.rawValue, day, day])
            var payment = TransactionRecord(row)
            payment.categoryEvidence = evidence
            try payment.insert(db)
        }
        try queue.close()
        let database = try AppDatabase.inMemory()
        try database.restoreBackup(from: file)
        try await database.writer.read { db in
            #expect(try CategoryRuleRecord.fetchOne(db, key: rule)?.conditions == conditions)
            #expect(try TransactionRecord.fetchOne(db, key: row.id.rawValue)?.categoryEvidence == evidence)
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM importAccountHints") == 0)
            try db.checkForeignKeys()
        }
    }

    @Test("Старая копия v19 не превращает исходную маску или партию в согласие")
    func oldBackup() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        let queue = try DatabaseQueue(path: file.path)
        try AppDatabase.migrator.migrate(queue, upTo: "v19-posting-exclusions-per-batch")
        let account = Account(name: "Карта", kind: .card, currency: .byn, bankID: "by.priorbank", maskedNumber: "•• 0042")
        let batch = ImportBatch(id: UUID(), accountID: account.id, bankName: "Приорбанк",
                                fileName: "Тест.pdf", transactionCount: 0, duplicateCount: 1, createdAccount: true)
        try await queue.write { db in
            try AccountRecord(account).insert(db)
            try ImportBatchRecord(batch).insert(db)
        }
        try queue.close()
        let database = try AppDatabase.inMemory()
        try await save(database)
        try database.restoreBackup(from: file)
        let selection = try await GRDBImportRepository(database: database).accountSelection(for: key())
        #expect(selection.hint == nil && selection.originals.isEmpty)
        #expect(selection.candidates.map(\.id) == [account.id])
        #expect(selection.candidates.first?.maskedNumber == account.maskedNumber)
    }
}
