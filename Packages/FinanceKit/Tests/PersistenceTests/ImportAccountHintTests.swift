import Domain
import Foundation
import GRDB
@testable import Persistence
import Testing

@Suite("Подсказки счетов в базе")
struct ImportAccountHintTests {
    private let day = Date(timeIntervalSince1970: 1_790_000_000)

    /// Ключ одной синтетической карты. Ведущие нули должны пережить копирование и миграции.
    private func key(_ currency: Currency = .byn) throws -> ImportAccountKey {
        try #require(ImportAccountKey(bankID: "by.priorbank", bankName: "Приорбанк", currency: currency,
                                      source: .card, digits: "0042"))
    }

    /// Проверяем отказ до первой записи и откат уже записанных изменений.
    enum Failure: CaseIterable { case unverifiedLink, missingHold, lateWrite }

    /// Связь без основания и несовпадающий снимок холдов проверяются до вставки.
    /// Отдельный сбой при вставке платежа проверяет откат уже изменённой подсказки.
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

    @Test("Сбой до записи или после замены подсказки отменяет всю партию, включая счёт и платёж",
          arguments: Failure.allCases)
    func atomicReplacement(failure: Failure) async throws {
        let database = try AppDatabase.inMemory()
        let imports = GRDBImportRepository(database: database)
        let first = try await save(database)
        let before = try await imports.accountSelection(for: key())
        try #require(before.hint?.batchID == first.id)
        switch failure {
        case .unverifiedLink, .missingHold:
            let expected: ImportCommitError = failure == .missingHold ? .stalePreview : .transactionChanged
            await #expect(throws: expected) {
                try await save(database, failure: failure)
            }
        case .lateWrite:
            // Ошибка срабатывает только после привязки подсказки к новой партии.
            try await database.writer.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER fail_after_new_hint BEFORE INSERT ON transactions
                    WHEN EXISTS (SELECT 1 FROM importAccountHints WHERE batchID = NEW.importBatchID)
                    BEGIN SELECT RAISE(ABORT, 'Сбой после замены подсказки'); END
                    """)
            }
            await #expect(throws: DatabaseError.self) {
                try await save(database, failure: failure)
            }
        }
        #expect(try await imports.accountSelection(for: key()) == before)
        #expect(try await GRDBTransactionRepository(database: database).transactions(TransactionQuery()).count == 1)
        try await database.writer.read { db in
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM importBatches") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM accounts") == 1)
            #expect(try String.fetchAll(db, sql: "SELECT digits FROM importAccountHints") == ["0042"])
            try db.checkForeignKeys()
        }
        try await imports.rollback(first.id)
        let rolledBack = try await imports.accountSelection(for: key())
        #expect(rolledBack.hint == nil && rolledBack.originals.isEmpty)
    }

    @Test("Регистр кода в подсказке не мешает её найти и заменить с согласия без второго владельца")
    func mixedCaseHint() async throws {
        let database = try AppDatabase.inMemory()
        let imports = GRDBImportRepository(database: database)
        let first = try await save(database)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE importAccountHints SET currencyCode = 'bYn'")
        }
        let shown = try await imports.accountSelection(for: key())
        #expect(shown.hint?.batchID == first.id)
        let wrongBank = try #require(ImportAccountKey(bankID: shown.key.bankID, bankName: "Другой банк",
                                                     currency: .byn, source: .card, digits: shown.key.digits))
        await #expect(throws: ImportCommitError.stalePreview) { try await imports.accountSelection(for: wrongBank) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        try database.exportBackup(to: file)
        try database.restoreBackup(from: file)
        #expect(try await imports.accountSelection(for: key()) == shown)
        let second = try await save(database)
        let count = try await database.writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM importAccountHints")
        }
        #expect(count == 1)
        await #expect(throws: ImportCommitError.stalePreview) { try await imports.forgetAccountHint(shown) }
        try await imports.rollback(first.id)
        let current = try await imports.accountSelection(for: key())
        #expect(current.hint == .init(accountID: second.accountID, batchID: second.id))
        try await imports.forgetAccountHint(current)
        #expect(try await imports.accountSelection(for: key()).hint == nil)
    }

    /// Имитируем входной файл старой версии. Штатный экспорт исключает повреждённые
    /// привязки, поэтому проверку отказа при восстановлении запускаем на прямом снимке SQLite.
    private func rawBackup(_ database: AppDatabase, to url: URL) throws {
        let copy = try DatabaseQueue(path: url.path)
        try database.writer.backup(to: copy)
        try copy.close()
    }

    @Test("При трёх совпадениях ограничение выборки учитывает только действующие подсказки",
          arguments: [[], [0], [1], [2], [0, 1], [0, 2], [1, 2], [0, 1, 2]])
    func validOwnersBeforeLimit(valid: [Int]) async throws {
        let database = try AppDatabase.inMemory()
        let owners = try await [save(database), save(database), save(database)]
        try await database.writer.write { db in
            // Последнее согласие оставило одну связь BYN. Возвращаем две прежние в другом регистре.
            for (index, code) in ["ByN", "byn"].enumerated() {
                try db.execute(sql: """
                    INSERT INTO importAccountHints (bankID, currencyCode, source, digits, batchID)
                    SELECT bankID, ?, source, digits, ? FROM importAccountHints WHERE currencyCode = 'BYN'
                    """, arguments: [code, owners[index].id])
                try #require(db.changesCount == 1)
            }
            for index in owners.indices where !valid.contains(index) {
                try db.execute(sql: "UPDATE importBatches SET createdAccountSource = 'account' WHERE id = ?",
                               arguments: [owners[index].id])
            }
        }
        let imports = GRDBImportRepository(database: database)
        if valid.count > 1 {
            await #expect(throws: ImportCommitError.stalePreview) { try await imports.accountSelection(for: key()) }
        } else {
            let selection = try await imports.accountSelection(for: key())
            #expect(selection.hint?.batchID == valid.first.map { owners[$0].id })
        }
    }

    @Test("Подсказки с одним ключом в разных регистрах не дают выбрать произвольного владельца")
    func duplicateHintOwners() async throws {
        let database = try AppDatabase.inMemory()
        let first = try await save(database)
        try await save(database)
        try await database.writer.write { db in
            try db.execute(sql: """
                INSERT INTO importAccountHints (bankID, currencyCode, source, digits, batchID)
                SELECT bankID, 'byn', source, digits, ? FROM importAccountHints
                """, arguments: [first.id])
        }
        let imports = GRDBImportRepository(database: database)
        await #expect(throws: ImportCommitError.stalePreview) { try await imports.accountSelection(for: key()) }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        try rawBackup(database, to: file)
        let target = try AppDatabase.inMemory()
        let original = try await save(target)
        #expect(throws: BackupError.notBackup) { try target.restoreBackup(from: file) }
        let selection = try await GRDBImportRepository(database: target).accountSelection(for: key())
        #expect(selection.hint?.batchID == original.id)

        let clean = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: clean) }
        try database.exportBackup(to: clean)
        try target.restoreBackup(from: clean)
        let restored = try await GRDBImportRepository(database: target).accountSelection(for: key())
        #expect(restored.hint == nil && restored.candidates.count == 2)
        #expect(try await GRDBTransactionRepository(database: target).transactions(TransactionQuery()).count == 2)
        await #expect(throws: ImportCommitError.stalePreview) { try await imports.accountSelection(for: key()) }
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

    /// Запись из v20 создаём напрямую. Изменение кода уже связанного счёта
    /// запустило бы триггер удаления подсказки и скрыло бы повреждение.
    private func hintDatabase(
        currency: Currency, kind: String, remember: Bool = true, otherBank: Bool = false
    ) async throws -> AppDatabase {
        let database = try AppDatabase.inMemory()
        let key = try key()
        let bankID = otherBank ? "by.other" : key.bankID
        let bankName = otherBank ? "Другой банк" : key.bankName
        let account = Account(name: "Карта", kind: .card, currency: currency,
                              bankID: bankID, maskedNumber: "•• 0042")
        let batch = ImportBatch(id: UUID(), accountID: account.id, bankName: bankName, fileName: "Тест.pdf",
                                transactionCount: 0, duplicateCount: 1, createdAccount: true)
        try await database.writer.write { db in
            var stored = AccountRecord(account)
            stored.currencyCode = currency.code.lowercased()
            stored.kind = kind
            try stored.insert(db)
            try ImportBatchRecord(batch).insert(db)
            try db.execute(sql: "UPDATE importBatches SET createdAccountSource = 'card'")
            if remember {
                try db.execute(sql: """
                    INSERT INTO importAccountHints (bankID, currencyCode, source, digits, batchID)
                    VALUES (?, ?, 'card', ?, ?)
                    """, arguments: [bankID, currency.code, key.digits, batch.id])
            }
        }
        return database
    }

    @Test("Неизвестный код валюты или недопустимый тип получателя не заменяет рабочую базу",
          arguments: [("by1", "card"), ("chf", "card"), ("byn", "invalid"), ("byn", "cash")])
    func invalidHintRecipient(code: String, kind: String) async throws {
        let source = try await hintDatabase(currency: Currency(code: code), kind: kind)
        let valid = try await source.writer.read { db in try hasValidImportAccountHints(in: db) }
        #expect(!valid)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        try rawBackup(source, to: file)
        let originalFile = try Data(contentsOf: file)
        let target = try AppDatabase.inMemory()
        let original = try await save(target)
        #expect(throws: BackupError.notBackup) { try target.restoreBackup(from: file) }
        let batches = try await GRDBImportRepository(database: target).observeBatches().first { _ in true }
        #expect(batches?.map(\.id) == [original.id])
        #expect(try Data(contentsOf: file) == originalFile)
        // При запуске подсказка удаляется. Неизвестный тип счёта остаётся ошибкой
        // даже без неё, а известный тип и неподдерживаемая валюта без подсказки допустимы.
        let working = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: working) }
        try FileManager.default.copyItem(at: file, to: working)
        let opened = try AppDatabase.open(at: working)
        defer { try? opened.writer.close() }
        #expect(try await opened.writer.read { try hasValidImportAccountHints(in: $0) })
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: output) }
        if kind == "invalid" {
            try target.exportBackup(to: output)
            let previous = try Data(contentsOf: output)
            for db in [source, opened] {
                #expect(throws: BackupError.notBackup) { try db.exportBackup(to: output) }
                #expect(try Data(contentsOf: output) == previous)
            }
        } else {
            try opened.exportBackup(to: output)
            try target.restoreBackup(from: output)
            let accounts = try await GRDBAccountRepository(database: target).observeAccounts().first { _ in true }
            #expect(accounts?.map(\.currency) == [Currency(code: code)])
        }
        #expect(try Data(contentsOf: file) == originalFile)
    }

    @Test("Неизвестный тип счёта отменяет импорт при создании и замене подсказки",
          arguments: [false, true])
    func rejectUnknownRecipientKind(replacing: Bool) async throws {
        let database = try await hintDatabase(currency: .byn, kind: "card", remember: replacing)
        let key = try key()
        let account = Account(name: "Получатель", kind: .current, currency: .byn, bankID: key.bankID)
        try await database.writer.write { db in
            var stored = AccountRecord(account)
            stored.kind = "invalid"
            try stored.insert(db)
        }
        let imports = GRDBImportRepository(database: database)
        let before = try await imports.accountSelection(for: key)
        try #require((before.hint != nil) == replacing)
        let recipient = try #require(before.candidates.first { $0.id == account.id })
        try #require(recipient.kind == .current)
        let batch = ImportBatch(id: UUID(), accountID: recipient.id, bankName: key.bankName, fileName: "Тест.pdf",
                                period: DateInterval(start: day, duration: 1), transactionCount: 1)
        let row = FinanceTransaction(accountID: recipient.id, bookedAt: day, amount: Money(-1, currency: .byn),
                                     merchantRaw: "Чай", source: .imported, importBatchID: batch.id)
        var snapshot = ImportSnapshot(account: recipient, fingerprints: [], earliest: nil,
                                      relatedAccounts: [], supersededHolds: [])
        snapshot.acceptedOverlap = []
        snapshot.accountSelection = before
        snapshot.rememberAccount = true
        await #expect(throws: ImportCommitError.stalePreview) {
            try await imports.commitImport(batch: batch, accounts: [], transactions: [row],
                                           links: [], supersededHolds: [], snapshot: snapshot)
        }
        #expect(try await imports.accountSelection(for: key) == before)
        try await database.writer.read { db in
            try db.checkForeignKeys()
            #expect(try hasValidImportAccountHints(in: db))
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM importBatches") == 1)
            #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM transactions") == 0)
        }
    }

    @Test("Все валюты подсказок восстанавливаются независимо от регистра кода", arguments: Currency.supported)
    func supportedHint(currency: Currency) async throws {
        let source = try await hintDatabase(currency: currency, kind: Account.Kind.savings.rawValue)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        try source.exportBackup(to: file)
        let target = try AppDatabase.inMemory()
        try target.restoreBackup(from: file)
        let selection = try await GRDBImportRepository(database: target).accountSelection(for: key(currency))
        let account = try #require(selection.candidates.first)
        #expect(account.currency == currency && account.kind == .savings)
        #expect(selection.hint?.accountID == account.id)
    }

    @Test("Список валют Приорбанка не ограничивает счета без подсказки или подсказки другого банка",
          arguments: [(Currency(code: "CHF"), true), (Currency(code: "CHF"), false),
                      (Currency(code: "JPY", minorUnitDigits: 0), false),
                      (Currency(code: "KWD", minorUnitDigits: 3), false),
                      (Currency(code: "BYN", minorUnitDigits: 4), false)])
    func outsidePriorHints(currency: Currency, otherBank: Bool) async throws {
        let source = try await hintDatabase(currency: currency, kind: Account.Kind.current.rawValue,
                                            remember: otherBank, otherBank: otherBank)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        try source.exportBackup(to: file)
        let target = try AppDatabase.inMemory()
        try target.restoreBackup(from: file)
        let accounts = try await GRDBAccountRepository(database: target).observeAccounts().first { _ in true }
        #expect(accounts?.map(\.currency) == [currency])
    }

    @Test("Подмена валюты, исходной маски или владельца подсказки не заменяет рабочую базу",
          arguments: ["currency", "digits", "source", "bank", "rolledBack", "precision"])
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
            switch change {
            case "digits": try db.execute(sql: "UPDATE importAccountHints SET digits = '7777'")
            case "source": try db.execute(sql: "UPDATE importAccountHints SET source = 'account'")
            case "bank": try db.execute(sql: "UPDATE importAccountHints SET bankID = 'by.other'")
            case "rolledBack": try db.execute(sql: "UPDATE importBatches SET rolledBackAt = importedAt")
            case "precision":
                // Смена точности самого счёта снимает связь триггером. Подменяем получателя партии.
                let other = Account(name: "Другой", kind: .card, currency: Currency(code: "BYN", minorUnitDigits: 3),
                                    bankID: "by.priorbank", maskedNumber: "•• 0042")
                try AccountRecord(other).insert(db)
                try db.execute(sql: "UPDATE importBatches SET accountID = ?", arguments: [other.id.rawValue])
            default: try db.execute(sql: "UPDATE importAccountHints SET currencyCode = 'USD'")
            }
        }
        try queue.close()
        let input = try Data(contentsOf: file)
        #expect(throws: BackupError.notBackup) { try database.restoreBackup(from: file) }
        #expect(try await imports.accountSelection(for: key()) == initial)
        #expect(try Data(contentsOf: file) == input)

        let failed = FileManager.default.temporaryDirectory.appendingPathComponent("Recovery-\(UUID())")
        try AppDatabase.prepareDirectory(failed)
        defer { try? FileManager.default.removeItem(at: failed) }
        let path = failed.appendingPathComponent(AppDatabase.databaseName)
        let marker = Data("Сбой запуска".utf8)
        try marker.write(to: path)
        #expect(throws: BackupError.notBackup) { try AppDatabase.recover(from: file, in: failed) }
        #expect(try Data(contentsOf: path) == marker)
        #expect(try Data(contentsOf: file) == input)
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

    @Test("После восстановления v19 и переименования только явный выбор создаёт подсказку для новой копии",
          arguments: ["BYN", "byn", "bYn"])
    func oldBackup(code: String) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        let queue = try DatabaseQueue(path: file.path)
        try AppDatabase.migrator.migrate(queue, upTo: "v19-posting-exclusions-per-batch")
        let account = Account(name: "Карта", kind: .card, currency: .byn, bankID: "by.priorbank", maskedNumber: "•• 0042")
        let batch = ImportBatch(id: UUID(), accountID: account.id, bankName: "Приорбанк",
                                fileName: "Тест.pdf", transactionCount: 0, duplicateCount: 1, createdAccount: true)
        try await queue.write { db in
            var stored = AccountRecord(account)
            stored.currencyCode = code
            try stored.insert(db)
            try ImportBatchRecord(batch).insert(db)
        }
        try queue.close()
        let input = try Data(contentsOf: file)
        let database = try AppDatabase.inMemory()
        try await save(database)
        try database.restoreBackup(from: file)
        #expect(try Data(contentsOf: file) == input)
        let selection = try await GRDBImportRepository(database: database).accountSelection(for: key())
        #expect(selection.hint == nil && selection.originals.isEmpty)
        #expect(selection.candidates.map(\.id) == [account.id])
        #expect(selection.candidates.first?.maskedNumber == account.maskedNumber)

        // Открытие рабочей базы v19 и восстановление её копии дают один и тот же выбор.
        let working = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: working) }
        try FileManager.default.copyItem(at: file, to: working)
        let opened = try AppDatabase.open(at: working)
        #expect(try await GRDBImportRepository(database: opened).accountSelection(for: key()) == selection)
        try opened.writer.close()

        let accounts = GRDBAccountRepository(database: database)
        let original = try #require(selection.candidates.first)
        try await accounts.update(AccountEdit(original: original, name: "Зарплатная", kind: original.kind))
        let imports = GRDBImportRepository(database: database)
        let preview = try await imports.accountSelection(for: key())
        let renamed = try #require(preview.candidates.first)
        #expect(renamed.name == "Зарплатная")
        var snapshot = ImportSnapshot(account: renamed, fingerprints: [], earliest: nil,
                                      relatedAccounts: [], supersededHolds: [])
        snapshot.acceptedOverlap = []
        snapshot.accountSelection = preview
        snapshot.rememberAccount = true
        let owner = ImportBatch(id: UUID(), accountID: renamed.id, bankName: preview.key.bankName,
                                fileName: "Повтор.pdf", period: DateInterval(start: day, duration: 1), transactionCount: 1)
        let payment = FinanceTransaction(accountID: renamed.id, bookedAt: day, amount: Money(-1, currency: .byn),
                                         merchantRaw: "Чай", source: .imported, importBatchID: owner.id)
        try await imports.commitImport(batch: owner, accounts: [], transactions: [payment],
                                       links: [], supersededHolds: [], snapshot: snapshot)
        let (storedCode, hintCode) = try await database.writer.read { db in
            (try String.fetchOne(db, sql: "SELECT currencyCode FROM accounts"),
             try String.fetchOne(db, sql: "SELECT currencyCode FROM importAccountHints"))
        }
        #expect(storedCode == code && hintCode == "BYN")
        let remembered = try await imports.accountSelection(for: key())
        #expect(remembered.hint == .init(accountID: renamed.id, batchID: owner.id))
        let migrated = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: migrated) }
        try database.exportBackup(to: migrated)
        let restored = try AppDatabase.inMemory()
        try restored.restoreBackup(from: migrated)
        #expect(try Data(contentsOf: file) == input)
        let restoredImports = GRDBImportRepository(database: restored)
        #expect(try await restoredImports.accountSelection(for: key()) == remembered)
        let restoredAccounts = GRDBAccountRepository(database: restored)
        #expect(try await restoredAccounts.observeBalances().first { _ in true }?[renamed.id] == payment.amount)
        // Полная запись с тем же кодом не должна запустить очистку связи триггером v20.
        var changed = renamed
        changed.name = "Моя карта"
        try await restoredAccounts.save(changed)
        #expect(try await restoredImports.accountSelection(for: key()).hint == remembered.hint)
        try await restoredImports.rollback(owner.id)
        #expect(try await restoredImports.accountSelection(for: key()).hint == nil)
    }
}
