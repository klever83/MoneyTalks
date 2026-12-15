import DesignSystem
import Domain
@testable import FeatureSettings
import Foundation
import Testing

@MainActor
@Suite("Резервная копия: модель экрана")
struct BackupModelTests {
    actor FakeBackup: BackupService {
        let session = DatabaseSession()
        var exported: URL?
        var restored: [URL] = []
        let error: BackupError?

        private let validate: @Sendable () async throws -> Void

        init(error: BackupError? = nil, validate: @escaping @Sendable () async throws -> Void = {}) {
            self.error = error
            self.validate = validate
        }

        func exportBackup(to url: URL) async throws {
            exported = url
            try Data("Копия".utf8).write(to: url)
            if let error { throw error }
        }

        func restoreBackup(from url: URL) async throws {
            try await validate()
            restored.append(url)
            if let error { throw error }
        }
    }

    let defaults = UserDefaults(suiteName: "BackupModelTests-\(UUID())")!
    let url = URL(fileURLWithPath: "/tmp/copy.sqlite")

    func settings(_ service: FakeBackup) -> BackupModel {
        BackupModel(mode: .settings(service), lock: AppLock(defaults: defaults), defaults: defaults)
    }

    @Test("Закрытие диалога до старта задачи не теряет URL. Настройки остаются, версия правил сбрасывается")
    func confirmedURL() async throws {
        defaults.set(2, forKey: SettingsKey.categorizedWithRulesVersion)
        defaults.set("EUR", forKey: SettingsKey.baseCurrencyCode)
        let service = FakeBackup()
        let model = settings(service)
        model.finishImport(.success([url]))
        let selected = try #require(model.pendingRestore)
        let confirmation = Task { await model.restore(from: selected) }
        model.pendingRestore = nil
        await confirmation.value
        #expect(await service.restored == [url])
        #expect(defaults.object(forKey: SettingsKey.categorizedWithRulesVersion) == nil)
        #expect(defaults.string(forKey: SettingsKey.baseCurrencyCode) == "EUR")
        #expect(!model.isWorking)
    }

    @Test("Повреждённая и более новая копии дают разные сообщения и не сбрасывают версию правил")
    func failedRestore() async {
        defaults.set(2, forKey: SettingsKey.categorizedWithRulesVersion)
        let invalid = settings(FakeBackup(error: .notBackup))
        let newer = settings(FakeBackup(error: .newerVersion))
        await invalid.restore(from: url)
        await newer.restore(from: url)
        #expect(invalid.message != nil && newer.message != nil && invalid.message != newer.message)
        #expect(defaults.integer(forKey: SettingsKey.categorizedWithRulesVersion) == 2)
        #expect(!invalid.isWorking && !newer.isWorking)
    }

    @Test("Отмена и ошибка выбора убирают старый URL и не запускают восстановление")
    func cancelledImport() async {
        let service = FakeBackup()
        let model = settings(service)
        model.finishImport(.success([url]))
        model.finishImport(nil)
        #expect(model.pendingRestore == nil && model.message == nil)
        model.finishImport(.success([url]))
        model.finishImport(.failure(CocoaError(.userCancelled)))
        #expect(model.pendingRestore == nil && model.message == nil)
        model.finishImport(.success([url]))
        model.finishImport(.failure(CocoaError(.fileReadNoPermission)))
        #expect(model.pendingRestore == nil && model.message != nil)
        #expect(await service.restored.isEmpty)
    }

    @Test("Только подтверждённое восстановление приостанавливает первый запуск", arguments: [false, true])
    func restoreEvents(fails: Bool) async {
        var events: [RestoreEvent] = []
        let service = FakeBackup(error: fails ? .notBackup : nil)
        let model = BackupModel(
            mode: .settings(service), lock: AppLock(defaults: defaults), defaults: defaults,
            onRestore: { events.append($0) }
        )
        model.finishImport(.success([url]))
        model.finishImport(nil)
        #expect(events.isEmpty)
        await model.restore(from: url)
        #expect(events == [.started, fails ? .failed : .succeeded])
    }

    @Test("Отмена ждёт решения службы и не выдаёт отказ за уже зафиксированную замену",
          arguments: [false, true])
    func cancelDuringValidation(committed: Bool) async throws {
        defaults.set(2, forKey: SettingsKey.categorizedWithRulesVersion)
        let (started, signal) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let service = FakeBackup {
            await withCheckedContinuation { signal.yield($0) }
            if !committed { try Task.checkCancellation() }
        }
        var events: [RestoreEvent] = []
        let model = BackupModel(
            mode: .settings(service), lock: AppLock(defaults: defaults), defaults: defaults,
            onRestore: { events.append($0) }
        )
        let task = Task {
            defer { signal.finish() }
            await model.restore(from: url)
        }
        var iterator = started.makeAsyncIterator()
        let resume = try #require(await iterator.next())
        task.cancel()
        #expect(!service.session.canWrite && !model.canStart && events == [.started])
        resume.resume()
        await task.value
        #expect(events == [.started, committed ? .succeeded : .failed])
        #expect(service.session.canWrite == !committed)
        #expect(model.canStart == !committed && !model.isWorking)
        #expect(defaults.integer(forKey: SettingsKey.categorizedWithRulesVersion) == (committed ? 0 : 2))
        #expect(await service.restored == (committed ? [url] : []))
        if !committed { #expect(model.message == nil) }
    }

    @Test("Нет замены по запоздалому нажатию при занятой базе или отменённой задаче")
    func deferredConfirmation() async throws {
        let service = FakeBackup()
        let model = settings(service)
        model.finishImport(.success([url]))
        let selected = try #require(model.pendingRestore)
        try #require(service.session.beginWrite())
        #expect(model.canStart && !model.canRestore)
        await model.restore(from: selected)
        service.session.endWrite()
        let task = Task { await model.restore(from: selected) }
        task.cancel()
        await task.value
        #expect(await service.restored.isEmpty)
        #expect(model.canStart && service.session.canWrite && model.message == nil)
    }

    @Test("Старое окно после блокировки не может закрыть новый экспорт")
    func lateDismissal() async throws {
        let model = settings(FakeBackup())
        await model.prepareExport()
        let first = try #require(model.exportDocument)
        model.finishExport(nil)
        await model.prepareExport()
        let next = try #require(model.exportDocument)
        model.finishPicker(first, destination: url)
        #expect(model.isExporting && model.exportDocument === next)
        #expect(model.message == nil)
        #expect(FileManager.default.fileExists(atPath: next.url.path))
        model.finishPicker(next, destination: url)
        model.dismissPicker()
        #expect(!model.isExporting && model.exportDocument == nil && model.message != nil)
        #expect(!FileManager.default.fileExists(atPath: next.url.path))
    }

    @Test("После закрытия системного диалога может прийти успех или не быть ответа")
    func interruptedPicker() async throws {
        let model = settings(FakeBackup())
        await model.prepareExport()
        let dismissed = try #require(model.exportDocument)
        model.isExporting = false
        model.dismissPicker()
        #expect(!FileManager.default.fileExists(atPath: dismissed.url.path))
        #expect(model.canStart && model.message == nil)
        model.finishPicker(dismissed, destination: url)
        #expect(model.message != nil)
        model.message = nil
        await model.prepareExport()
        let cancelled = try #require(model.exportDocument)
        model.isExporting = false
        model.dismissPicker()
        await model.prepareExport()
        let active = try #require(model.exportDocument)
        model.finishPicker(cancelled, destination: url)
        #expect(model.message == nil && model.exportDocument === active)
        model.finishPicker(active, destination: nil)
        model.dismissPicker()
        #expect(model.message == nil && model.canStart)
    }

    @Test("Временная копия живёт до завершения системного экспорта, включая отмену и ошибку")
    func exportCleanup() async throws {
        let service = FakeBackup()
        let model = settings(service)
        await model.prepareExport()
        let file = try #require(model.exportDocument?.url)
        #expect(model.isExporting)
        model.isExporting = false
        #expect(FileManager.default.fileExists(atPath: file.path))
        model.finishExport(nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(model.exportDocument == nil && model.message == nil)

        await model.prepareExport()
        let next = try #require(model.exportDocument?.url)
        #expect(next != file)
        model.finishExport(.success(url))
        #expect(!FileManager.default.fileExists(atPath: next.path))
        #expect(model.message != nil && model.exportDocument == nil)

        let cancelled = settings(service)
        await cancelled.prepareExport()
        let cancelledURL = try #require(cancelled.exportDocument?.url)
        cancelled.finishExport(.failure(CocoaError(.userCancelled)))
        #expect(!FileManager.default.fileExists(atPath: cancelledURL.path))
        #expect(cancelled.message == nil)

        let failing = FakeBackup(error: .notBackup)
        let errorModel = settings(failing)
        await errorModel.prepareExport()
        let partial = try #require(await failing.exported)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
        #expect(errorModel.message != nil && errorModel.exportDocument == nil)
    }

    @Test("После сбоя запуска повтор и восстановление доступны только после разблокировки")
    func lockedRecovery() async {
        defaults.set(true, forKey: SettingsKey.appLockEnabled)
        let lock = AppLock(authenticator: FakeAuthenticator(results: [false, true]), defaults: defaults)
        var retries = 0
        var restored: [URL] = []
        let model = BackupModel(
            mode: .recovery(retry: { retries += 1 }, restore: { restored.append($0) }),
            lock: lock, defaults: defaults
        )
        #expect(lock.sceneDidChange(to: .active))
        await lock.unlock()
        model.retry()
        model.finishImport(.success([url]))
        await model.restore(from: url)
        #expect(model.pendingRestore == nil && retries == 0 && restored.isEmpty)
        await lock.unlock()
        model.retry()
        await model.restore(from: url)
        #expect(retries == 1 && restored == [url])
        #expect(defaults.bool(forKey: SettingsKey.appLockEnabled))

        _ = lock.sceneDidChange(to: .background)
        await model.restore(from: url)
        #expect(restored == [url])
    }
}
