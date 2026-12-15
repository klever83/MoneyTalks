import Domain
import Foundation
import GRDB
@testable import Persistence
import Testing

@Suite("История начального остатка")
struct OpeningBalanceHistoryTests {
    private func card(_ currency: Currency = .byn) -> Account {
        Account(name: "Карта", kind: .card, currency: currency,
                openingBalance: Money(minorUnits: 10_000, currency: currency))
    }

    private func batch(_ account: Account, from previous: Int64, to applied: Int64) -> ImportBatch {
        ImportBatch(
            id: UUID(), accountID: account.id, bankName: "Банк", fileName: "test",
            importedAt: Date(timeIntervalSince1970: 1_000), transactionCount: 0,
            previousOpeningBalanceMinor: previous, appliedOpeningBalanceMinor: applied
        )
    }

    private func apply(_ batch: ImportBatch, to account: Account, in database: AppDatabase) async throws {
        var changed = account
        let amount = try #require(batch.appliedOpeningBalanceMinor)
        changed.openingBalance = Money(minorUnits: amount, currency: account.currency)
        try await GRDBImportRepository(database: database).commitImport(
            batch: batch, accounts: [changed], transactions: [], links: []
        )
    }

    private func opening(_ account: Account, in database: AppDatabase) async throws -> Money? {
        let accounts = try await GRDBAccountRepository(database: database).observeAccounts().first { _ in true }
        return accounts?.first { $0.id == account.id }?.openingBalance
    }

    @Test("Снимок предшествует записи нового остатка и его истории", arguments: [false, true])
    func checkBalanceSnapshot(stale: Bool) async throws {
        let db = try AppDatabase.inMemory()
        let accounts = GRDBAccountRepository(database: db)
        let imports = GRDBImportRepository(database: db)
        try await accounts.save(card())
        let loaded = try await accounts.observeAccounts().first { _ in true }
        let original = try #require(loaded?.first)
        let snapshot = ImportSnapshot(account: original, fingerprints: [], earliest: nil,
                                      relatedAccounts: [], supersededHolds: [])
        let item = batch(original, from: 10_000, to: 20_000)
        var changed = original
        if stale {
            changed.openingBalance = Money(minorUnits: 15_000, currency: .byn)
            try await accounts.save(changed)
        }
        changed.openingBalance = Money(minorUnits: 20_000, currency: .byn)
        do {
            try await imports.commitImport(batch: item, accounts: [changed], transactions: [],
                                           links: [], supersededHolds: [], snapshot: snapshot)
            #expect(!stale)
        } catch ImportCommitError.stalePreview {
            #expect(stale)
        }
        let history = try await imports.observeBatches().first { _ in true }
        #expect(history?.count == (stale ? 0 : 1))
        #expect(try await opening(original, in: db)?.minorUnits == (stale ? 15_000 : 20_000))
        if !stale {
            try await imports.rollback(item.id)
            #expect(try await opening(original, in: db) == original.openingBalance)
        }
    }

    @Test("Повтор суммы и одинаковое время импорта: любой порядок отката на двух счетах",
          arguments: [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]])
    func permutations(order: [Int]) async throws {
        let database = try AppDatabase.inMemory()
        let imports = GRDBImportRepository(database: database)
        let cards = [card(.byn), card(.usd)]
        let amounts: [Int64] = [10_000, 20_000, 30_000, 20_000]
        var histories: [[ImportBatch]] = []
        for account in cards {
            try await GRDBAccountRepository(database: database).save(account)
            let history = (0..<3).map { batch(account, from: amounts[$0], to: amounts[$0 + 1]) }
            for item in history { try await apply(item, to: account, in: database) }
            histories.append(history)
        }

        var active = [Set(0..<3), Set(0..<3)]
        for index in order {
            for i in cards.indices {
                let id = histories[i][index].id
                try await imports.rollback(id)
                try await imports.rollback(id)
                active[i].remove(index)
                for j in cards.indices {
                    let expected = active[j].max().map { amounts[$0 + 1] } ?? amounts[0]
                    let actual = try await opening(cards[j], in: database)
                    #expect(actual == Money(minorUnits: expected, currency: cards[j].currency))
                }
            }
        }
    }

    @Test("Ручная правка с возвратом к той же сумме отделяет последующие импорты",
          arguments: [[0, 1], [1, 0]])
    func manualEdit(order: [Int]) async throws {
        let database = try AppDatabase.inMemory()
        let accounts = GRDBAccountRepository(database: database)
        let imports = GRDBImportRepository(database: database)
        var account = card()
        try await accounts.save(account)
        let first = batch(account, from: 10_000, to: 20_000)
        try await apply(first, to: account, in: database)
        account.openingBalance = Money(minorUnits: -500, currency: .byn)
        try await accounts.save(account)
        account.openingBalance = Money(minorUnits: 20_000, currency: .byn)
        try await accounts.save(account)

        let second = batch(account, from: 20_000, to: 30_000)
        try await apply(second, to: account, in: database)
        for index in order { try await imports.rollback([first, second][index].id) }
        #expect(try await opening(account, in: database) == account.openingBalance)
    }

    @Test("Повторный импорт после отката наследует остаток действующей партии")
    func reimport() async throws {
        let database = try AppDatabase.inMemory()
        let imports = GRDBImportRepository(database: database)
        let account = card()
        try await GRDBAccountRepository(database: database).save(account)
        let first = batch(account, from: 10_000, to: 20_000)
        let second = batch(account, from: 20_000, to: 30_000)
        let repeated = batch(account, from: 20_000, to: 30_000)
        try await apply(first, to: account, in: database)
        try await apply(second, to: account, in: database)
        try await imports.rollback(second.id)
        try await apply(repeated, to: account, in: database)
        try await imports.rollback(first.id)
        #expect(try await opening(account, in: database) == Money(minorUnits: 30_000, currency: .byn))
        try await imports.rollback(repeated.id)
        #expect(try await opening(account, in: database) == account.openingBalance)
    }

    @Test("Полная запись счёта и выписка без изменения остатка сохраняют владельца и регистр кода",
          arguments: [("BYN", false), ("bYn", false), ("byn", true)])
    func unchangedBalance(code: String, duringImport: Bool) async throws {
        let database = try AppDatabase.inMemory()
        let accounts = GRDBAccountRepository(database: database)
        let imports = GRDBImportRepository(database: database)
        var account = card()
        let original = account.openingBalance
        try await accounts.save(account)
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE accounts SET currencyCode = ?", arguments: [code])
        }
        let first = batch(account, from: 10_000, to: 20_000)
        try await apply(first, to: account, in: database)
        account.name = "Зарплатная"
        account.kind = .current
        account.openingBalance = Money(minorUnits: 20_000, currency: .byn)
        if !duringImport { try await accounts.save(account) }
        let other = ImportBatch(id: UUID(), accountID: account.id, bankName: "Банк", fileName: "test", transactionCount: 0)
        try await imports.commitImport(batch: other, accounts: duringImport ? [account] : [], transactions: [], links: [])
        let saved = try await database.writer.read { db in try AccountRecord.fetchOne(db) }
        #expect(saved?.currencyCode == code)
        #expect(saved?.name == account.name && saved?.kind == account.kind.rawValue)
        try await imports.rollback(first.id)
        #expect(try await opening(account, in: database) == original)
        try await imports.rollback(other.id)
        #expect(try await opening(account, in: database) == original)
    }

    @Test("Правка суммы, валюты или точности счёта из копии отменяет право партии менять остаток",
          arguments: [Currency.byn, .usd, Currency(code: "BYN", minorUnitDigits: 3)])
    func editedOpeningBalance(currency: Currency) async throws {
        let database = try AppDatabase.inMemory()
        let accounts = GRDBAccountRepository(database: database)
        let account = card()
        try await database.writer.write { db in
            var record = AccountRecord(account)
            record.currencyCode = "byn"
            try record.insert(db)
        }
        let item = batch(account, from: 10_000, to: 20_000)
        try await apply(item, to: account, in: database)
        var current = try #require(try await accounts.observeAccounts().first { _ in true }?.first)
        let manual = Money(minorUnits: currency == .byn ? 20_001 : 20_000, currency: currency)
        if currency == .byn {
            try await accounts.update(AccountEdit(original: current, name: current.name, kind: current.kind,
                                                  balance: (current.openingBalance, manual)))
        } else {
            current.currency = currency
            current.openingBalance = manual
            try await accounts.save(current)
        }
        let (storedCode, owner) = try await database.writer.read { db in
            (try String.fetchOne(db, sql: "SELECT currencyCode FROM accounts"),
             try UUID.fetchOne(db, sql: "SELECT openingBalanceBatchID FROM accounts"))
        }
        #expect(storedCode == (currency == .usd ? "USD" : "byn"))
        #expect(owner == nil)
        try await GRDBImportRepository(database: database).rollback(item.id)
        #expect(try await opening(account, in: database) == manual)
    }

    @Test("При переполнении остатка откат, прямая запись счёта и новая операция не меняют историю")
    func rollbackOverflow() async throws {
        let db = try AppDatabase.inMemory()
        let accounts = GRDBAccountRepository(database: db)
        let imports = GRDBImportRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        var account = card()
        account.openingBalance.minorUnits = .max
        try await accounts.save(account)
        let correction = batch(account, from: .max, to: .max - 1)
        try await apply(correction, to: account, in: db)
        let credit = FinanceTransaction(accountID: account.id, bookedAt: .now,
                                        amount: Money(minorUnits: 1, currency: .byn),
                                        merchantRaw: "Зачисление", source: .manual)
        try await transactions.save([credit])
        await #expect(throws: MoneyError.outOfRange) { try await accounts.save(account) }
        var extra = credit
        extra.id = FinanceTransaction.ID()
        await #expect(throws: MoneyError.outOfRange) { try await transactions.save([extra]) }
        await #expect(throws: MoneyError.outOfRange) { try await imports.rollback(correction.id) }
        let batches = try await imports.observeBatches().first { _ in true }
        #expect(batches?.map(\.id) == [correction.id])
        #expect(try await transactions.transactions(TransactionQuery()).map(\.id) == [credit.id])
        #expect(try await opening(account, in: db)?.minorUnits == .max - 1)
        try await transactions.delete(credit.id)
        try await imports.rollback(correction.id)
        #expect(try await opening(account, in: db)?.minorUnits == .max)
    }

    @Test("Изменение остатка после превью отменяет импорт")
    func stalePreview() async throws {
        let database = try AppDatabase.inMemory()
        let accounts = GRDBAccountRepository(database: database)
        var account = card()
        try await accounts.save(account)
        let planned = batch(account, from: 10_000, to: 20_000)
        account.openingBalance = Money(minorUnits: 12_345, currency: .byn)
        try await accounts.save(account)
        await #expect(throws: ImportCommitError.transactionChanged) {
            try await apply(planned, to: account, in: database)
        }
        #expect(try await opening(account, in: database) == account.openingBalance)
        let batches = try await GRDBImportRepository(database: database).observeBatches().first { _ in true }
        #expect(batches?.isEmpty == true)
    }

    @Test("Ошибка после смены остатка отменяет и запись истории")
    func failedImport() async throws {
        let database = try AppDatabase.inMemory()
        let imports = GRDBImportRepository(database: database)
        let account = card()
        try await GRDBAccountRepository(database: database).save(account)
        let first = batch(account, from: 10_000, to: 20_000)
        let second = batch(account, from: 20_000, to: 30_000)
        try await apply(first, to: account, in: database)
        var changed = account
        changed.openingBalance = Money(minorUnits: 30_000, currency: .byn)
        await #expect(throws: ImportCommitError.transactionChanged) {
            try await imports.commitImport(
                batch: second, accounts: [changed], transactions: [], links: [], supersededHolds: [FinanceTransaction.ID()]
            )
        }
        #expect(try await opening(account, in: database) == Money(minorUnits: 20_000, currency: .byn))
        // Идентификатор партии свободен, повторный импорт и откат всей цепочки проходят.
        try await apply(second, to: account, in: database)
        try await imports.rollback(second.id)
        try await imports.rollback(first.id)
        #expect(try await opening(account, in: database) == account.openingBalance)
    }

    @Test("Ошибка исправления истории отменяет и откат операций партии")
    func failedRollback() async throws {
        let database = try AppDatabase.inMemory()
        let imports = GRDBImportRepository(database: database)
        let transactions = GRDBTransactionRepository(database: database)
        let account = card()
        try await GRDBAccountRepository(database: database).save(account)
        let first = batch(account, from: 10_000, to: 20_000)
        let second = batch(account, from: 20_000, to: 30_000)
        try await apply(first, to: account, in: database)
        try await transactions.save([FinanceTransaction(
            accountID: account.id, bookedAt: .now, amount: Money(minorUnits: -500, currency: .byn),
            merchantRaw: "Кофе", source: .imported, importBatchID: first.id, fingerprint: "coffee"
        )])
        try await apply(second, to: account, in: database)
        try await database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_history BEFORE UPDATE OF previousOpeningBalanceBatchID ON importBatches
                BEGIN SELECT RAISE(ABORT, 'Ошибка записи истории'); END
                """)
        }
        await #expect(throws: DatabaseError.self) { try await imports.rollback(first.id) }
        try await database.writer.write { try $0.execute(sql: "DROP TRIGGER fail_history") }
        #expect(try await transactions.transactions(TransactionQuery()).first?.fingerprint == "coffee")
        try await imports.rollback(second.id)
        #expect(try await opening(account, in: database) == Money(minorUnits: 20_000, currency: .byn))
        try await imports.rollback(first.id)
        #expect(try await opening(account, in: database) == account.openingBalance)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }

    @Test("Без автора старый остаток становится исходным, откат старой выписки не меняет его",
          arguments: ["v4-import-batches", "v14-import-prior-transfers"])
    func migrateLegacyDatabase(version: String) async throws {
        let queue = try DatabaseQueue()
        try AppDatabase.migrator.migrate(queue, upTo: version)
        let account = card()
        let legacyID = UUID()
        try await queue.write { db in
            try AccountRecord(account).insert(db)
            try db.execute(sql: """
                INSERT INTO importBatches
                    (id, accountID, bankName, fileName, importedAt, transactionCount, previousOpeningBalanceMinor)
                VALUES (?, ?, 'Банк', 'test', ?, 0, 5000)
                """, arguments: [legacyID, account.id.rawValue, Date(timeIntervalSince1970: 500)])
            if version == "v14-import-prior-transfers" {
                // Сумма совпадает, но со старого импорта пользователь мог менять её вручную.
                try db.execute(sql: "UPDATE importBatches SET appliedOpeningBalanceMinor = 10000")
            }
        }

        let database = try AppDatabase(queue)
        let imports = GRDBImportRepository(database: database)
        #expect(try await opening(account, in: database) == account.openingBalance)
        let first = batch(account, from: 10_000, to: 20_000)
        let second = batch(account, from: 20_000, to: 10_000)
        try await apply(first, to: account, in: database)
        try await apply(second, to: account, in: database)
        try await imports.rollback(legacyID)
        #expect(try await opening(account, in: database) == account.openingBalance)
        try await imports.rollback(second.id)
        #expect(try await opening(account, in: database) == Money(minorUnits: 20_000, currency: .byn))
        try await imports.rollback(first.id)
        #expect(try await opening(account, in: database) == account.openingBalance)
        let batches = try await imports.observeBatches().first { _ in true }
        #expect(batches?.isEmpty == true)
    }
}
