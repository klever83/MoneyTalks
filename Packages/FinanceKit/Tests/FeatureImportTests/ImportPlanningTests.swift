import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

/// Приостанавливает расчёт после настоящего поиска пар. Возвращает управление
/// только по сигналу теста, даже если вызывающая задача уже отменена.
@MainActor
final class PausedCategorizer: TransactionCategorizer {
    var pause = false
    private(set) var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var cancellations: [Bool] = []

    func categorize(_ transactions: [FinanceTransaction]) async throws -> [FinanceTransaction] {
        if pause, !transactions.isEmpty {
            await withCheckedContinuation { waiting.append($0) }
            cancellations.append(Task.isCancelled)
        }
        return transactions
    }

    /// Пропускает один расчёт в порядке поступления.
    func resume() {
        if !waiting.isEmpty { waiting.removeFirst().resume() }
    }
}

extension ImportModelTests {
    private func preview(_ gate: PausedCategorizer) -> ImportModel {
        let cash = ParsedRow(bookedAt: Self.day, amount: Self.rows[0].amount, description: "ATM BLR")
        return makeModel(FakeParser(rows: [cash]), categorizer: gate)
    }

    @Test("Смена счёта прерывает старый расчёт. Его завершение не открывает превью после записи")
    func switchAccountDuringPlanning() async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn, bankID: "test.bank", maskedNumber: "1234")
        try await accounts.save(card)
        let gate = PausedCategorizer()
        let model = preview(gate)
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { model.accounts.count == 1 }
        await model.open(try file())
        try #require(model.target == .existing(card.id))
        gate.pause = true
        let first = Task { await model.setTarget(.new) }
        try await waitUntil { gate.waiting.count == 1 }
        #expect(model.isPlanning && model.target == .new)
        await model.confirm()
        #expect(model.phase == .preview)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)

        gate.pause = false
        await model.setTarget(.existing(card.id))
        await model.confirm()
        gate.resume()
        await first.value
        #expect(gate.cancellations == [true])
        #expect(model.phase == .done(imported: 1) && !model.isPlanning)
        #expect(model.plan?.account.id == card.id)
        #expect(try await transactions.transactions(TransactionQuery(accountID: card.id)).count == 1)
    }

    @Test("Поздняя отмена исключения не снимает блокировку подтверждения следующего расчёта")
    func toggleDuringPlanning() async throws {
        let gate = PausedCategorizer()
        let model = preview(gate)
        await model.open(try file())
        let link = try #require(model.plan?.links.first)
        gate.pause = true
        let first = Task { await model.setIncluded(false, link: link) }
        try await waitUntil { gate.waiting.count == 1 }
        let second = Task { await model.setIncluded(true, link: link) }
        try await waitUntil { gate.waiting.count == 2 }
        gate.pause = false
        gate.resume()
        await first.value
        #expect(model.isPlanning)
        await model.confirm()
        #expect(model.phase == .preview)
        gate.resume()
        await second.value
        #expect(gate.cancellations == [true, false])
        #expect(model.plan?.links.first?.isExcluded == false)
        #expect(model.plan?.walletTransactions.count == 1 && !model.isPlanning)
        await model.confirm()
        await model.setIncluded(false, link: link)
        #expect(model.phase == .done(imported: 1))
    }

    @Test("Остановка наблюдения за категориями не закрывает превью и не стирает правки",
          arguments: [1, 2])
    func cancelCategoryRefresh(observerCount: Int) async throws {
        let gate = PausedCategorizer()
        let model = preview(gate)
        await model.open(try file())
        let link = try #require(model.plan?.links.first)
        await model.setIncluded(false, link: link)
        let category = FinanceCategory.systemID(for: "travel")
        model.setCategory(category, for: link.outgoing.id)
        gate.pause = true
        var hidden = try #require(model.categories.all.first { $0.systemKey == "taxi" })
        hidden.isHidden = true
        try await GRDBCategoryRepository(database: database).save(hidden)
        // Следующее появление вкладки возможно до выхода отменённого расчёта.
        var observations: [Task<Void, Never>] = []
        for count in 1...observerCount {
            let observation = Task { await model.observePreviewCategories() }
            observations.append(observation)
            try await waitUntil { gate.waiting.count == count }
            observation.cancel()
        }
        gate.pause = false
        for observation in observations {
            gate.resume()
            await observation.value
        }
        #expect(gate.cancellations == Array(repeating: true, count: observerCount))
        try #require(model.phase == .preview && !model.isPlanning)
        #expect(model.plan?.links.first?.isExcluded == true)
        #expect(model.plan?.newTransactions.first?.categoryID == category)
        let restarted = Task { await model.observePreviewCategories() }
        defer { restarted.cancel() }
        try await waitUntil { model.categories.all.contains { $0.id == hidden.id && $0.isHidden } }
        #expect(model.plan?.links.first?.isExcluded == true)
        #expect(model.plan?.newTransactions.first?.categoryID == category)
    }

    @Test("Отмена наблюдения во время снятия связи не позволяет записать старый план")
    func cancelRefreshDuringLinkChange() async throws {
        let gate = PausedCategorizer()
        let model = preview(gate)
        await model.open(try file())
        let link = try #require(model.plan?.links.first)
        var hidden = try #require(model.categories.all.first { $0.systemKey == "taxi" })
        hidden.isHidden = true
        try await GRDBCategoryRepository(database: database).save(hidden)

        gate.pause = true
        let change = Task { await model.setIncluded(false, link: link) }
        try await waitUntil { gate.waiting.count == 1 }
        let observing = Task { await model.observePreviewCategories() }
        try await waitUntil { gate.waiting.count == 2 }
        observing.cancel()
        gate.pause = false
        gate.resume()
        await change.value
        gate.resume()
        await observing.value

        #expect(gate.cancellations == [true, true])
        #expect(model.phase == .idle && model.plan == nil && !model.isPlanning)
        await model.confirm()
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }

    enum Interruption: CaseIterable { case reset, cancel, replace }

    @Test("Закрытие, отмена чтения и смена файла останавливают начальный расчёт", arguments: Interruption.allCases)
    func interruptOpen(_ interruption: Interruption) async throws {
        let gate = PausedCategorizer()
        let model = preview(gate)
        let url = try file()
        gate.pause = true
        let opening = Task { await model.open(url) }
        try await waitUntil { gate.waiting.count == 1 }
        #expect(model.phase == .working && model.isPlanning)
        gate.pause = false
        switch interruption {
        case .reset: model.reset()
        case .cancel: opening.cancel()
        case .replace: await model.open(try file("other.csv", "Другой файл"))
        }
        let batch = model.plan?.batchID
        gate.resume()
        await opening.value
        #expect(gate.cancellations == [true])
        #expect(!model.isPlanning && model.errorMessage == nil)
        if interruption == .replace {
            #expect(model.phase == .preview && model.fileName == "other.csv")
            #expect(model.plan?.batchID == batch && batch != nil)
        } else {
            #expect(model.phase == .idle && model.fileName.isEmpty)
            #expect(model.plan == nil && model.proposedAccount == nil)
        }
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }
}
