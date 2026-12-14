import DesignSystem
@testable import FeatureSettings
import Foundation
import LocalAuthentication
import SwiftUI
import Testing

/// Подставной Face ID: отвечает заранее заданным результатом и считает запросы.
final class FakeAuthenticator: DeviceAuthenticator, @unchecked Sendable {
    private let lock = NSLock()
    private var _results: [Bool]
    private var _requests = 0
    private var available: DeviceAuthMethod
    @MainActor var beforeReply: (@MainActor @Sendable () async -> Void)?

    init(results: [Bool], method: DeviceAuthMethod = .faceID) {
        _results = results
        available = method
    }

    var requests: Int { lock.withLock { _requests } }

    func method() -> DeviceAuthMethod { lock.withLock { available } }
    func setMethod(_ method: DeviceAuthMethod) { lock.withLock { available = method } }

    func authenticate(reason: String) async -> Bool {
        await beforeReply?()
        return lock.withLock {
            _requests += 1
            return _results.isEmpty ? false : _results.removeFirst()
        }
    }
}

@MainActor
@Suite("Блокировка приложения")
struct AppLockTests {
    let defaults: UserDefaults

    init() {
        defaults = UserDefaults(suiteName: "AppLockTests-\(UUID().uuidString)")!
    }

    @Test("Включение требует подтверждения, отказ ничего не меняет")
    func enabling() async {
        let authenticator = FakeAuthenticator(results: [false, true])
        let lock = AppLock(authenticator: authenticator, defaults: defaults)
        #expect(!lock.sceneDidChange(to: .active))
        #expect(!lock.isEnabled && !lock.isLocked)

        #expect(await lock.setEnabled(true) == false)
        #expect(!lock.isEnabled && !defaults.bool(forKey: SettingsKey.appLockEnabled))

        #expect(await lock.setEnabled(true))
        #expect(lock.isEnabled && defaults.bool(forKey: SettingsKey.appLockEnabled))
        // Включение не запирает уже открытое приложение.
        #expect(!lock.isLocked)
        #expect(authenticator.requests == 2)
    }

    @Test("Без код-пароля на устройстве блокировку не включить")
    func unavailable() async {
        let authenticator = FakeAuthenticator(results: [true], method: .unavailable)
        let lock = AppLock(authenticator: authenticator, defaults: defaults)
        #expect(!lock.sceneDidChange(to: .active))
        #expect(await lock.setEnabled(true) == false)
        #expect(authenticator.requests == 0)
    }

    @Test("Запуск с включённой блокировкой: заперто, содержимое закрыто до разблокировки")
    func launchLocked() async {
        defaults.set(true, forKey: SettingsKey.appLockEnabled)
        let lock = AppLock(authenticator: FakeAuthenticator(results: [false, true]), defaults: defaults)
        #expect(lock.isLocked && lock.shouldCover)
        #expect(lock.sceneDidChange(to: .active))
        #expect(lock.shouldCover && !lock.canInteract)

        await lock.unlock()
        #expect(lock.isLocked)
        await lock.unlock()
        #expect(!lock.isLocked && !lock.shouldCover)
    }

    @Test("Запирается только уход в фон; Face ID сам — только при возвращении из фона")
    func scenePhases() async {
        defaults.set(true, forKey: SettingsKey.appLockEnabled)
        let lock = AppLock(authenticator: FakeAuthenticator(results: [true, false]), defaults: defaults)
        #expect(lock.sceneDidChange(to: .active))
        await lock.unlock()
        #expect(!lock.isLocked)

        // Пункт управления или окно системы: сцена неактивна, но не заперта, суммы скрыты.
        #expect(lock.sceneDidChange(to: .inactive) == false)
        #expect(!lock.isLocked && lock.shouldCover)
        #expect(lock.sceneDidChange(to: .active) == false)

        // Свернули и вернулись: заперто, разблокировка запрашивается сразу.
        _ = lock.sceneDidChange(to: .inactive)
        _ = lock.sceneDidChange(to: .background)
        #expect(lock.isLocked)
        _ = lock.sceneDidChange(to: .inactive)
        #expect(lock.sceneDidChange(to: .active))

        // Пользователь отменил Face ID: окно закрылось, сцена снова активна, но повторного запроса нет.
        await lock.unlock()
        #expect(lock.isLocked)
        _ = lock.sceneDidChange(to: .inactive)
        #expect(lock.sceneDidChange(to: .active) == false)
    }

    @Test("Выключенная блокировка ничего не запирает и не закрывает")
    func disabled() {
        let lock = AppLock(authenticator: FakeAuthenticator(results: []), defaults: defaults)
        _ = lock.sceneDidChange(to: .background)
        #expect(!lock.isLocked && !lock.shouldCover)
        #expect(lock.sceneDidChange(to: .active) == false)
    }

    @Test("Выключение тоже требует подтверждения")
    func disabling() async {
        defaults.set(true, forKey: SettingsKey.appLockEnabled)
        let lock = AppLock(authenticator: FakeAuthenticator(results: [true, false, true]), defaults: defaults)
        #expect(lock.sceneDidChange(to: .active))
        await lock.unlock()
        #expect(await lock.setEnabled(false) == false)
        #expect(lock.isEnabled)
        #expect(await lock.setEnabled(false))
        #expect(!lock.isEnabled && !defaults.bool(forKey: SettingsKey.appLockEnabled))
    }

    @Test("Код-пароль убран при включённой блокировке: приложение не запирается навсегда")
    func passcodeRemoved() async {
        defaults.set(true, forKey: SettingsKey.appLockEnabled)
        let authenticator = FakeAuthenticator(results: [], method: .unavailable)
        let lock = AppLock(authenticator: authenticator, defaults: defaults)
        #expect(lock.isLocked)
        #expect(lock.sceneDidChange(to: .active))
        await lock.unlock()
        #expect(!lock.isLocked && authenticator.requests == 0)
    }

    @Test("Холодный запуск в неактивной сцене: Face ID запрашивается на первом переходе в активную")
    func coldLaunchInactive() async {
        defaults.set(true, forKey: SettingsKey.appLockEnabled)
        let lock = AppLock(authenticator: FakeAuthenticator(results: [false]), defaults: defaults)
        #expect(lock.sceneDidChange(to: .active))
        // Отменили: повторного автоматического запроса нет.
        await lock.unlock()
        _ = lock.sceneDidChange(to: .inactive)
        #expect(lock.sceneDidChange(to: .active) == false)
    }

    @Test("Только passcodeNotSet от LocalAuthentication означает отсутствие кода")
    func unavailableReason() {
        let missing = NSError(domain: LAError.errorDomain, code: LAError.passcodeNotSet.rawValue)
        let interrupted = NSError(domain: LAError.errorDomain, code: LAError.systemCancel.rawValue)
        let unrelated = NSError(domain: NSCocoaErrorDomain, code: missing.code)
        #expect(LocalDeviceAuthenticator.unavailableMethod(for: missing) == .unavailable)
        #expect(LocalDeviceAuthenticator.unavailableMethod(for: interrupted) == .temporarilyUnavailable)
        #expect(LocalDeviceAuthenticator.unavailableMethod(for: unrelated) == .temporarilyUnavailable)
        #expect(LocalDeviceAuthenticator.unavailableMethod(for: nil) == .temporarilyUnavailable)
    }

    @Test("После сбоя и отмены доступ закрыт до успешного ручного повтора")
    func retryAfterFailure() async {
        defaults.set(true, forKey: SettingsKey.appLockEnabled)
        let auth = FakeAuthenticator(results: [false, true], method: .temporarilyUnavailable)
        let lock = AppLock(authenticator: auth, defaults: defaults)
        #expect(lock.sceneDidChange(to: .active))
        await lock.unlock()
        #expect(lock.isLocked && lock.shouldCover && !lock.canInteract)
        #expect(!lock.isAuthenticating && auth.requests == 0)
        #expect(await lock.setEnabled(false) == false)

        auth.setMethod(.faceID)
        await lock.unlock()
        #expect(lock.sceneDidChange(to: .inactive) == false)
        #expect(lock.sceneDidChange(to: .active) == false)
        #expect(lock.isLocked && !lock.canInteract && auth.requests == 1)
        await lock.unlock()
        #expect(!lock.shouldCover && lock.canInteract && auth.requests == 2)
    }

    @Test("Face ID не повторяется при активации, входящий файл ждёт активной сцены")
    func inactiveDuringAuthentication() async {
        defaults.set(true, forKey: SettingsKey.appLockEnabled)
        let auth = FakeAuthenticator(results: [true])
        let lock = AppLock(authenticator: auth, defaults: defaults)
        #expect(!lock.sceneDidChange(to: .background))
        let url = URL(fileURLWithPath: "/test.csv")
        var pending = [url]
        let file = lock.nextFile(in: Binding(get: { pending }, set: { pending = $0 }))
        await lock.unlock()
        #expect(auth.requests == 0 && file.wrappedValue == nil)
        #expect(lock.sceneDidChange(to: .active))
        auth.beforeReply = {
            #expect(lock.isAuthenticating && file.wrappedValue == nil)
            #expect(!lock.sceneDidChange(to: .inactive))
            #expect(!lock.sceneDidChange(to: .active))
            await lock.unlock()
            #expect(!lock.sceneDidChange(to: .inactive))
        }
        await lock.unlock()
        auth.beforeReply = nil
        #expect(!lock.isLocked && lock.shouldCover && file.wrappedValue == nil)
        file.wrappedValue = nil
        #expect(pending == [url])
        #expect(!lock.sceneDidChange(to: .active))
        #expect(file.wrappedValue == url && !lock.shouldCover && auth.requests == 1)
        file.wrappedValue = nil
        #expect(pending.isEmpty)
    }

    @Test("Две выписки, полученные до разблокировки, обрабатываются по очереди")
    func queuedFiles() async {
        defaults.set(true, forKey: SettingsKey.appLockEnabled)
        let lock = AppLock(authenticator: FakeAuthenticator(results: [false, true, true]), defaults: defaults)
        let first = URL(fileURLWithPath: "/one.pdf")
        let second = URL(fileURLWithPath: "/two.pdf")
        var pending = [first]
        let file = lock.nextFile(in: Binding(get: { pending }, set: { pending = $0 }))
        #expect(lock.sceneDidChange(to: .active))
        await lock.unlock()
        pending.append(second)
        #expect(file.wrappedValue == nil)
        file.wrappedValue = nil
        #expect(pending == [first, second])
        await lock.unlock()
        #expect(file.wrappedValue == first)
        file.wrappedValue = nil
        #expect(file.wrappedValue == second)
        _ = lock.sceneDidChange(to: .background)
        file.wrappedValue = nil
        #expect(pending == [second])
        #expect(lock.sceneDidChange(to: .active))
        await lock.unlock()
        #expect(file.wrappedValue == second)
        file.wrappedValue = nil
        #expect(pending.isEmpty && file.wrappedValue == nil)
    }

    @Test("Старое подтверждение после повторного сворачивания не снимает защиту")
    func staleAuthentication() async {
        defaults.set(true, forKey: SettingsKey.appLockEnabled)
        let auth = FakeAuthenticator(results: [true, true])
        let lock = AppLock(authenticator: auth, defaults: defaults)
        #expect(lock.sceneDidChange(to: .active))
        auth.beforeReply = {
            #expect(!lock.sceneDidChange(to: .background))
            #expect(!lock.sceneDidChange(to: .active))
        }
        await lock.unlock()
        auth.beforeReply = nil
        #expect(lock.isLocked && lock.shouldCover && !lock.canInteract)
        #expect(!lock.isAuthenticating && auth.requests == 1)
        await lock.unlock()
        #expect(lock.canInteract && auth.requests == 2)
    }
}
