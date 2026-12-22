import Domain
import Foundation
import GRDB

/// Точка входа в SQLite-базу приложения: открывает файл и прогоняет миграции.
public final class AppDatabase: Sendable {
    let writer: any DatabaseWriter

    /// Все репозитории одного запуска вкладок делят право записи в эту базу.
    package let session = DatabaseSession()

    /// После подтверждённой замены используем тот же открытый пул с новым допуском.
    /// Старые репозитории навсегда связаны со своим завершённым сеансом.
    package func afterRestore() -> AppDatabase {
        AppDatabase(restored: writer)
    }

    private init(restored writer: any DatabaseWriter) {
        self.writer = writer
    }

    /// На главном акторе только выдаём и возвращаем допуск. Саму транзакцию
    /// выполняет асинхронная очередь GRDB. Пока она идёт, замена недоступна.
    @MainActor
    func write<T: Sendable>(_ updates: @Sendable (Database) throws -> T) async throws -> T {
        guard session.beginWrite() else { throw CancellationError() }
        defer { session.endWrite() }
        return try await writer.write(updates)
    }

    /// После миграций исправляет старые связи переводов и удаляет непригодные
    /// подсказки счёта в одной транзакции. История импорта остаётся доступной.
    /// Если удаление зависимой стороны выводит остаток за допустимые пределы,
    /// исправление откатывается, а открытие завершается ошибкой `MoneyError.outOfRange`.
    public init(_ writer: any DatabaseWriter) throws {
        self.writer = writer
        let migrator = Self.migrator
        try migrator.migrate(writer)
        try writer.write { db in
            guard try !migrator.hasBeenSuperseded(db) else { return }
            try repairBrokenTransferPairs(in: db)
            try discardInvalidImportAccountHints(in: db)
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

    /// Проверяет историю в одном снимке, независимо от выбранного месяца и видимости счетов.
    /// Учитываем удалённые строки и правки системных категорий. Служебные даты,
    /// порядок добавления при миграции и кэш курсов не являются пользовательскими данными.
    package func observeUserHistory() -> AsyncThrowingStream<Bool, any Error> {
        let defaults = Dictionary(uniqueKeysWithValues: SystemCategories.all.map { ($0.id.rawValue, $0) })
        return stream(ValueObservation.tracking { db in
            guard let hasHistory = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM accounts)
                    OR EXISTS(SELECT 1 FROM transactions)
                    OR EXISTS(SELECT 1 FROM importBatches)
                    OR EXISTS(SELECT 1 FROM categoryRules)
                """) else { throw CocoaError(.fileReadCorruptFile) }
            if hasHistory { return true }

            // Сравниваем с тем же справочником, из которого миграции создают категории.
            // Чтение останавливается на первой пользовательской категории или правке.
            let categories = try CategoryRecord.fetchCursor(db)
            while let row = try categories.next() {
                guard let original = defaults[row.id], row.systemKey == original.systemKey,
                      row.deletedAt == nil, !row.isHidden, row.parentID == original.parentID?.rawValue,
                      row.colorHex == original.colorHex, row.systemImage == original.systemImage
                else { return true }
            }
            return false
        })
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
