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

    @Test("Остаток не трогается, если не изменился или ещё не известен")
    func keepsOpeningBalance() throws {
        let account = Account(name: "Карта", kind: .card, currency: .byn, openingBalance: Money(minorUnits: 10_000, currency: .byn))
        let same = try AccountsViewModel.edited(
            account, name: "Карта", kind: .card, currentBalance: 70, knownBalance: Money(minorUnits: 7_000, currency: .byn)
        )
        #expect(same.openingBalance == account.openingBalance)
        let unknown = try AccountsViewModel.edited(
            account, name: "Карта", kind: .card, currentBalance: 50, knownBalance: nil
        )
        #expect(unknown.openingBalance == account.openingBalance)
    }
}

/// Одно значение каждого потока позволяет проверить оба порядка доставки без гонки с базой.
private struct Snapshot: AccountRepository {
    let accounts: [Account]
    let balances: [Account.ID: Money]

    func observeAccounts() -> AsyncThrowingStream<[Account], any Error> {
        AsyncThrowingStream { $0.yield(accounts); $0.finish() }
    }

    func observeBalances() -> AsyncThrowingStream<[Account.ID: Money], any Error> {
        AsyncThrowingStream { $0.yield(balances); $0.finish() }
    }

    func save(_ account: Account) async throws { Issue.record("Неожиданная запись") }
    func delete(_ id: Account.ID) async throws { Issue.record("Неожиданное удаление") }
    func deletedAccountIDs() async throws -> Set<Account.ID> { [] }
}
