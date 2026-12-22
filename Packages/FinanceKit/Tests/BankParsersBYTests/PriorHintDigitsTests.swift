import BankParsersBY
import Categorization
import Domain
@testable import FeatureImport
import Foundation
import GRDB
@testable import Persistence
import StatementImport
import Testing

@MainActor
@Suite("Приорбанк — повреждение исходной подсказки в v20")
final class PriorHintDigitsTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PriorHint-\(UUID())")

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Разные даты и содержимое исключают совпадение хеша, пересечение периодов и дубли.
    private func statement(_ digits: String, day: Int) throws -> URL {
        let date = String(format: "%02d.10.2026", day)
        var pdf = PDFFixture()
        pdf.text("Выписка по контракту Период выписки \(date) - \(date)", x: 56, y: 76)
        pdf.text("Карта: ........\(digits)", x: 56, y: 99)
        pdf.text("Валюта счета: BYN Начальный баланс: 100.00", x: 56, y: 157)
        pdf.text("Дата транзакции", x: 64, y: 210)
        pdf.text("Обороты", x: 700, y: 210)
        pdf.text("\(date) 11:24:37", x: 56, y: 240)
        pdf.text("TEST \(day)", x: 154, y: 240)
        pdf.text("-1.20", x: 487, y: 240, .right)
        pdf.text("BYN", x: 515, y: 240)
        pdf.text(date, x: 572, y: 240)
        pdf.text("0.00", x: 653, y: 240, .right)
        pdf.text("-1.20", x: 735, y: 240, .right)
        pdf.text("Всего в данной валюте Зачислено Списано Комиссия/Money-back Конечный баланс", x: 56, y: 490)
        pdf.text("0.00 1.20 0.00 98.80", x: 56, y: 503)
        pdf.text("prior.by", x: 56, y: 525)
        let file = folder.appendingPathComponent("synthetic-\(digits)-\(day).pdf")
        try pdf.data().write(to: file)
        return file
    }

    /// Используем реальный парсер и дожидаемся проверки партий перед подтверждением.
    private func preview(_ file: URL, in db: AppDatabase) async throws -> ImportModel {
        let model = ImportModel(
            registry: ParserRegistry(parsers: [PriorbankParser()]),
            accounts: GRDBAccountRepository(database: db), transactions: GRDBTransactionRepository(database: db),
            imports: GRDBImportRepository(database: db), categories: GRDBCategoryRepository(database: db),
            categorizer: RuleBasedTransactionCategorizer(repository: GRDBCategoryRuleRepository(database: db))
        )
        let task = Task { await model.observeBatches() }
        defer { task.cancel() }
        await model.open(file, source: .openIn)
        try #require(model.phase == .preview)
        let plan = try #require(model.plan)
        try #require(plan.statement.warnings.isEmpty && plan.newTransactions.count == 1)
        try #require(model.alreadyImported == nil)
        model.didPresent(plan.batchID, visible: true)
        await model.checkAccountSelection(for: plan.batchID)
        if model.target != .choose {
            let deadline = ContinuousClock.now + .seconds(5)
            while model.overlapBlocksImport && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(model.canConfirm)
        }
        task.cancel()
        await task.value
        return model
    }

    /// Явное согласие даём только после выбора получателя.
    private func remember(_ model: ImportModel, on account: Account.ID) async throws -> UUID {
        let batch = try #require(model.plan?.batchID)
        try #require(model.canRememberAccount && !model.rememberAccount && model.canConfirm)
        model.setRememberAccount(true, for: account, batchID: batch)
        try #require(model.rememberAccount)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        return batch
    }

    /// Первый импорт и согласие проходят через обычное превью, включая создание счёта.
    private func seed(_ db: AppDatabase) async throws -> (Account.ID, UUID) {
        let model = try await preview(statement("0042", day: 1), in: db)
        let account = try #require(model.plan?.account)
        try #require(model.target == .new && account.maskedNumber == "•• 0042")
        let batch = try await remember(model, on: account.id)
        return (account.id, batch)
    }

    /// Повреждаем только четыре цифры. Схема, внешние ключи и целостность SQLite остаются в порядке.
    private func damage(_ db: AppDatabase, batchID: UUID) async throws {
        try await db.writer.write { db in
            try #require(try AppDatabase.migrator.completedMigrations(db).last == "v20-import-account-hints")
            try db.execute(sql: """
                UPDATE importAccountHints SET digits = '7777'
                WHERE digits = '0042' AND batchID = ? AND source = 'card' AND currencyCode = 'BYN'
                """, arguments: [batchID])
            try #require(db.changesCount == 1)
            try db.checkForeignKeys()
            try #require(try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"])
        }
    }

    @Test("Подмена 0042 на 7777 не выбирает чужой счёт при запуске, отмене и повторном открытии")
    func corruptedOriginal() async throws {
        let path = folder.appendingPathComponent(AppDatabase.databaseName)
        let db = try AppDatabase.open(at: path)
        let (original, owner) = try await seed(db)
        let next = try statement("7777", day: 2)
        let before = try await preview(next, in: db)
        try #require(before.target == .new && before.suggestedAccount == nil)
        try await damage(db, batchID: owner)
        try db.writer.close()

        let live = try AppDatabase.open(at: path)
        #expect(try await live.observeUserHistory().first { @Sendable _ in true } == true)
        let cancelled = try await preview(next, in: live)
        #expect(cancelled.target == .new && cancelled.suggestedAccount == nil)
        let batch = try #require(cancelled.plan?.batchID)
        await cancelled.setTarget(.existing(original))
        cancelled.setRememberAccount(true, for: original, batchID: batch)
        #expect(cancelled.rememberAccount)
        cancelled.reset()
        #expect(!cancelled.rememberAccount)
        try live.writer.close()

        let reopened = try AppDatabase.open(at: path)
        defer { try? reopened.writer.close() }
        let transactions = GRDBTransactionRepository(database: reopened)
        #expect(try await transactions.transactions(TransactionQuery()).map(\.accountID) == [original])
        let current = try await preview(next, in: reopened)
        #expect(current.suggestedAccount == nil && current.previousFileAccount == nil)
        #expect(current.target == .new && !current.rememberAccount)
        let recipient = try #require(current.plan?.account)
        #expect(recipient.maskedNumber == "•• 7777" && recipient.id != original)
        await current.confirm()
        try #require(current.phase == .done(imported: 1))
        let rows = try await transactions.transactions(TransactionQuery())
        #expect(rows.count == 2 && rows.filter { $0.accountID == original }.count == 1)
        #expect(rows.first { $0.importBatchID != owner }?.accountID == recipient.id)
        let imports = GRDBImportRepository(database: reopened)
        let key = try #require(current.accountSelection?.key)
        #expect(try await imports.accountSelection(for: key).hint == nil)
        try await imports.rollback(try #require(current.plan?.batchID))
        #expect(try await transactions.transactions(TransactionQuery()).map(\.accountID) == [original])
        let retry = try await preview(next, in: reopened)
        // Откат не удаляет сам счёт. Совпадение последних цифр не заменяет согласие.
        #expect(retry.target == .choose && retry.suggestedAccount == nil && !retry.canConfirm)
    }

    @Test("Повреждённая исходная маска не скрывает действующую связь другой карты до перезапуска")
    func validHintAlongsideDamagedOriginal() async throws {
        let db = try AppDatabase.inMemory()
        let (original, owner) = try await seed(db)
        let other = try await preview(statement("7777", day: 2), in: db)
        await other.setTarget(.existing(original))
        let consent = try await remember(other, on: original)
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE importAccountHints SET currencyCode = 'bYn' WHERE batchID = ?",
                           arguments: [consent])
            try #require(db.changesCount == 1)
        }
        try await damage(db, batchID: owner)

        let next = try await preview(statement("7777", day: 3), in: db)
        #expect(next.target == .existing(original) && next.suggestedAccount?.maskedNumber == "•• 0042")
        #expect(next.accountSelection?.hint?.batchID == consent && !next.rememberAccount)
        await next.confirm()
        try #require(next.phase == .done(imported: 1))
        let imports = GRDBImportRepository(database: db)
        let key = try #require(next.accountSelection?.key)
        #expect(try await imports.accountSelection(for: key).hint?.batchID == consent)
        // Чтение и импорт без нового согласия не удаляют и не переписывают ни одну привязку.
        let owners = try await db.writer.read { try UUID.fetchSet($0, sql: "SELECT batchID FROM importAccountHints") }
        #expect(owners == [owner, consent])
    }

    @Test("Новое согласие после повреждения заменяет только неверную связь. Старое превью отклоняется",
          arguments: ["BYN", "bYn"])
    func consentAfterDamage(code: String) async throws {
        let db = try AppDatabase.inMemory()
        let (original, owner) = try await seed(db)
        let stale = try await preview(statement("0042", day: 2), in: db)
        try #require(stale.accountSelection?.hint?.batchID == owner)
        try await damage(db, batchID: owner)
        try await db.writer.write { db in
            try db.execute(sql: "UPDATE importAccountHints SET currencyCode = ?", arguments: [code])
        }
        await stale.confirm()
        guard case .failed = stale.phase else {
            Issue.record("Подтверждение устаревшего превью должно быть отклонено")
            return
        }
        let current = try await preview(statement("7777", day: 3), in: db)
        try #require(current.target == .new && current.suggestedAccount == nil)
        await current.setTarget(.existing(original))
        let replacement = try await remember(current, on: original)
        let next = try await preview(statement("7777", day: 4), in: db)
        #expect(next.suggestedAccount?.id == original && next.accountSelection?.hint?.batchID == replacement)
        let imports = GRDBImportRepository(database: db)
        try await imports.rollback(replacement)
        let remaining = try await GRDBTransactionRepository(database: db).transactions(TransactionQuery())
        #expect(remaining.map(\.importBatchID) == [owner])
        #expect(try await db.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM importAccountHints") } == 0)
    }

    /// Сравниваем и историю, и выбор следующей выписки. Прежняя партия остаётся
    /// источником маски, но сама по себе не даёт согласия на запоминание.
    @Test("Экспорт до и после перезапуска сохраняет операции и явную привязку другой карты",
          arguments: [false, true])
    func recoverableExport(reopen: Bool) async throws {
        let path = folder.appendingPathComponent(AppDatabase.databaseName)
        let db = try AppDatabase.open(at: path)
        let (original, owner) = try await seed(db)
        let other = try await preview(statement("0099", day: 2), in: db)
        await other.setTarget(.existing(original))
        let consent = try await remember(other, on: original)
        let expected = try await GRDBTransactionRepository(database: db).transactions(TransactionQuery())
        let batches = try await GRDBImportRepository(database: db).observeBatches().first { @Sendable _ in true }
        try #require(expected.count == 2 && batches?.count == 2)
        try await damage(db, batchID: owner)

        if reopen { try db.writer.close() }
        let live = try reopen ? AppDatabase.open(at: path) : db
        defer { try? live.writer.close() }
        let file = folder.appendingPathComponent("export.sqlite")
        try await GRDBBackupService(database: live).exportBackup(to: file)
        let bytes = try Data(contentsOf: file)
        // При запуске привязку удаляем из рабочей базы, при экспорте только из снимка.
        let valid = try await live.writer.read { try hasValidImportAccountHints(in: $0) }
        #expect(valid == reopen)

        let restored = try AppDatabase.inMemory()
        try await GRDBBackupService(database: restored).restoreBackup(from: file)
        #expect(try Data(contentsOf: file) == bytes)
        let directory = folder.appendingPathComponent("Recovery")
        try AppDatabase.prepareDirectory(directory)
        try Data("Сбой".utf8).write(to: directory.appendingPathComponent(AppDatabase.databaseName))
        let recovered = try AppDatabase.recover(from: file, in: directory)
        defer { try? recovered.writer.close() }
        #expect(try Data(contentsOf: file) == bytes)

        for database in [live, restored, recovered] {
            let imports = GRDBImportRepository(database: database)
            let history = try await imports.observeBatches().first { @Sendable _ in true }
            #expect(history == batches)
            #expect(try await GRDBTransactionRepository(database: database).transactions(TransactionQuery()) == expected)
            let wrong = try await preview(statement("7777", day: 3), in: database)
            #expect(wrong.target == .new && wrong.suggestedAccount == nil)
            let first = try await preview(statement("0042", day: 4), in: database)
            #expect(first.suggestedAccount == nil && first.accountSelection?.originals == [original])
            let manual = try await preview(statement("0099", day: 5), in: database)
            #expect(manual.target == .existing(original) && manual.suggestedAccount?.maskedNumber == "•• 0042")
            #expect(manual.accountSelection?.hint?.batchID == consent)
        }
    }
}
