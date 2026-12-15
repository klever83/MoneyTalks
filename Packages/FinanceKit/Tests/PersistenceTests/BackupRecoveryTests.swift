import Domain
import Foundation
import GRDB
@testable import Persistence
import Testing

extension BackupTests {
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
