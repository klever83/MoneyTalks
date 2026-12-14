import Domain
@testable import FeatureAccounts
import Foundation
import Testing

@Suite("Счета: остатки")
@MainActor
struct AccountsViewModelTests {
    @Test("Итоги по валютам в порядке появления")
    func totals() {
        let totals = AccountsViewModel.totals([
            Money(minorUnits: 1_000, currency: .byn),
            Money(minorUnits: 500, currency: .usd),
            Money(minorUnits: -300, currency: .byn),
        ])
        #expect(totals == [Money(minorUnits: 700, currency: .byn), Money(minorUnits: 500, currency: .usd)])
    }

    @Test("До согласования списка счетов и остатков нет частичного итога")
    func incompleteSnapshot() async {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let cash = Account(name: "Наличные", kind: .cash, currency: .usd)
        let amount = Money(10, currency: .byn)
        let dollar = Money(1, currency: .usd)
        for balances in [[card.id: amount], [card.id: amount, Account.ID(): dollar], [card.id: amount, cash.id: amount]] {
            let model = AccountsViewModel(repository: Snapshot(accounts: [card, cash], balances: balances))
            await model.observe()
            await model.observeBalances()
            #expect(model.balance(of: card) == amount)
            #expect(model.balance(of: cash) == nil)
            #expect(model.totals.isEmpty)
        }

        let model = AccountsViewModel(repository: Snapshot(accounts: [card, cash], balances: [card.id: amount, cash.id: dollar]))
        await model.observeBalances()
        #expect(model.totals.isEmpty)
        await model.observe()
        #expect(model.totals == [amount, dollar])
    }

    @Test("После сбоя чтения правка блокируется до повторной подписки и затем сохраняет 65 вместо 70 BYN")
    func retryAfterBalanceFailure() async {
        let card = Account(name: "Карта", kind: .card, currency: .byn, openingBalance: Money(100, currency: .byn))
        let repository = RecoveringAccounts(card: card)
        let model = AccountsViewModel(repository: repository)
        await model.observe()
        await model.observeBalances()
        #expect(model.balanceReadFailed)
        #expect(model.errorMessage == nil)
        #expect(model.balance(of: card) == nil)
        #expect(model.totals.isEmpty)
        let blocked = await model.update(card, name: "Новая", kind: .current, currentBalance: 65)
        #expect(!blocked)
        #expect(model.errorMessage == "Остатки по счетам недоступны. Повторите загрузку.")
        #expect(await repository.saved.isEmpty)
        model.errorMessage = nil

        let retry = model.balanceRetry
        model.retryBalances()
        #expect(model.balanceRetry == retry + 1)
        #expect(!model.balanceReadFailed && model.balance(of: card) == nil)
        model.retryBalances()
        #expect(model.balanceRetry == retry + 1)
        await model.observeBalances()
        #expect(model.balance(of: card) == Money(70, currency: .byn))
        let accepted = await model.update(card, name: "Новая", kind: .current, currentBalance: 65)
        #expect(accepted && model.errorMessage == nil)
        let saved = await repository.saved
        #expect(saved.count == 1)
        #expect(saved.last?.openingBalance == Money(95, currency: .byn))
        #expect(saved.last?.name == "Новая")
    }

    @Test("При ошибке записи форма не получает подтверждение сохранения")
    func rejectedWrite() async {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let model = AccountsViewModel(repository: Snapshot(
            accounts: [card], balances: [card.id: Money(70, currency: .byn)], writeError: CocoaError(.fileWriteUnknown)
        ))
        await model.observe()
        await model.observeBalances()
        let saved = await model.update(card, name: card.name, kind: card.kind, currentBalance: 65)
        #expect(!saved)
        #expect(model.errorMessage == "Не удалось сохранить счёт.")
        #expect(model.balance(of: card) == Money(70, currency: .byn))
    }

    @Test("Новый текущий остаток меняет начальный, а не операции")
    func editsBalance() throws {
        // Начальный 100, операций на −30: сейчас 70. Пользователь видит в банке 65,50.
        let account = Account(name: "Карта", kind: .card, currency: .byn, openingBalance: Money(minorUnits: 10_000, currency: .byn))
        let edited = try AccountsViewModel.edited(
            account, name: "Зарплатная", kind: .current,
            currentBalance: Decimal(string: "65.50"), knownBalance: Money(minorUnits: 7_000, currency: .byn)
        )
        #expect(edited.name == "Зарплатная" && edited.kind == .current)
        #expect(edited.openingBalance == Money(minorUnits: 9_550, currency: .byn))
    }

    @Test("Начальный остаток сохраняется при прежнем значении или пустом поле")
    func keepsOpeningBalance() throws {
        let account = Account(name: "Карта", kind: .card, currency: .byn, openingBalance: Money(minorUnits: 10_000, currency: .byn))
        let same = try AccountsViewModel.edited(
            account, name: "Карта", kind: .card, currentBalance: 70, knownBalance: Money(minorUnits: 7_000, currency: .byn)
        )
        #expect(same.openingBalance == account.openingBalance)
        let empty = try AccountsViewModel.edited(
            account, name: "Карта", kind: .card, currentBalance: nil, knownBalance: Money(70, currency: .byn)
        )
        #expect(empty.openingBalance == account.openingBalance)
    }
}

/// Одно значение каждого потока позволяет проверить оба порядка доставки без гонки с базой.
private struct Snapshot: AccountRepository {
    let accounts: [Account]
    let balances: [Account.ID: Money]
    var writeError: CocoaError?

    func observeAccounts() -> AsyncThrowingStream<[Account], any Error> {
        AsyncThrowingStream { $0.yield(accounts); $0.finish() }
    }

    func observeBalances() -> AsyncThrowingStream<[Account.ID: Money], any Error> {
        AsyncThrowingStream { $0.yield(balances); $0.finish() }
    }

    func save(_ account: Account) async throws {
        if let writeError { throw writeError }
        Issue.record("Неожиданная запись")
    }

    func delete(_ id: Account.ID) async throws { Issue.record("Неожиданное удаление") }
    func deletedAccountIDs() async throws -> Set<Account.ID> { [] }
}

/// При первой подписке чтение обрывается после выдачи остатка, при второй возвращает его снова.
private actor RecoveringAccounts: AccountRepository {
    let card: Account
    private var failOnce = true
    private(set) var saved: [Account] = []

    init(card: Account) {
        self.card = card
    }

    nonisolated func observeAccounts() -> AsyncThrowingStream<[Account], any Error> {
        AsyncThrowingStream { $0.yield([card]); $0.finish() }
    }

    nonisolated func observeBalances() -> AsyncThrowingStream<[Account.ID: Money], any Error> {
        AsyncThrowingStream { continuation in
            Task { await self.readBalances(continuation) }
        }
    }

    private func readBalances(_ continuation: AsyncThrowingStream<[Account.ID: Money], any Error>.Continuation) {
        continuation.yield([card.id: Money(70, currency: .byn)])
        if failOnce {
            failOnce = false
            continuation.finish(throwing: CocoaError(.fileReadUnknown))
        } else {
            continuation.finish()
        }
    }

    func save(_ account: Account) { saved.append(account) }
    func delete(_ id: Account.ID) { Issue.record("Неожиданное удаление") }
    func deletedAccountIDs() -> Set<Account.ID> { [] }
}
