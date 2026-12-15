import Domain
import Foundation
@testable import Persistence
import Testing

@Suite("GRDB: правки счёта из открытой формы")
struct AccountEditTests {
    private let database: AppDatabase
    private let accounts: any AccountRepository
    private let transactions: GRDBTransactionRepository
    private let card = Account(name: "Карта", kind: .card, currency: .byn, openingBalance: Money(100, currency: .byn))

    init() async throws {
        database = try AppDatabase.inMemory()
        accounts = GRDBAccountRepository(database: database)
        transactions = GRDBTransactionRepository(database: database)
        try await accounts.save(card)
        try await transactions.save([operation(-30)])
    }

    private func operation(_ amount: Decimal, currency: Currency = .byn) -> FinanceTransaction {
        FinanceTransaction(accountID: card.id, bookedAt: .now, amount: Money(amount, currency: currency),
                           merchantRaw: "Тест", source: .manual)
    }

    private func account() async throws -> Account {
        let list = try await accounts.observeAccounts().first { _ in true }
        return try #require(list?.first)
    }

    private func balance() async throws -> Money {
        let values = try await accounts.observeBalances().first { _ in true }
        return try #require(values?[card.id])
    }

    @Test("Изменение только точности операции перепроверяет остаток и отменяется при потере доли копейки")
    func editOnlyPrecision() async throws {
        let mills = Currency(code: "BYN", minorUnitDigits: 3)
        var row = operation(0.01)
        try await transactions.save([row])
        let before = try await transactions.transactions(TransactionQuery())
        row.amount.currency = mills
        await #expect(throws: MoneyError.outOfRange) { try await transactions.save([row]) }
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        #expect(try await balance().minorUnits == 7_001)

        row.amount = Money(minorUnits: 10, currency: .byn)
        try await transactions.save([row])
        row.amount.currency = mills
        try await transactions.save([row])
        #expect(try await balance().minorUnits == 7_001)
    }

    @Test("Доли копейки складываются до проверки, удаление одной из них не оставляет дробный остаток")
    func fractionalPostings() async throws {
        let mills = Currency(code: "BYN", minorUnitDigits: 3)
        let fine = Currency(code: "BYN", minorUnitDigits: 4)
        let debit = operation(-0.001, currency: mills)
        let refund = operation(0.001, currency: fine)
        await #expect(throws: MoneyError.outOfRange) { try await transactions.save([debit]) }
        try await transactions.save([debit, refund])
        #expect(try await balance() == Money(70, currency: .byn))
        await #expect(throws: MoneyError.outOfRange) { try await transactions.delete(refund.id) }
        #expect(try await balance() == Money(70, currency: .byn))
        #expect(try await transactions.transactions(TransactionQuery()).count == 3)
    }

    @Test("При переименовании и смене типа старый снимок не возвращает 70 вместо 65 BYN")
    func staleMetadata() async throws {
        let opened = try await account()
        #expect(try await balance() == Money(70, currency: .byn))
        var external = opened
        external.openingBalance = Money(95, currency: .byn)
        external.bankID = "test"
        external.maskedNumber = "1234"
        try await accounts.save(external)
        #expect(try await balance() == Money(65, currency: .byn))

        try await accounts.update(AccountEdit(original: opened, name: "Новая", kind: opened.kind))
        try await accounts.update(AccountEdit(original: opened, name: opened.name, kind: .current))
        let saved = try await account()
        #expect(saved.name == "Новая" && saved.kind == .current)
        #expect(saved.bankID == external.bankID && saved.maskedNumber == external.maskedNumber)
        #expect(saved.openingBalance == external.openingBalance)
        #expect(try await balance() == Money(65, currency: .byn))
    }

    @Test("Конфликт имён или типов из двух форм отменяет всю правку",
          arguments: [false, true])
    func overlappingEdits(rename: Bool) async throws {
        let opened = try await account()
        try await accounts.update(AccountEdit(original: opened, name: rename ? "Новая" : opened.name,
                                              kind: rename ? opened.kind : .savings))
        let latest = try await account()
        let edit = AccountEdit(original: opened, name: "Другое имя", kind: .current,
                               balance: (Money(70, currency: .byn), Money(60, currency: .byn)))
        await #expect(throws: AccountEditError.changed) { try await accounts.update(edit) }
        #expect(try await account() == latest)
        #expect(try await balance() == Money(70, currency: .byn))
    }

    @Test("Изменения остатка или операций после чтения отменяют всю правку до новой сверки",
          arguments: ["opening", "transaction", "both"])
    func concurrentBalanceChange(change: String) async throws {
        let opened = try await account()
        let known = try await balance()
        let target = Money(minorUnits: 6050, currency: .byn)
        let stale = AccountEdit(original: opened, name: "Новая", kind: .current, balance: (known, target))
        if change != "transaction" {
            var external = opened
            external.openingBalance = Money(95, currency: .byn)
            try await accounts.save(external)
        }
        if change != "opening" {
            // При одновременной правке начальная сумма и оборот меняются, итог по-прежнему 70.
            try await transactions.save([operation(change == "both" ? 5 : -5)])
        }
        let latest = try await account()
        let current = try await balance()
        #expect(current == Money(change == "both" ? 70 : 65, currency: .byn))
        await #expect(throws: AccountEditError.changed) { try await accounts.update(stale) }
        #expect(try await account() == latest)
        #expect(try await balance() == current)

        let deleted = operation(-10)
        try await transactions.save([deleted, operation(50, currency: .usd)])
        try await transactions.delete(deleted.id)
        let before = try await transactions.transactions(TransactionQuery())
        let confirmed = AccountEdit(original: latest, name: "Новая", kind: .current, balance: (current, target))
        try await accounts.update(confirmed)
        #expect(try await balance() == target)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
    }

    @Test("Правка из другой валюты или для отсутствующей строки не создаёт и не меняет счёт")
    func invalidSnapshot() async throws {
        let opened = try await account()
        let mixed = AccountEdit(original: opened, name: "Новая", kind: .cash,
                                balance: (Money(70, currency: .byn), Money(60, currency: .usd)))
        await #expect(throws: AccountEditError.changed) { try await accounts.update(mixed) }
        var missing = opened
        missing.id = Account.ID()
        let edit = AccountEdit(original: missing, name: "Новая", kind: .cash)
        await #expect(throws: AccountEditError.changed) { try await accounts.update(edit) }
        let list = try await accounts.observeAccounts().first { _ in true }
        #expect(list == [opened])
    }

    @Test("Новая валюта или точность валюты блокирует и старую форму, и отложенное удаление",
          arguments: [Currency.usd, Currency(code: "BYN", minorUnitDigits: 3)])
    func changedCurrency(currency: Currency) async throws {
        let opened = try await account()
        let snapshot = try await accounts.deletionSnapshot(for: opened)
        var external = opened
        external.currency = currency
        external.openingBalance = Money(65, currency: currency)
        try await accounts.save(external)
        // Прежний расход в 30 BYN входит в остаток с новой точностью, но не в остаток USD.
        #expect(try await balance() == Money(currency.code == "BYN" ? 35 : 65, currency: currency))
        let latest = try await account()
        let edit = AccountEdit(original: opened, name: "Новая", kind: .current)
        await #expect(throws: AccountEditError.changed) { try await accounts.update(edit) }
        await #expect(throws: AccountEditError.changed) { try await accounts.delete(opened.id, matching: snapshot) }
        #expect(try await account() == latest)
        #expect(try await transactions.transactions(TransactionQuery()).count == 1)
    }

    @Test("Подтверждение удаления устаревает при новых операциях, даже если итог не изменился",
          arguments: [false, true])
    func changedTransactionsBeforeDelete(offsetting: Bool) async throws {
        let opened = try await account()
        let snapshot = try await accounts.deletionSnapshot(for: opened)
        try await transactions.save(offsetting ? [operation(-5), operation(5)] : [operation(-5)])
        #expect(try await account() == opened)
        #expect(try await balance() == Money(offsetting ? 70 : 65, currency: .byn))
        let before = try await transactions.transactions(TransactionQuery())

        await #expect(throws: AccountEditError.changed) { try await accounts.delete(opened.id, matching: snapshot) }
        #expect(try await accounts.deletedAccountIDs().isEmpty)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
    }

    @Test("Исчезновение, замена или правка операции отменяют удаление счёта",
          arguments: ["remove", "replace", "edit"])
    func historyConflict(change: String) async throws {
        let opened = try await account()
        let snapshot = try await accounts.deletionSnapshot(for: opened)
        var item = try #require(try await transactions.transactions(TransactionQuery()).first)
        if change == "edit" {
            item.note = "Новая заметка"
            try await transactions.save([item])
        } else {
            try await transactions.delete(item.id)
            if change == "replace" { try await transactions.save([operation(-30)]) }
        }
        let before = try await transactions.transactions(TransactionQuery())
        if change != "remove" {
            #expect(before.count == 1)
            #expect(try await balance() == Money(70, currency: .byn))
        }
        await #expect(throws: AccountEditError.changed) { try await accounts.delete(card.id, matching: snapshot) }
        #expect(try await account() == opened)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
    }

    @Test("Изменение второй стороны перевода требует нового подтверждения, посторонняя операция не мешает")
    func transferConflict() async throws {
        let opened = try await account()
        let other = Account(name: "Другой", kind: .current, currency: .byn)
        try await accounts.save(other)
        var outgoing = operation(-10)
        outgoing.kind = .transfer
        outgoing.transferPairID = UUID()
        var incoming = operation(10)
        incoming.accountID = other.id
        incoming.kind = .transfer
        incoming.transferPairID = outgoing.transferPairID
        try await transactions.save([outgoing, incoming])
        let snapshot = try await accounts.deletionSnapshot(for: opened)
        incoming.note = "Правка на другом счёте"
        try await transactions.save([incoming])
        let before = try await transactions.transactions(TransactionQuery())
        await #expect(throws: AccountEditError.changed) { try await accounts.delete(card.id, matching: snapshot) }
        #expect(try await transactions.transactions(TransactionQuery()) == before)

        let confirmed = try await accounts.deletionSnapshot(for: opened)
        var unrelated = operation(20)
        unrelated.accountID = other.id
        try await transactions.save([unrelated])
        try await accounts.delete(card.id, matching: confirmed)
        #expect(try await transactions.transactions(TransactionQuery()).map(\.id) == [unrelated.id])
        #expect(try await accounts.deletedAccountIDs() == [card.id])
    }

    @Test("Удаление требует свежего подтверждения, сохраняет новый начальный остаток и не допускает воскрешения")
    func softDelete() async throws {
        let opened = try await account()
        let snapshot = try await accounts.deletionSnapshot(for: opened)
        var external = opened
        external.openingBalance = Money(95, currency: .byn)
        try await accounts.save(external)
        await #expect(throws: AccountEditError.changed) { try await accounts.deletionSnapshot(for: opened) }
        await #expect(throws: AccountEditError.changed) { try await accounts.delete(opened.id, matching: snapshot) }
        #expect(try await balance() == Money(65, currency: .byn))
        let latest = try await account()
        let confirmed = try await accounts.deletionSnapshot(for: latest)
        try await accounts.delete(latest.id, matching: confirmed)
        let edit = AccountEdit(original: opened, name: "Новая", kind: .current)
        await #expect(throws: AccountEditError.changed) { try await accounts.update(edit) }
        #expect(try await accounts.deletedAccountIDs() == [card.id])
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
        let deleted = try await database.writer.read { db in
            try AccountRecord.fetchOne(db, key: card.id.rawValue)?.domain
        }
        #expect(deleted?.openingBalance == external.openingBalance)
        #expect(deleted?.name == card.name && deleted?.deletedAt != nil)
    }
}
