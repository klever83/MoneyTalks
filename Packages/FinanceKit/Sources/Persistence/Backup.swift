import Domain
import Foundation
import GRDB

extension AppDatabase {
    /// Проверка привязок и копирование читают один снимок, даже если параллельно идёт запись.
    /// При повреждении после запуска исключаем негодные подсказки во временной базе SQLite.
    /// До повторной проверки не открываем файл назначения и не меняем рабочую базу.
    func exportBackup(to url: URL) throws {
        func export(_ source: Database) throws {
            let destination = try DatabaseQueue(path: url.path)
            try destination.writeWithoutTransaction { try source.backup(to: $0) }
            try destination.close()
        }

        let snapshot: DatabaseQueue? = try writer.read { db in
            if try hasValidImportAccountHints(in: db) {
                try Self.validateAccounts(db, includingBalances: false)
                try export(db)
                return nil
            }
            // Пустой путь создаёт временную дисковую базу, которую SQLite удалит при закрытии.
            let temporary = try DatabaseQueue(path: "")
            try temporary.writeWithoutTransaction { try db.backup(to: $0) }
            return temporary
        }
        guard let snapshot else { return }
        defer { try? snapshot.close() }
        try snapshot.write { db in
            try discardInvalidImportAccountHints(in: db)
            try Self.validateRecords(db)
        }
        try snapshot.read(export)
    }

    /// SQLite заменяет данные одной транзакцией. К моменту её начала проверка уже завершена.
    /// После проверки ещё можно отменить замену. После начала транзакции ждём её итог.
    func restoreBackup(from url: URL) throws {
        try Task.checkCancellation()
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("restore-\(UUID())", isDirectory: true)
        try Self.prepareDirectory(folder)
        defer { try? files.removeItem(at: folder) }
        let source = try Self.validatedBackup(from: url, at: folder.appendingPathComponent(Self.databaseName))
        defer { try? source.close() }
        try Task.checkCancellation()
        try source.backup(to: writer)

        // Замена уже зафиксирована. Ошибка уведомления не должна сообщать о неудачном
        // восстановлении или мешать сбросу версии правил.
        try? writer.write { db in try db.notifyChanges(in: .fullDatabase) }
    }

    /// Проверяем только отдельный файл, без соседних журналов исходной базы.
    /// На обоих путях восстановления проверяем остатки всех действующих счетов.
    /// Повреждённые привязки во входной копии отклоняем до замены, не исправляя их.
    /// Если исправление пар удаляет операции, оно повторно проверяет затронутые
    /// счета в той же транзакции до передачи копии для замены рабочей базы.
    ///
    /// - Parameter destination: свободный путь во временной папке. Миграции могут
    ///   изменить этот файл, поэтому путь рабочей базы здесь недопустим.
    /// - Returns: открытая очередь проверенной копии. Закройте её до удаления папки.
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
                try validateRecords(db)
            }
            try source.write { db in try repairBrokenTransferPairs(in: db) }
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
        // GRDB при сравнении схем пропускает имена со своим префиксом.
        // В наших миграциях допустима только служебная таблица истории.
        let extras = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM sqlite_master
            WHERE (lower(name) GLOB 'grdb_*' OR lower(name) GLOB 'pragma_*')
                AND NOT (type = 'table' AND name = 'grdb_migrations')
            """)
        guard extras == 0 else { throw BackupError.notBackup }

        // В схеме MoneyTalks все BLOB — UUID, включая ссылки, которых нет
        // в Codable-записи. Проверяем до чтения строк миграциями старых баз.
        let tables = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
        for table in tables {
            let ids = try db.columns(in: table).filter { $0.type.uppercased() == "BLOB" }
            guard !ids.isEmpty else { continue }
            let invalid: String = ids.map { column -> String in
                let field = column.name.quotedDatabaseIdentifier
                return "(\(field) IS NOT NULL AND (typeof(\(field)) != 'blob' OR length(\(field)) != 16))"
            }.joined(separator: " OR ")
            let query: String = "SELECT 1 FROM \(table.quotedDatabaseIdentifier) WHERE \(invalid) LIMIT 1"
            guard try Int.fetchOne(db, sql: query) == nil else { throw BackupError.notBackup }
        }
    }

    /// Проверяем тип счёта до подстановки текущего типа из доменной модели.
    /// При экспорте проверка нужна даже после удаления подсказки при запуске.
    /// Перед заменой базы дополнительно сверяем остаток каждого действующего счёта.
    private static func validateAccounts(_ db: Database, includingBalances: Bool) throws {
        let accounts = try AccountRecord.fetchCursor(db)
        while let account = try accounts.next() {
            guard Account.Kind(rawValue: account.kind) != nil, account.hasValidAmounts else {
                throw BackupError.notBackup
            }
            if includingBalances, account.deletedAt == nil { _ = try account.currentBalance(in: db) }
        }
    }

    /// Проверяем записи по одной до замены базы. В исходной сумме покупки
    /// поддерживаем и валюты с нулём, тремя и четырьмя знаками.
    private static func validateRecords(_ db: Database) throws {
        func decode<T: FetchableRecord & TableRecord>(_ type: T.Type) throws {
            let cursor = try T.fetchCursor(db)
            while try cursor.next() != nil {}
        }
        try validateAccounts(db, includingBalances: true)
        try decode(CategoryRecord.self)
        let transactions = try TransactionRecord.fetchCursor(db)
        while let payment = try transactions.next() {
            guard payment.hasValidAmounts else { throw BackupError.notBackup }
        }
        try decode(CategoryRuleRecord.self)
        let batches = try ImportBatchRecord.fetchCursor(db)
        while let batch = try batches.next() {
            guard batch.hasValidAmounts else { throw BackupError.notBackup }
        }
        struct Rate: Decodable, FetchableRecord, TableRecord {
            static let databaseTableName = "exchangeRates"
            let currencyCode: String
            let day: String
            let bynRate: String
        }
        try decode(Rate.self)

        guard try hasValidImportAccountHints(in: db) else { throw BackupError.notBackup }
    }
}

/// Резервные копии базы приложения.
public struct GRDBBackupService: BackupService {
    /// Подтверждение замены закрывает запись во всех репозиториях приложения.
    public var session: DatabaseSession { database.session }

    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    /// Готовит согласованную копию без повреждённых подсказок вне главного актора.
    public func exportBackup(to url: URL) async throws {
        let database = database
        try await Task.detached(priority: .userInitiated) { try database.exportBackup(to: url) }.value
    }

    /// Проверка идёт вне главного актора с отменой вызывающей задачи.
    public func restoreBackup(from url: URL) async throws {
        try database.restoreBackup(from: url)
    }
}
