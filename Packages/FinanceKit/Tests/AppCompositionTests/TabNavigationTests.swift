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

    @Test("Ссылка не перехватывает вкладку, повторное открытие того же пути создаёт отдельный запрос")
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
        #expect(navigation.selectedTab == .import && navigation.incomingFiles == [file, file])
    }

    @Test("Каждое открытие A → B → A сохраняет место в очереди до чтения")
    func repeatedRequestBeforeReading() {
        var navigation = TabNavigation()
        let other = URL(fileURLWithPath: "/other.csv")
        for url in [file, other, file] { navigation.receive(url) }
        #expect(navigation.incomingFiles == [file, other, file])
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
        let incoming = lock.nextFile(in: queue) { navigation.didResume && !first.isRestoring }
        navigation.receive(file)
        navigation.receive(other)
        navigation.receive(file)
        #expect(lock.sceneDidChange(to: .active))
        navigation.selectImportIfNeeded(canOpen: lock.canInteract)
        #expect(navigation.selectedTab == .overview && navigation.importRequested)
        #expect(incoming.wrappedValue == nil)
        incoming.wrappedValue = nil
        #expect(navigation.incomingFiles == [file, other, file])

        first.handleRestore(.started)
        await lock.unlock()
        navigation.selectImportIfNeeded(canOpen: lock.canInteract && !first.isRestoring)
        #expect(navigation.selectedTab == .overview && navigation.importRequested)
        #expect(incoming.wrappedValue == nil)
        incoming.wrappedValue = nil
        #expect(navigation.incomingFiles == [file, other, file])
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
        #expect(!navigation.showsImport)
        navigation.selectedTab = .import
        #expect(navigation.showsImport && incoming.wrappedValue == other)
        incoming.wrappedValue = nil
        #expect(incoming.wrappedValue == file)
        incoming.wrappedValue = nil
        #expect(incoming.wrappedValue == nil)
        navigation.receive(file)
        navigation.selectImportIfNeeded(canOpen: lock.canInteract)
        #expect(navigation.selectedTab == .import && navigation.incomingFiles == [file])
    }

    @Test("После перезапуска очередь Inbox ждёт разблокировки и не удваивает новые запросы")
    func resumeInbox() throws {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let docs = folder.appendingPathComponent("Documents")
        let inbox = docs.appendingPathComponent("Inbox")
        try files.createDirectory(at: inbox, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }
        let path = inbox.appendingPathComponent("bank.csv")
        func launch() -> TabNavigation {
            TabNavigation(inbox: .init(documents: docs, temporary: folder, pendingRoot: folder.appendingPathComponent("Pending")))
        }

        var first = launch()
        try Data("A".utf8).write(to: path)
        first.receive(path)
        first.selectImportIfNeeded(canOpen: false)
        #expect(!first.didResume && first.selectedTab == .overview)

        var resumed = launch()
        resumed.selectImportIfNeeded(canOpen: true)
        #expect(resumed.selectedTab == .import && resumed.incomingFiles == first.incomingFiles)
        resumed.receive(try #require(first.incomingFiles.first))
        #expect(resumed.incomingFiles.count == 1 && !resumed.importRequested)

        var next = launch()
        try Data("B".utf8).write(to: path)
        next.receive(path)
        next.selectImportIfNeeded(canOpen: false)
        #expect(!next.didResume && next.incomingFiles.count == 1)
        next.selectImportIfNeeded(canOpen: true)
        try #require(next.selectedTab == .import && next.incomingFiles.count == 2)
        #expect(try next.incomingFiles.map { try Data(contentsOf: $0) } == [Data("A".utf8), Data("B".utf8)])
        next.incomingFiles.removeFirst()
        next.selectedTab = .accounts
        next.selectImportIfNeeded(canOpen: false)
        next.selectImportIfNeeded(canOpen: true)
        #expect(next.selectedTab == .accounts && next.incomingFiles.count == 1)
    }

    private struct Authenticator: DeviceAuthenticator {
        func method() -> DeviceAuthMethod { .passcode }
        func authenticate(reason: String) async -> Bool { true }
    }
}
