import Domain
import Foundation
import GRDB

extension AppDatabase {
    /// Снимок базы в файл через backup API SQLite: согласован, даже если идёт запись.
    func exportBackup(to url: URL) throws {
        let destination = try DatabaseQueue(path: url.path)
        try writer.backup(to: destination)
        try destination.close()
    }

    /// SQLite заменяет данные одной транзакцией. К моменту её начала проверка уже завершена.
    func restoreBackup(from url: URL) throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("restore-\(UUID())", isDirectory: true)
        try Self.prepareDirectory(folder)
        defer { try? files.removeItem(at: folder) }
        let source = try Self.validatedBackup(from: url, at: folder.appendingPathComponent(Self.databaseName))
        defer { try? source.close() }
        try source.backup(to: writer)

        // Замена уже зафиксирована. Ошибка уведомления не должна сообщать о неудачном
        // восстановлении или мешать сбросу версии правил.
        try? writer.write { db in try db.notifyChanges(in: .fullDatabase) }
    }

    /// Проверяем только отдельный файл, без соседних журналов исходной базы.
    /// Оба пути восстановления используют одни и те же проверки.
    static func validatedBackup(from url: URL, at destination: URL) throws -> DatabaseQueue {
        let files = FileManager.default
        guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw BackupError.notBackup
        }
        try files.copyItem(at: url, to: destination)
        #if os(iOS)
        try files.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: destination.path
        )
        #endif

        do {
            let source = try DatabaseQueue(path: destination.path)
            var migrator = Self.migrator
            migrator.eraseDatabaseOnSchemaChange = false
            try source.read { db in
                guard try db.tableExists("grdb_migrations") else { throw BackupError.notBackup }
                if try migrator.hasBeenSuperseded(db) { throw BackupError.newerVersion }
                let applied = try migrator.appliedMigrations(db)
                guard !applied.isEmpty, applied == (try migrator.completedMigrations(db)) else {
                    throw BackupError.notBackup
                }
                // Миграции старых версий читают строки, полагаясь на схему своей версии.
                if applied.count < migrator.migrations.count {
                    try validateContents(db, migrator: migrator)
                }
            }
            try migrator.migrate(source)
            try source.read { db in
                guard try migrator.hasCompletedMigrations(db) else { throw BackupError.notBackup }
                try validateContents(db, migrator: migrator)
            }
            return source
        } catch let error as BackupError {
            throw error
        } catch let error as DatabaseError where [.SQLITE_FULL, .SQLITE_IOERR, .SQLITE_CANTOPEN].contains(error.resultCode) {
            throw error
        } catch {
            throw BackupError.notBackup
        }
    }

    private static func validateContents(_ db: Database, migrator: DatabaseMigrator) throws {
        // GRDB собирает эталон из тех же миграций и сравнивает таблицы, колонки,
        // индексы, представления и триггеры. Одного grdb_migrations недостаточно.
        guard try !migrator.hasSchemaChanges(db),
              try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"] else {
            throw BackupError.notBackup
        }
        try db.checkForeignKeys()
    }
}

/// Резервные копии базы приложения.
public struct GRDBBackupService: BackupService {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func exportBackup(to url: URL) async throws {
        let database = database
        try await Task.detached(priority: .userInitiated) { try database.exportBackup(to: url) }.value
    }

    public func restoreBackup(from url: URL) async throws {
        let database = database
        try await Task.detached(priority: .userInitiated) { try database.restoreBackup(from: url) }.value
    }
}
