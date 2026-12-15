import Domain
@testable import FeatureAccounts
import Foundation
import Testing

@Suite("Счета: остатки")
@MainActor
struct AccountsViewModelTests {
    @Test("Запись нового счёта сохраняет выбранную валюту и введённый остаток")
    func successfulCreation() async {
        let repository = Snapshot(accounts: [], balances: [:]) { account in
            #expect(account.name == "Карта" && account.kind == .card)
            #expect(account.currency == .eur && account.openingBalance == Money(-12, currency: .eur))
        }
        let model = AccountsViewModel(repository: repository)
        #expect(await model.add(name: "Карта", kind: .card, currency: .eur, balance: -12))
        #expect(model.errorMessage == nil)
    }

    @Test("Имя счёта проверяется и сохраняется одинаково при вставке из буфера")
    func pastedName() async throws {
        let repository = Snapshot(accounts: [], balances: [:]) { account in
            #expect(account.name == "Карта")
        }
        let model = AccountsViewModel(repository: repository)
        #expect(await model.add(name: " \n\t", kind: .card, currency: .byn, balance: nil) == false)
        #expect(await model.add(name: "\r\n Карта \n", kind: .card, currency: .byn, balance: nil))

        var draft = AccountDraft(Account(name: "Банк", kind: .card, currency: .byn))
        draft.name = "\n"
        #expect(draft.edit == nil)
        draft.name = " Карта\n"
        let edited = try #require(draft.edit).applying(to: draft.original, balance: nil)
        #expect(edited.name == "Карта")
    }

    @Test("При ошибке записи форма нового счёта остаётся открытой")
    func failedCreation() async {
        let repository = Snapshot(accounts: [], balances: [:]) { _ in throw CocoaError(.fileWriteOutOfSpace) }
        let model = AccountsViewModel(repository: repository)
        #expect(await model.add(name: "Счёт", kind: .current, currency: .eur, balance: 12) == false)
        #expect(model.errorMessage != nil && model.accounts.isEmpty)
    }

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
        let repository = RecoveringAccounts(card: card, turnover: -30, failBalances: true)
        let model = AccountsViewModel(repository: repository)
        await model.observe()
        await model.observeBalances()
        #expect(model.balanceReadFailed)
        #expect(model.errorMessage == nil)
        #expect(model.balance(of: card) == nil)
        #expect(model.totals.isEmpty)
        let edit = AccountEdit(original: card, name: "Новая", kind: .current,
                               balance: (Money(70, currency: .byn), Money(65, currency: .byn)))
        let blocked = await model.update(edit)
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
        let accepted = await model.update(edit)
        #expect(accepted && model.errorMessage == nil)
        let saved = await repository.saved
        #expect(saved.count == 1)
        #expect(saved.last?.openingBalance == Money(95, currency: .byn))
        #expect(saved.last?.name == "Новая")
    }

    @Test("Обрыв списка счетов и повторная подписка: переименование не возвращает 70 вместо 65 BYN")
    func staleEditor() async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn, openingBalance: Money(70, currency: .byn))
        let repository = RecoveringAccounts(card: card, interruptAccounts: true)
        let model = AccountsViewModel(repository: repository)
        await model.observeBalances()
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        for _ in 0..<500 where model.accounts.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let opened = try #require(model.accounts.first)
        #expect(model.balance(of: opened) == Money(70, currency: .byn))
        var draft = AccountDraft(opened)

        await repository.interrupt()
        await observing.value
        #expect(model.accountState == .failed && model.accounts.isEmpty)
        #expect(model.errorMessage == nil)
        #expect(model.totals.isEmpty && !model.balanceReadFailed)
        var changed = card
        changed.openingBalance = Money(65, currency: .byn)
        await repository.replace(changed)
        await model.observeBalances()
        draft.name = "Новая"
        draft.kind = .current
        let edit = try #require(draft.edit)
        #expect(await model.update(edit) == false)
        #expect(model.errorMessage == "Список счетов недоступен. Повторите загрузку.")
        #expect(await model.prepareDeletion(opened) == nil)
        await model.delete(AccountDeletionSnapshot(account: opened, transactions: []))
        #expect(model.errorMessage != nil)
        model.errorMessage = nil

        model.retryAccounts()
        model.retryAccounts()
        #expect(model.accountRetry == 1 && model.balanceRetry == 0)
        #expect(model.accountState == .loading)
        #expect(await model.update(edit) == false)
        #expect(await repository.saved.isEmpty)
        model.errorMessage = nil

        await model.observe()
        #expect(model.accountState == .ready && model.accounts == [changed])
        #expect(model.totals == [Money(65, currency: .byn)])
        #expect(await model.update(edit))
        let result = try #require(await repository.saved.last)
        #expect(result.name == "Новая" && result.kind == .current)
        #expect(result.openingBalance == Money(65, currency: .byn))
    }

    @Test("Обновление потоков не переносит введённый остаток на новый снимок без согласия")
    func balanceConflict() async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn, openingBalance: Money(70, currency: .byn))
        let repository = RecoveringAccounts(card: card)
        let model = AccountsViewModel(repository: repository)
        await model.observe()
        await model.observeBalances()
        var draft = AccountDraft(card)
        draft.name = "Моя карта"
        draft.setBalanceText("6", current: model.balance(of: card))
        var updated = card
        updated.kind = .savings
        updated.openingBalance = Money(65, currency: .byn)
        await repository.replace(updated)
        // Оба потока ещё показывают 70. Только репозиторий знает об изменении.
        let pending = try #require(draft.edit)
        #expect(await model.update(pending) == false)
        #expect(model.errorMessage == "Данные счёта изменились. Проверьте их перед сохранением.")
        #expect(draft.enteredBalance == "6")
        model.errorMessage = nil
        await model.observe()
        await model.observeBalances()
        let current = try #require(model.balance(of: updated))
        draft.setBalanceText("60,50", current: current)
        let edit = try #require(draft.edit)
        #expect(edit.balance?.from == Money(70, currency: .byn))
        #expect(await model.update(edit) == false)
        #expect(model.errorMessage != nil)
        #expect(await repository.saved.isEmpty)
        #expect(draft.name == "Моя карта" && draft.enteredBalance == "60,50")

        draft.keepChanges(over: updated, balance: current)
        #expect(draft.kind == .savings && draft.enteredBalance == "60,50")
        let confirmed = try #require(draft.edit)
        #expect(await model.update(confirmed))
        let result = try #require(await repository.saved.last)
        #expect(result.name == "Моя карта" && result.kind == .savings)
        #expect(result.openingBalance == Money(minorUnits: 6050, currency: .byn))
    }

    @Test("После подтверждения можно явно вернуть остаток с 65 на 70 BYN",
          arguments: ["", "70", "70,00", "70.00"])
    func clearedBalanceAfterConflict(previousText: String) async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn, openingBalance: Money(70, currency: .byn))
        let repository = RecoveringAccounts(card: card)
        let model = AccountsViewModel(repository: repository)
        await model.observe()
        await model.observeBalances()
        var draft = AccountDraft(card)
        draft.setBalanceText(previousText, current: model.balance(of: card))
        draft.name = "Моё имя"

        var external = card
        external.name = "Другое имя"
        external.openingBalance = Money(65, currency: .byn)
        await repository.replace(external)
        await model.observe()
        await model.observeBalances()
        let current = try #require(model.balance(of: external))
        let pending = try #require(draft.edit)
        #expect(pending.conflicts(with: external, balance: current))
        draft.keepChanges(over: external, balance: current)
        #expect(draft.enteredBalance == (previousText.isEmpty ? "" : nil))
        #expect(draft.edit?.balance == nil)
        let untouched = try #require(draft.edit)
        #expect(try untouched.applying(to: external, balance: current).openingBalance == current)
        draft.setBalanceText("", current: current)
        draft.setBalanceText("70", current: current)
        let edit = try #require(draft.edit)
        #expect(edit.balance?.from == Money(65, currency: .byn))
        #expect(await model.update(edit))
        let saved = try #require(await repository.saved.last)
        #expect(saved.name == "Моё имя")
        #expect(saved.openingBalance == Money(70, currency: .byn))
    }

    @Test("Подтверждение сохраняет ввод и не разрешает перезаписать следующую версию счёта")
    func conflictAfterConfirmation() throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        var draft = AccountDraft(card)
        draft.name = "Моё имя"
        draft.kind = .current
        var latest = card
        latest.name = "Первое изменение"
        let initial = try #require(draft.edit)
        #expect(initial.conflicts(with: latest, balance: .zero(.byn)))
        draft.keepChanges(over: latest, balance: .zero(.byn))
        let confirmed = try #require(draft.edit)
        let edited = try confirmed.applying(to: latest, balance: nil)
        #expect(edited.name == "Моё имя" && edited.kind == .current)
        latest.name = "Второе изменение"
        #expect(confirmed.conflicts(with: latest, balance: .zero(.byn)))
    }

    @Test("Удаление и смена валюты блокируют старую форму даже с прежним остатком в потоке",
          arguments: [false, true])
    func unavailableAccount(deleted: Bool) async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        var changed = card
        changed.currency = .usd
        changed.openingBalance = .zero(.usd)
        let model = AccountsViewModel(repository: Snapshot(
            accounts: deleted ? [] : [changed], balances: [card.id: Money(70, currency: .byn)]
        ))
        await model.observe()
        await model.observeBalances()
        let edit = AccountEdit(original: card, name: "Другое имя", kind: .cash)
        #expect(model.currentAccount(for: card) == nil)
        #expect(await model.update(edit) == false)
        #expect(model.errorMessage != nil)
        #expect(await model.prepareDeletion(card) == nil)
        await model.delete(AccountDeletionSnapshot(account: card, transactions: []))
    }

    @Test("Диалог удаления получает снимок по запросу и не обновляет его при подтверждении")
    func deletionConfirmation() async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let repository = RecoveringAccounts(card: card)
        let model = AccountsViewModel(repository: repository)
        await model.observe()
        await model.observeBalances()
        #expect(await repository.deletionReads == 0)
        let snapshot = try #require(await model.prepareDeletion(card))
        await repository.insert(FinanceTransaction(
            accountID: card.id, bookedAt: .now, amount: Money(-5, currency: .byn), merchantRaw: "Тест", source: .manual
        ))
        await model.delete(snapshot)
        #expect(await repository.deletionReads == 1)
        #expect(await repository.deletionConfirmed == false)
        #expect(model.errorMessage == "Не удалось удалить счёт. Проверьте актуальные данные и повторите попытку.")

        model.errorMessage = nil
        let fresh = try #require(await model.prepareDeletion(card))
        await model.delete(fresh)
        #expect(await repository.deletionReads == 2)
        #expect(await repository.deletionConfirmed)
        #expect(model.errorMessage == nil)
    }

    @Test("Сбой создания счёта сообщает об ошибке сохранения")
    func rejectedCreation() async {
        let repository = Snapshot(accounts: [], balances: [:]) { _ in throw CocoaError(.fileWriteUnknown) }
        let model = AccountsViewModel(repository: repository)
        #expect(await model.add(name: "Карта", kind: .card, currency: .byn, balance: 70) == false)
        #expect(model.errorMessage == "Не удалось сохранить счёт.")
    }

    @Test("При ошибке записи форма не получает подтверждение сохранения")
    func rejectedWrite() async {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let model = AccountsViewModel(repository: Snapshot(
            accounts: [card], balances: [card.id: Money(70, currency: .byn)], writeError: CocoaError(.fileWriteUnknown)
        ))
        await model.observe()
        await model.observeBalances()
        let edit = AccountEdit(original: card, name: card.name, kind: card.kind,
                               balance: (Money(70, currency: .byn), Money(65, currency: .byn)))
        let saved = await model.update(edit)
        #expect(!saved)
        #expect(model.errorMessage == "Не удалось сохранить счёт.")
        #expect(model.balance(of: card) == Money(70, currency: .byn))
    }

    @Test("Новый текущий остаток меняет начальный, а не операции")
    func editsBalance() throws {
        // Начальный 100, операций на −30: сейчас 70. Пользователь видит в банке 65,50.
        let account = Account(name: "Карта", kind: .card, currency: .byn, openingBalance: Money(minorUnits: 10_000, currency: .byn))
        let current = Money(70, currency: .byn)
        var draft = AccountDraft(account)
        draft.name = "Зарплатная"
        draft.kind = .current
        draft.setBalanceText("65.50", current: current)
        let edited = try #require(draft.edit).applying(to: account, balance: current)
        #expect(edited.name == "Зарплатная" && edited.kind == .current)
        #expect(edited.openingBalance == Money(minorUnits: 9_550, currency: .byn))
    }

    @Test("Допустимый текущий остаток не должен переполнить начальный при пересчёте")
    func extremeBalanceAfterTurnover() throws {
        for sign: Int64 in [1, -1] {
            let card = Account(name: "Карта", kind: .card, currency: .byn)
            let current = Money(minorUnits: -sign, currency: .byn)
            let input = sign > 0 ? "92233720368547758,07" : "-92233720368547758,07"
            var draft = AccountDraft(card)
            draft.setBalanceText(input, current: current)
            let edit = try #require(draft.edit)
            #expect(throws: MoneyError.outOfRange) {
                try edit.applying(to: card, balance: current)
            }
            draft.setBalanceText(sign > 0 ? "12" : "-12", current: current)
            let corrected = try #require(draft.edit)
            #expect(try corrected.applying(to: card, balance: current).openingBalance.minorUnits == 1_201 * sign)
        }
    }

    @Test("Недопустимый остаток не сохраняется при создании и правке счёта")
    func outOfRangeBalance() async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let model = AccountsViewModel(repository: Snapshot(accounts: [], balances: [:]))
        let text = "184467440737095516.17"
        let value = try #require(Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")))
        for amount in [value, -value] {
            model.errorMessage = nil
            #expect(await model.add(name: "Карта", kind: .card, currency: .byn, balance: amount) == false)
            #expect(model.errorMessage != nil)
        }
        let current = Money(50, currency: .byn)
        var draft = AccountDraft(card)
        draft.setBalanceText("-" + text, current: current)
        #expect(draft.edit == nil)
        draft.setBalanceText("-12,34", current: current)
        #expect(draft.edit?.balance?.to.minorUnits == -1_234)
    }

    @Test("Начальный остаток сохраняется при прежнем значении или пустом поле")
    func keepsOpeningBalance() throws {
        let account = Account(name: "Карта", kind: .card, currency: .byn, openingBalance: Money(minorUnits: 10_000, currency: .byn))
        var draft = AccountDraft(account)
        for text in ["70", ""] {
            draft.setBalanceText(text, current: Money(70, currency: .byn))
            let edit = try #require(draft.edit)
            #expect(edit.balance == nil)
            #expect(try edit.applying(to: account, balance: nil).openingBalance == account.openingBalance)
        }
    }
}

/// Одно значение каждого потока позволяет проверить оба порядка доставки без гонки с базой.
private struct Snapshot: AccountRepository {
    let accounts: [Account]
    let balances: [Account.ID: Money]
    var writeError: CocoaError?
    var onSave: @Sendable (Account) throws -> Void = { _ in Issue.record("Неожиданная запись полного счёта") }

    func observeAccounts() -> AsyncThrowingStream<[Account], any Error> {
        AsyncThrowingStream { $0.yield(accounts); $0.finish() }
    }

    func observeBalances() -> AsyncThrowingStream<[Account.ID: Money], any Error> {
        AsyncThrowingStream { $0.yield(balances); $0.finish() }
    }

    func save(_ account: Account) throws { try onSave(account) }

    func update(_ edit: AccountEdit) throws {
        if let writeError { throw writeError }
        Issue.record("Неожиданная запись")
    }

    func deletionSnapshot(for account: Account) throws -> AccountDeletionSnapshot {
        Issue.record("Неожиданный запрос снимка")
        throw AccountEditError.changed
    }

    func delete(_ id: Account.ID, matching snapshot: AccountDeletionSnapshot?) { Issue.record("Неожиданное удаление") }
}

/// Потоки обрываются независимо. Внешняя запись доступна следующей подписке.
private actor RecoveringAccounts: AccountRepository {
    private var card: Account
    private let turnover: Decimal
    private var interruptAccounts: Bool
    private var failBalances: Bool
    private var subscription: AsyncThrowingStream<[Account], any Error>.Continuation?
    private(set) var saved: [Account] = []

    init(card: Account, turnover: Decimal = 0, interruptAccounts: Bool = false, failBalances: Bool = false) {
        self.card = card
        self.turnover = turnover
        self.interruptAccounts = interruptAccounts
        self.failBalances = failBalances
    }

    nonisolated func observeAccounts() -> AsyncThrowingStream<[Account], any Error> {
        AsyncThrowingStream { continuation in
            Task { await self.readAccounts(continuation) }
        }
    }

    private func readAccounts(_ continuation: AsyncThrowingStream<[Account], any Error>.Continuation) {
        continuation.yield([card])
        if interruptAccounts {
            interruptAccounts = false
            subscription = continuation
        } else {
            continuation.finish()
        }
    }

    func interrupt() {
        subscription?.finish(throwing: CocoaError(.fileReadUnknown))
        subscription = nil
    }

    func replace(_ account: Account) { card = account }

    nonisolated func observeBalances() -> AsyncThrowingStream<[Account.ID: Money], any Error> {
        AsyncThrowingStream { continuation in
            Task { await self.readBalances(continuation) }
        }
    }

    private var balance: Money {
        Money(card.openingBalance.decimalValue + turnover, currency: card.currency)
    }

    private func readBalances(_ continuation: AsyncThrowingStream<[Account.ID: Money], any Error>.Continuation) {
        continuation.yield([card.id: balance])
        if failBalances {
            failBalances = false
            continuation.finish(throwing: CocoaError(.fileReadUnknown))
        } else {
            continuation.finish()
        }
    }

    func save(_ account: Account) { Issue.record("Неожиданная запись полного счёта") }

    func update(_ edit: AccountEdit) throws {
        let result = try edit.applying(to: card, balance: balance)
        saved.append(result)
        card = result
    }

    private(set) var deletionReads = 0
    private(set) var deletionConfirmed = false
    private var transactions: Set<FinanceTransaction> = []

    func insert(_ transaction: FinanceTransaction) { transactions.insert(transaction) }

    func deletionSnapshot(for account: Account) throws -> AccountDeletionSnapshot {
        deletionReads += 1
        guard account == card else { throw AccountEditError.changed }
        return AccountDeletionSnapshot(account: card, transactions: transactions)
    }

    func delete(_ id: Account.ID, matching snapshot: AccountDeletionSnapshot?) throws {
        guard id == card.id, snapshot == AccountDeletionSnapshot(account: card, transactions: transactions)
        else { throw AccountEditError.changed }
        deletionConfirmed = true
    }
}
