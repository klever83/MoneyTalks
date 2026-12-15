import Domain
import Foundation
import GRDB
@testable import Persistence
import Testing

extension BackupTests {
    /// В старой базе одна сторона ручного перевода удалена с сохранением ID пары.
    /// На втором счёте перевод и самостоятельная операция пока уравновешивают друг друга.
    private func writeBrokenTransfer(to file: URL, opening: Int64) async throws -> Account.ID {
        let source = try AppDatabase.inMemory()
        let accounts = GRDBAccountRepository(database: source)
        let first = Account(name: "Первый", kind: .card, currency: .byn)
        let second = Account(name: "Второй", kind: .card, currency: .byn,
                             openingBalance: Money(minorUnits: opening, currency: .byn))
        try await accounts.save(first)
        try await accounts.save(second)
        let pair = UUID()
        let unit: Int64 = opening > 0 ? 1 : -1
        try await GRDBTransactionRepository(database: source).save([
            FinanceTransaction(accountID: first.id, bookedAt: .now, amount: Money(minorUnits: unit, currency: .byn),
                               merchantRaw: "Перевод", kind: .transfer, transferPairID: pair, source: .manual, deletedAt: .now),
            FinanceTransaction(accountID: second.id, bookedAt: .now, amount: Money(minorUnits: -unit, currency: .byn),
                               merchantRaw: "Перевод", kind: .transfer, transferPairID: pair, source: .manual),
            FinanceTransaction(accountID: second.id, bookedAt: .now, amount: Money(minorUnits: unit, currency: .byn),
                               merchantRaw: "Отдельная операция", source: .manual),
        ])
        let balances = try await accounts.observeBalances().first { _ in true }
        try #require(balances?[second.id] == second.openingBalance)
        try source.exportBackup(to: file)
        return second.id
    }

    @Test("Переполнение после исправления пары не заменяет открытую базу и не меняет копию",
          arguments: [Int64.max, -Int64.max])
    func rejectOverflowAfterPairRepair(opening: Int64) async throws {
        let file = folder.appendingPathComponent("legacy.sqlite")
        _ = try await writeBrokenTransfer(to: file, opening: opening)
        let original = try Data(contentsOf: file)
        let url = folder.appendingPathComponent("live.sqlite")
        let (target, card) = try await seeded(AppDatabase.open(at: url))
        let transactions = GRDBTransactionRepository(database: target)
        let before = try await transactions.transactions(TransactionQuery())

        await #expect(throws: BackupError.notBackup) {
            try await GRDBBackupService(database: target).restoreBackup(from: file)
        }
        #expect(try Data(contentsOf: file) == original)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        try target.writer.close()
        let reopened = try AppDatabase.open(at: url)
        let balances = try await GRDBAccountRepository(database: reopened).observeBalances().first { _ in true }
        #expect(balances == [card.id: Money(minorUnits: -500, currency: .byn)])
        try reopened.writer.close()
    }

    @Test("Сбой исправления пары при запуске откатывает изменения, восстановление проверяет копию до замены")
    func launchAfterPairRepairOverflow() async throws {
        let live = folder.appendingPathComponent("Database", isDirectory: true)
        try AppDatabase.prepareDirectory(live)
        let url = live.appendingPathComponent(AppDatabase.databaseName)
        _ = try await writeBrokenTransfer(to: url, opening: .max)
        #expect(throws: MoneyError.outOfRange) { try AppDatabase.open(at: url) }

        let queue = try DatabaseQueue(path: url.path)
        let pair = try await queue.read { db in
            try TransactionRecord.filter(Column("transferPairID") != nil).fetchAll(db)
        }
        try queue.close()
        #expect(pair.count == 2 && Set(pair.compactMap(\.transferPairID)).count == 1)
        #expect(pair.filter { $0.deletedAt == nil }.map(\.amountMinor) == [-1])
        let original = try Data(contentsOf: url)
        let invalid = folder.appendingPathComponent("invalid.sqlite")
        _ = try await writeBrokenTransfer(to: invalid, opening: -Int64.max)
        #expect(throws: BackupError.notBackup) {
            try AppDatabase.recover(from: invalid, in: live) { candidate in
                Issue.record("Недопустимая копия заменяет рабочую базу до проверки остатка")
                return try AppDatabase.open(at: candidate)
            }
        }
        #expect(try Data(contentsOf: url) == original)

        // При допустимом итоге старую пару можно исправить и открыть базу после ошибки.
        let valid = folder.appendingPathComponent("valid.sqlite")
        let accountID = try await writeBrokenTransfer(to: valid, opening: Int64.max - 1)
        let restored = try AppDatabase.recover(from: valid, in: live)
        let balances = try await GRDBAccountRepository(database: restored).observeBalances().first { _ in true }
        #expect(balances?[accountID]?.minorUnits == Int64.max)
        let rows = try await GRDBTransactionRepository(database: restored).transactions(TransactionQuery())
        #expect(rows.map(\.merchantRaw) == ["Отдельная операция"])
        try restored.writer.close()
    }

    @Test("Запуск не стирает базу с потерянной таблицей, исправная копия открывается даже вместо не-SQLite")
    func launchRecovery() async throws {
        let live = folder.appendingPathComponent("Database", isDirectory: true)
        try AppDatabase.prepareDirectory(live)
        let url = live.appendingPathComponent(AppDatabase.databaseName)
        let (source, account) = try await seeded()
        let file = folder.appendingPathComponent("copy.sqlite")
        try source.exportBackup(to: file)
        try source.exportBackup(to: url)
        let queue = try DatabaseQueue(path: url.path)
        try await queue.write { try $0.execute(sql: "DROP TABLE exchangeRates") }
        try queue.close()
        #expect(throws: (any Error).self) { try AppDatabase.open(at: url) }

        let broken = Data("Повреждённая база".utf8)
        try broken.write(to: url)
        #expect(throws: (any Error).self) { try AppDatabase.open(at: url) }
        let invalid = folder.appendingPathComponent("invalid.sqlite")
        try Data("Не копия".utf8).write(to: invalid)
        #expect(throws: BackupError.notBackup) { try AppDatabase.recover(from: invalid, in: live) }
        #expect(try Data(contentsOf: url) == broken)

        // Даже после проверки исправного кандидата отмена до обмена сохраняет исходный файл.
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try AppDatabase.recover(from: file, in: live)
        }
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        #expect(try Data(contentsOf: url) == broken)

        let restored = try AppDatabase.recover(from: file, in: live)
        let transactions = try await GRDBTransactionRepository(database: restored).transactions(TransactionQuery())
        #expect(transactions.map(\.accountID) == [account.id])
        try restored.writer.close()
        let reopened = try AppDatabase.open(at: url)
        #expect(try await GRDBTransactionRepository(database: reopened).transactions(TransactionQuery()).count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == [
            "Database", "copy.sqlite", "invalid.sqlite",
        ])
    }

    @Test("При ошибке открытия после замены возвращаются исходная база и её журналы")
    func rollbackOnReopenFailure() throws {
        struct OpeningFailed: Error {}
        let live = folder.appendingPathComponent("Database", isDirectory: true)
        try AppDatabase.prepareDirectory(live)
        let url = live.appendingPathComponent(AppDatabase.databaseName)
        let suffixes = ["", "-wal", "-shm", "-journal"]
        for suffix in suffixes {
            try Data("Исходный файл \(suffix)".utf8).write(to: URL(fileURLWithPath: url.path + suffix))
        }
        let file = folder.appendingPathComponent("copy.sqlite")
        try AppDatabase.inMemory().exportBackup(to: file)
        #expect(throws: OpeningFailed.self) {
            try AppDatabase.recover(from: file, in: live) { candidate in
                #expect(try Data(contentsOf: candidate) == Data(contentsOf: file))
                #expect(!FileManager.default.fileExists(atPath: candidate.path + "-wal"))
                throw OpeningFailed()
            }
        }
        for suffix in suffixes {
            #expect(try Data(contentsOf: URL(fileURLWithPath: url.path + suffix)) == Data("Исходный файл \(suffix)".utf8))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["Database", "copy.sqlite"])
    }
}
