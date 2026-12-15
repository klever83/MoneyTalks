@testable import AppComposition
import DesignSystem
import FeatureSettings
import Foundation
import SwiftUI
import Testing

@MainActor
@Suite("Открытие из «Файлов»")
struct TabNavigationTests {
    private let file = URL(fileURLWithPath: "/sample.csv")

    @Test("Ссылка не перехватывает вкладку, повтор документа возвращает к импорту без дубликата")
    func repeatedFile() throws {
        var navigation = TabNavigation()
        navigation.receive(try #require(URL(string: "https://example.invalid/sample.csv")))
        navigation.selectImportIfNeeded(canOpen: true)
        #expect(navigation.selectedTab == .overview && navigation.incomingFiles.isEmpty)

        navigation.receive(file)
        navigation.selectImportIfNeeded(canOpen: true)
        #expect(navigation.selectedTab == .import && !navigation.importRequested)
        navigation.selectedTab = .overview
        navigation.selectImportIfNeeded(canOpen: true)
        #expect(navigation.selectedTab == .overview)
        navigation.receive(file)
        navigation.selectImportIfNeeded(canOpen: true)
        #expect(navigation.selectedTab == .import && navigation.incomingFiles == [file])
    }

    @Test("Запуск под блокировкой и восстановление откладывают переход. Разблокировка не дублирует его")
    func locked() async {
        let defaults = UserDefaults(suiteName: "TabNavigationTests-\(UUID())")!
        defaults.set(true, forKey: SettingsKey.appLockEnabled)
        let lock = AppLock(authenticator: Authenticator(), defaults: defaults)
        let first = FirstLaunch(defaults: defaults)
        var navigation = TabNavigation()
        let other = URL(fileURLWithPath: "/other.csv")
        let queue = Binding(get: { navigation.incomingFiles }, set: { navigation.incomingFiles = $0 })
        let incoming = lock.nextFile(in: queue) { !first.isRestoring }
        navigation.receive(file)
        navigation.receive(other)
        navigation.receive(file)
        #expect(lock.sceneDidChange(to: .active))
        navigation.selectImportIfNeeded(canOpen: lock.canInteract)
        #expect(navigation.selectedTab == .overview && navigation.importRequested)
        #expect(incoming.wrappedValue == nil)
        incoming.wrappedValue = nil
        #expect(navigation.incomingFiles == [file, other])

        first.handleRestore(.started)
        await lock.unlock()
        navigation.selectImportIfNeeded(canOpen: lock.canInteract && !first.isRestoring)
        #expect(navigation.selectedTab == .overview && navigation.importRequested)
        #expect(incoming.wrappedValue == nil)
        incoming.wrappedValue = nil
        #expect(navigation.incomingFiles == [file, other])
        first.handleRestore(.succeeded)
        navigation.selectImportIfNeeded(canOpen: lock.canInteract && !first.isRestoring)
        #expect(navigation.selectedTab == .import && incoming.wrappedValue == file)
        incoming.wrappedValue = nil
        #expect(incoming.wrappedValue == other)
        navigation.selectedTab = .accounts
        _ = lock.sceneDidChange(to: .background)
        #expect(lock.sceneDidChange(to: .active))
        await lock.unlock()
        navigation.selectImportIfNeeded(canOpen: lock.canInteract)
        #expect(navigation.selectedTab == .accounts && incoming.wrappedValue == other)
        incoming.wrappedValue = nil
        navigation.receive(file)
        navigation.selectImportIfNeeded(canOpen: lock.canInteract)
        #expect(navigation.selectedTab == .import && navigation.incomingFiles == [file])
    }

    private struct Authenticator: DeviceAuthenticator {
        func method() -> DeviceAuthMethod { .passcode }
        func authenticate(reason: String) async -> Bool { true }
    }
}
