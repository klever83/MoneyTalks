import Darwin
import Foundation

extension AppDatabase {
    /// Только при сбое запуска, когда нет открытого пула и наблюдателей.
    public static func recoverOnDisk(from backup: URL) async throws -> AppDatabase {
        try Task.checkCancellation()
        return try recover(from: backup, in: databaseDirectory())
    }

    /// Отмену проверяем до обмена папок. После него обязательно открываем базу
    /// либо возвращаем исходный комплект файлов, даже если задача уже отменена.
    static func recover(
        from backup: URL,
        in folder: URL,
        reopen: (URL) throws -> AppDatabase = open(at:)
    ) throws -> AppDatabase {
        let files = FileManager.default
        let staging = folder.deletingLastPathComponent()
            .appendingPathComponent("recovery-\(UUID())", isDirectory: true)
        try prepareDirectory(staging)
        var holdsOriginal = false
        defer {
            // Если даже обратный обмен не удался, сохраним оригинал в соседней папке.
            if !holdsOriginal { try? files.removeItem(at: staging) }
        }

        let candidate = staging.appendingPathComponent(databaseName)
        let source = try validatedBackup(from: backup, at: candidate)
        try source.close()

        // Меняем сразу весь комплект SQLite. Не оставляем новую базу рядом со старым WAL
        // даже при прерывании приложения. Посторонние файлы удалять нельзя.
        let allowed = Set(["", "-wal", "-shm", "-journal"].map { databaseName + $0 })
        guard try Set(files.contentsOfDirectory(atPath: folder.path)).isSubset(of: allowed) else {
            throw CocoaError(.fileWriteUnknown)
        }
        func swap() throws {
            guard renamex_np(folder.path, staging.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        try Task.checkCancellation()
        try swap()
        holdsOriginal = true
        do {
            let database = try reopen(folder.appendingPathComponent(databaseName))
            holdsOriginal = false
            return database
        } catch {
            try swap()
            holdsOriginal = false
            throw error
        }
    }
}
