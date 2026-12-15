@testable import AppComposition
import DesignSystem
import Domain
import FeatureSettings
import Foundation
import Persistence
import Testing

@MainActor
@Suite("Первый запуск на вкладке «Обзор»")
struct FirstLaunchTests {
    private let defaults = UserDefaults(suiteName: "FirstLaunchTests-\(UUID())")!

    /// Ожидаем событие подписки, не полагаясь на скорость очереди SQLite.
    private func waitFor(_ state: FirstLaunch.State, in model: FirstLaunch) async throws {
        for _ in 0..<500 {
            if model.state == state { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(model.state == state)
    }

    @Test("Системные категории и курсы не мешают приветствию. Первый счёт завершает его надолго")
    func firstAccount() async throws {
        let database = try AppDatabase.inMemory()
        let dependencies = Dependencies(database: database)
        let key = ExchangeRateKey(currency: .usd, date: .now)
        try await dependencies.rateCache.save([key: 3])
        let first = FirstLaunch(defaults: defaults)
        let task = Task { await first.observeHistory(dependencies.observeUserHistory) }
        defer { task.cancel() }
        try await waitFor(.welcome, in: first)
        // Открытие формы без записи и возврат из импорта сами по себе не оставляют отметки.
        #expect(FirstLaunch(defaults: defaults).state == .checking)
        let account = Account(name: "Карта", kind: .card, currency: .eur)
        try await dependencies.accounts.save(account)
        try await waitFor(.finished, in: first)
        try await dependencies.accounts.delete(account.id)
        #expect(FirstLaunch(defaults: defaults).state == .finished)
    }

    @Test("После переустановки даже единственный удалённый счёт означает историю", arguments: [false, true])
    func restoredDatabase(deleted: Bool) async throws {
        let source = try Dependencies.inMemory()
        let account = Account(name: "Наличные", kind: .cash, currency: .byn)
        try await source.accounts.save(account)
        if deleted { try await source.accounts.delete(account.id) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        try await source.backup.exportBackup(to: url)
        let restored = try Dependencies.inMemory()
        try await restored.backup.restoreBackup(from: url)

        let first = FirstLaunch(defaults: defaults)
        let task = Task { await first.observeHistory(restored.observeUserHistory) }
        defer { task.cancel() }
        try await waitFor(.finished, in: first)
        #expect(FirstLaunch(defaults: defaults).state == .finished)
    }

    @Test("База с пользовательской категорией уже использовалась и без счетов")
    func categoryHistory() async throws {
        let dependencies = try Dependencies.inMemory()
        let category = FinanceCategory(name: "Книги", systemImage: "book", colorHex: "#123456", kind: .expense)
        try await dependencies.categories.save(category)
        var history = dependencies.observeUserHistory().makeAsyncIterator()
        #expect(try await history.next() == true)
    }

    @Test("Сохранение системной категории без изменений не завершает первый запуск, правка завершает",
          arguments: ["parent", "color", "icon", "hidden"])
    func systemCategoryHistory(change: String) async throws {
        let dependencies = try Dependencies.inMemory()
        let categories = try await dependencies.categories.categories()
        var category = try #require(categories.first { $0.systemKey == "taxi" })
        try await dependencies.categories.save(category)
        let first = FirstLaunch(defaults: defaults)
        let task = Task { await first.observeHistory(dependencies.observeUserHistory) }
        defer { task.cancel() }
        try await waitFor(.welcome, in: first)
        switch change {
        case "parent": category.parentID = try #require(categories.first { $0.systemKey == "transport" }).id
        case "color": category.colorHex = "#FF3B30"
        case "icon": category.systemImage = "bus"
        default: category.isHidden = true
        }
        try await dependencies.categories.save(category)
        try await waitFor(.finished, in: first)
        var reopened = dependencies.observeUserHistory().makeAsyncIterator()
        #expect(try await reopened.next() == true)
    }

    @Test("Задержка, ошибка до ответа и обрыв после ответа не считаются пустой базой. Повтор доступен")
    func retry() async throws {
        let first = FirstLaunch(defaults: defaults)
        await first.observeHistory { AsyncThrowingStream { $0.finish(throwing: CocoaError(.fileReadUnknown)) } }
        #expect(first.state == .failed)
        let (stream, continuation) = AsyncThrowingStream<Bool, any Error>.makeStream()
        let task = Task { await first.observeHistory { stream } }
        defer { task.cancel() }
        try await waitFor(.checking, in: first)
        continuation.yield(false)
        try await waitFor(.welcome, in: first)
        continuation.finish(throwing: CocoaError(.fileReadUnknown))
        await task.value
        #expect(first.state == .failed)
        #expect(FirstLaunch(defaults: defaults).state == .checking)
        await first.observeHistory { AsyncThrowingStream { $0.yield(true); $0.finish() } }
        #expect(first.state == .finished)
    }

    @Test("Отмена проверки не завершает первый запуск, а поток без ответа не означает пустую базу")
    func cancelledRead() async throws {
        let first = FirstLaunch(defaults: defaults)
        let (stream, continuation) = AsyncThrowingStream<Bool, any Error>.makeStream()
        let task = Task { await first.observeHistory { stream } }
        defer { task.cancel() }
        continuation.yield(false)
        try await waitFor(.welcome, in: first)
        task.cancel()
        continuation.yield(true)
        await task.value
        #expect(FirstLaunch(defaults: defaults).state == .checking)
        await first.observeHistory { AsyncThrowingStream { $0.finish() } }
        #expect(first.state == .failed)
    }

    @Test("Пропуск сохраняется локально, запоздалый ответ не возвращает приветствие и не меняет режим валюты")
    func skip() async throws {
        defaults.set("EUR", forKey: SettingsKey.baseCurrencyCode)
        defaults.set(false, forKey: SettingsKey.convertToBaseCurrency)
        let first = FirstLaunch(defaults: defaults)
        let (stream, continuation) = AsyncThrowingStream<Bool, any Error>.makeStream()
        let task = Task { await first.observeHistory { stream } }
        defer { task.cancel() }
        continuation.yield(false)
        try await waitFor(.welcome, in: first)
        first.finish()
        continuation.yield(false)
        continuation.finish()
        await task.value
        let reopened = FirstLaunch(defaults: defaults)
        await reopened.observeHistory {
            Issue.record("Повторная проверка не нужна")
            return AsyncThrowingStream { $0.finish() }
        }
        #expect(first.state == .finished && reopened.state == .finished)
        #expect(defaults.string(forKey: SettingsKey.baseCurrencyCode) == "EUR")
        #expect(!defaults.bool(forKey: SettingsKey.convertToBaseCurrency))
    }

    @Test("Во время замены ждём, при отказе возвращаемся, после успеха не показываем приветствие")
    func restoration() async throws {
        let first = FirstLaunch(defaults: defaults)
        let (stream, continuation) = AsyncThrowingStream<Bool, any Error>.makeStream()
        let task = Task { await first.observeHistory { stream } }
        defer { task.cancel() }
        continuation.yield(false)
        try await waitFor(.welcome, in: first)
        first.handleRestore(.started)
        #expect(first.isRestoring)
        first.handleRestore(.failed)
        #expect(!first.isRestoring && first.state == .welcome)
        first.handleRestore(.started)
        first.handleRestore(.succeeded)
        continuation.yield(false)
        continuation.finish()
        await task.value
        #expect(!first.isRestoring && first.state == .finished)
        #expect(FirstLaunch(defaults: defaults).state == .finished)
    }
}
