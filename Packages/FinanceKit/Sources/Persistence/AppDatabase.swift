import Foundation
import GRDB

/// Точка входа в SQLite-базу приложения: открывает файл и прогоняет миграции.
public final class AppDatabase: Sendable {
    let writer: any DatabaseWriter

    /// После миграций исправляет старые связи переводов в отдельной транзакции.
    /// Если удаление зависимой стороны выводит остаток за допустимые пределы,
    /// исправление откатывается, а открытие завершается ошибкой `MoneyError.outOfRange`.
    public init(_ writer: any DatabaseWriter) throws {
        self.writer = writer
        let migrator = Self.migrator
        try migrator.migrate(writer)
        try writer.write { db in
            guard try !migrator.hasBeenSuperseded(db) else { return }
            try repairBrokenTransferPairs(in: db)
        }
    }

    public static let databaseName = "moneytalks.sqlite"

    /// База в Application Support. На iOS файл защищён до первой разблокировки устройства.
    public static func onDisk(fileName: String = databaseName) throws -> AppDatabase {
        try open(at: databaseDirectory().appendingPathComponent(fileName))
    }

    static func databaseDirectory() throws -> URL {
        let fileManager = FileManager.default
        let folder = try fileManager
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Database", isDirectory: true)
        try prepareDirectory(folder)
        return folder
    }

    static func prepareDirectory(_ folder: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        #if os(iOS)
        try fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: folder.path
        )
        #endif
    }

    static func open(at url: URL) throws -> AppDatabase {
        let pool = try DatabasePool(path: url.path)
        do {
            // Если журнал миграций цел, а таблицы потеряны, обычная миграция пропустит
            // повреждение. В симуляторе она даже может стереть базу до экрана восстановления.
            try pool.read { db in
                guard try !migrator.hasSchemaChanges(db) else { throw CocoaError(.fileReadCorruptFile) }
            }
            return try AppDatabase(pool)
        } catch {
            try? pool.close()
            throw error
        }
    }

    /// База в памяти для тестов и SwiftUI-превью.
    public static func inMemory() throws -> AppDatabase {
        try AppDatabase(DatabaseQueue())
    }

    /// Оборачивает `ValueObservation` в `AsyncThrowingStream`, чтобы наружу не торчали типы GRDB.
    func stream<Reducer: ValueReducer>(
        _ observation: ValueObservation<Reducer>
    ) -> AsyncThrowingStream<Reducer.Value, any Error> where Reducer.Value: Sendable {
        let writer = self.writer
        return AsyncThrowingStream { continuation in
            let cancellable = observation.start(
                in: writer,
                scheduling: .async(onQueue: .main),
                onError: { continuation.finish(throwing: $0) },
                onChange: { continuation.yield($0) }
            )
            continuation.onTermination = { _ in cancellable.cancel() }
        }
    }
}
