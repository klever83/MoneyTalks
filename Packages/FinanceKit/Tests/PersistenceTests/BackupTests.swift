import Domain
import Foundation
import GRDB
@testable import Persistence
import Testing

@Suite("Резервная копия")
final class BackupTests: Sendable {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("BackupTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    func seeded(_ database: AppDatabase? = nil) async throws -> (AppDatabase, Account) {
        let database = try database ?? AppDatabase.inMemory()
        let account = Account(name: "Карта", kind: .card, currency: .byn)
        try await GRDBAccountRepository(database: database).save(account)
        try await GRDBTransactionRepository(database: database).save([
            FinanceTransaction(
                accountID: account.id, bookedAt: Date(timeIntervalSince1970: 1_000),
                amount: Money(minorUnits: -500, currency: .byn), merchantRaw: "Кофе", source: .manual
            ),
        ])
        return (database, account)
    }

    @Test("Копия сохраняется в файл и восстанавливается в другую базу, экраны узнают об этом")
    func roundTrip() async throws {
        let (source, account) = try await seeded()
        let file = folder.appendingPathComponent("copy.sqlite")
        try await GRDBBackupService(database: source).exportBackup(to: file)

        let target = try AppDatabase.inMemory()
        let transactions = GRDBTransactionRepository(database: target)
        var iterator = transactions.observeTransactions(TransactionQuery()).makeAsyncIterator()
        #expect(try await iterator.next()?.isEmpty == true)

        try await GRDBBackupService(database: target).restoreBackup(from: file)
        let restored = try #require(try await iterator.next())
        #expect(restored.map(\.merchantRaw) == ["Кофе"])
        let accounts = try await GRDBAccountRepository(database: target).observeAccounts().first { _ in true }
        #expect(accounts?.map(\.id) == [account.id])
    }

    /// В приложении база — `DatabasePool` на диске в режиме WAL, а у backup API в WAL-приёмник свои условия.
    @Test("Копия восстанавливается в базу на диске в режиме WAL, файл после этого читается заново")
    func roundTripOnDiskPool() async throws {
        let sourcePath = folder.appendingPathComponent("source.sqlite").path
        let (source, account) = try await seeded(AppDatabase(DatabasePool(path: sourcePath)))
        let file = folder.appendingPathComponent("copy.sqlite")
        try await GRDBBackupService(database: source).exportBackup(to: file)

        let targetPath = folder.appendingPathComponent("target.sqlite").path
        let target = try AppDatabase(DatabasePool(path: targetPath))
        let transactions = GRDBTransactionRepository(database: target)
        var iterator = transactions.observeTransactions(TransactionQuery()).makeAsyncIterator()
        #expect(try await iterator.next()?.isEmpty == true)

        try await GRDBBackupService(database: target).restoreBackup(from: file)
        let restored = try #require(try await iterator.next())
        #expect(restored.map(\.merchantRaw) == ["Кофе"])
        let accounts = try await GRDBAccountRepository(database: target).observeAccounts().first { _ in true }
        #expect(accounts?.map(\.id) == [account.id])

        // Отдельное соединение с тем же файлом: восстановленные данные записаны, база осталась в WAL.
        let reopened = try DatabaseQueue(path: targetPath)
        let (count, journalMode) = try await reopened.read { db in
            (
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM transactions") ?? 0,
                try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
            )
        }
        try reopened.close()
        #expect(count == 1)
        #expect(journalMode == "wal")

        // После восстановления в базу можно писать как обычно.
        try await GRDBTransactionRepository(database: target).save([
            FinanceTransaction(
                accountID: account.id, bookedAt: Date(timeIntervalSince1970: 2_000),
                amount: Money(minorUnits: -300, currency: .byn), merchantRaw: "Чай", source: .manual
            ),
        ])
        #expect(try await transactions.transactions(TransactionQuery()).count == 2)
    }

    @Test("Проверка копии блокирует и другие записи, после замены пишут только новые репозитории")
    func staleRepositories() async throws {
        let (database, account) = try await seeded()
        let service = GRDBBackupService(database: database)
        let old = GRDBAccountRepository(database: database)
        let file = folder.appendingPathComponent("empty.sqlite")
        try AppDatabase.inMemory().exportBackup(to: file)
        try #require(await service.session.beginRestore())
        await #expect(throws: CancellationError.self) { try await old.delete(account.id) }
        #expect(try await old.deletedAccountIDs().isEmpty)
        try await service.restoreBackup(from: file)
        await service.session.endRestore(replaced: true)
        let restored = database.afterRestore()
        let current = GRDBAccountRepository(database: restored)
        await #expect(throws: CancellationError.self) { try await old.save(account) }
        #expect(try await current.observeAccounts().first { _ in true }?.isEmpty == true)
        try await current.save(account)
        #expect(try await current.observeAccounts().first { _ in true }?.first?.id == account.id)
        #expect(await restored.session.canRestore)
        #expect(await !service.session.canRestore)
    }

    @Test("Отменённая задача службы не заменяет живую базу проверенной копией")
    func cancelledRestore() async throws {
        let (target, account) = try await seeded()
        let file = folder.appendingPathComponent("empty.sqlite")
        try AppDatabase.inMemory().exportBackup(to: file)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await GRDBBackupService(database: target).restoreBackup(from: file)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        let rows = try await GRDBTransactionRepository(database: target).transactions(TransactionQuery())
        #expect(rows.map(\.accountID) == [account.id])
    }

    @Test("Восстановленный кэш не выдаёт числовой префикс испорченной строки за курс")
    func malformedCachedRates() async throws {
        let source = try AppDatabase.inMemory()
        let rows = ["3,14", "3.14 BYN", "3.14.5", "3e", "0", "-1", "3.1400"]
        let keys = rows.indices.map { ExchangeRateKey(currency: .usd, day: "2026-12-0\($0 + 1)") }
        try await source.writer.write { db in
            for (key, text) in zip(keys, rows) {
                try db.execute(
                    sql: "INSERT INTO exchangeRates (currencyCode, day, bynRate) VALUES (?, ?, ?)",
                    arguments: [key.currency.code, key.day, text]
                )
            }
        }
        let file = folder.appendingPathComponent("rates.sqlite")
        try await GRDBBackupService(database: source).exportBackup(to: file)
        let target = try AppDatabase.inMemory()
        try await GRDBBackupService(database: target).restoreBackup(from: file)

        let cache = GRDBExchangeRateRepository(database: target)
        var current = cache.observeRates(Set(keys)).makeAsyncIterator()
        let valid = try #require(keys.last)
        #expect(try await current.next() == [valid: 3.14])
        let history = try await target.writer.read { db in
            try GRDBExchangeRateRepository.rates(db, currencies: ["USD"])
        }
        #expect(history == [valid: 3.14])
        try await cache.save([keys[0]: 3.14])
        #expect(try await current.next() == [valid: 3.14, keys[0]: 3.14])
    }

    @Test("Не база MoneyTalks: ошибка, текущие данные на месте")
    func notBackup() async throws {
        let (target, _) = try await seeded()
        let text = folder.appendingPathComponent("notes.sqlite")
        try Data("просто текст".utf8).write(to: text)
        await #expect(throws: BackupError.notBackup) {
            try await GRDBBackupService(database: target).restoreBackup(from: text)
        }

        let other = folder.appendingPathComponent("other.sqlite")
        let queue = try DatabaseQueue(path: other.path)
        try await queue.write { try $0.execute(sql: "CREATE TABLE notes (id INTEGER)") }
        try queue.close()
        await #expect(throws: BackupError.notBackup) {
            try await GRDBBackupService(database: target).restoreBackup(from: other)
        }
        #expect(try await GRDBTransactionRepository(database: target).transactions(TransactionQuery()).count == 1)
    }

    @Test("Копия из более новой версии приложения не восстанавливается")
    func newerVersion() async throws {
        let (source, _) = try await seeded()
        let file = folder.appendingPathComponent("newer.sqlite")
        try await GRDBBackupService(database: source).exportBackup(to: file)
        let queue = try DatabaseQueue(path: file.path)
        try await queue.write { try $0.execute(sql: "INSERT INTO grdb_migrations (identifier) VALUES ('v99-from-the-future')") }
        try queue.close()

        let (target, account) = try await seeded()
        await #expect(throws: BackupError.newerVersion) {
            try await GRDBBackupService(database: target).restoreBackup(from: file)
        }
        let current = try await GRDBTransactionRepository(database: target).transactions(TransactionQuery())
        #expect(current.map(\.accountID) == [account.id])
    }

    @Test("Прямой импорт Int64.min отклоняется целиком и не мешает восстановлению после отката",
          arguments: ["correction", "previous", "applied", "account", "amount", "original"])
    func rejectMinimumImportBalance(field: String) async throws {
        let source = try AppDatabase.inMemory()
        let account = Account(name: "Карта", kind: .card, currency: .byn)
        try await GRDBAccountRepository(database: source).save(account)
        let imports = GRDBImportRepository(database: source)
        var batch = ImportBatch(id: UUID(), accountID: account.id, bankName: "Тест", fileName: "test.csv",
                                transactionCount: 0, previousOpeningBalanceMinor: 0, appliedOpeningBalanceMinor: 1)
        var changed = account
        changed.openingBalance.minorUnits = 1
        var rows: [FinanceTransaction] = []
        switch field {
        case "correction":
            batch.appliedOpeningBalanceMinor = .min
            changed.openingBalance.minorUnits = .min
        case "previous": batch.previousOpeningBalanceMinor = .min
        case "applied": batch.appliedOpeningBalanceMinor = .min
        case "account":
            batch.appliedOpeningBalanceMinor = nil
            changed.openingBalance.minorUnits = .min
        default:
            batch.transactionCount = 1
            rows = [FinanceTransaction(accountID: account.id, bookedAt: .now,
                amount: Money(minorUnits: field == "amount" ? .min : 1, currency: .byn),
                originalAmount: field == "original" ? Money(minorUnits: .min, currency: .usd) : nil,
                merchantRaw: "Тест", source: .imported, importBatchID: batch.id)]
        }
        await #expect(throws: MoneyError.outOfRange) {
            try await imports.commitImport(batch: batch, accounts: [changed], transactions: rows, links: [])
        }
        let saved = try await GRDBTransactionRepository(database: source).transactions(TransactionQuery())
        #expect(saved.isEmpty)
        let history = try await imports.observeBatches().first { _ in true }
        #expect(history?.isEmpty == true)
        try await imports.rollback(batch.id)
        let file = folder.appendingPathComponent("after-rollback.sqlite")
        try source.exportBackup(to: file)
        let target = try AppDatabase.inMemory()
        try target.restoreBackup(from: file)
        let accounts = try await GRDBAccountRepository(database: target).observeAccounts().first { _ in true }
        #expect(accounts?.first?.openingBalance == .zero(.byn))
    }

    @Test("Прямая запись и ручная правка счёта не обходят ограничения восстановления")
    func rejectMinimumOutsideImport() async throws {
        let (database, card) = try await seeded()
        let accounts = GRDBAccountRepository(database: database)
        let transactions = GRDBTransactionRepository(database: database)
        var invalid = card
        invalid.openingBalance.minorUnits = .min
        await #expect(throws: MoneyError.outOfRange) { try await accounts.save(invalid) }
        let rows = try await transactions.transactions(TransactionQuery())
        var payment = try #require(rows.first)
        payment.originalAmount = Money(minorUnits: .min, currency: .usd)
        await #expect(throws: MoneyError.outOfRange) { try await transactions.save([payment]) }

        // При расходе в 500 копеек для достижения Int64.max пришлось бы прибавить ещё 500.
        for value in [Int64.min, Int64.max] {
            let edit = AccountEdit(original: card, name: "Изменено", kind: card.kind,
                                   balance: (payment.amount, Money(minorUnits: value, currency: .byn)))
            await #expect(throws: MoneyError.outOfRange) { try await accounts.update(edit) }
        }
        let saved = try await accounts.observeAccounts().first { _ in true }?.first
        #expect(saved?.name == card.name && saved?.openingBalance == .zero(.byn))
        #expect(try await transactions.transactions(TransactionQuery()) == rows)
    }

    @Test("В копии счёта byn тысяча тысячных и сто копеек взаимно погашаются", arguments: ["byn", "BYN"])
    func mixedAccountPrecision(code: String) async throws {
        let source = try AppDatabase.inMemory()
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        try await source.writer.write { db in
            var account = AccountRecord(card)
            account.currencyCode = code
            try account.insert(db)
            for (amount, digits) in [(Int64(-1_000), 3), (100, 2)] {
                let currency = Currency(code: "BYN", minorUnitDigits: digits)
                let row = FinanceTransaction(
                    accountID: card.id, bookedAt: Date(timeIntervalSince1970: 1_000),
                    amount: Money(minorUnits: amount, currency: currency), merchantRaw: "Тест", source: .manual
                )
                try TransactionRecord(row).insert(db)
            }
        }
        let file = folder.appendingPathComponent("mixed.sqlite")
        try source.exportBackup(to: file)
        let restored = try AppDatabase.inMemory()
        try restored.restoreBackup(from: file)
        for db in [source, restored] {
            let balances = try await GRDBAccountRepository(database: db).observeBalances().first { _ in true }
            #expect(balances?[card.id] == Money.zero(.byn))
        }

        // Повторная выписка меняет только начальный остаток восстановленного счёта.
        var corrected = card
        corrected.openingBalance = Money(1, currency: .byn)
        let batch = ImportBatch(
            id: UUID(), accountID: card.id, bankName: "Банк", fileName: "Повтор", transactionCount: 0,
            previousOpeningBalanceMinor: 0, appliedOpeningBalanceMinor: 100
        )
        let imports = GRDBImportRepository(database: restored)
        let accounts = GRDBAccountRepository(database: restored)
        try await imports.commitImport(batch: batch, accounts: [corrected], transactions: [], links: [])
        #expect(try await accounts.observeBalances().first { _ in true }?[card.id] == corrected.openingBalance)

        let loaded = try #require(try await accounts.observeAccounts().first { _ in true }?.first)
        let same = loaded.openingBalance
        try await accounts.update(AccountEdit(original: loaded, name: "Зарплатная", kind: loaded.kind, balance: (same, same)))
        let (storedCode, owner) = try await restored.writer.read { db in
            (try String.fetchOne(db, sql: "SELECT currencyCode FROM accounts"),
             try UUID.fetchOne(db, sql: "SELECT openingBalanceBatchID FROM accounts"))
        }
        #expect(storedCode == code)
        #expect(owner == batch.id)
        try await imports.rollback(batch.id)
        #expect(try await accounts.observeBalances().first { _ in true }?[card.id] == .zero(.byn))
        let renamed = try #require(try await accounts.observeAccounts().first { _ in true }?.first)
        #expect(renamed.name == "Зарплатная")
        #expect(renamed.openingBalance == .zero(.byn))
    }

    @Test("Копия на границе диапазона восстанавливается после точного пересчёта тысячных",
          arguments: [Int64.max, -Int64.max])
    func scaledBalanceLimit(limit: Int64) async throws {
        let (source, card) = try await seeded()
        try await source.writer.write { db in
            try db.execute(sql: "UPDATE accounts SET openingBalanceMinor = ?", arguments: [limit - limit.signum()])
            try db.execute(sql: "UPDATE transactions SET amountMinor = ?, currencyDigits = 3", arguments: [10 * limit.signum()])
        }
        let file = folder.appendingPathComponent("limit.sqlite")
        try source.exportBackup(to: file)
        let restored = try AppDatabase.inMemory()
        try restored.restoreBackup(from: file)
        let accounts = GRDBAccountRepository(database: restored)
        let balances = try await accounts.observeBalances().first { _ in true }
        #expect(balances?[card.id]?.minorUnits == limit)
        let extra = FinanceTransaction(
            accountID: card.id, bookedAt: Date(timeIntervalSince1970: 2_000),
            amount: Money(minorUnits: limit.signum(), currency: .byn), merchantRaw: "Тест", source: .manual
        )
        let payments = GRDBTransactionRepository(database: restored)
        let before = try await payments.transactions(TransactionQuery())
        await #expect(throws: MoneyError.outOfRange) { try await payments.save([extra]) }
        var changed = try #require(before.first)
        changed.amount.currency = .byn
        await #expect(throws: MoneyError.outOfRange) { try await payments.save([changed]) }
        #expect(try await payments.transactions(TransactionQuery()) == before)
    }

    @Test("Дробь копейки или испорченная точность не заменяет рабочую базу",
          arguments: ["3", "-1", "5", "2.5", "не число", "9223372036854775807"])
    func invalidBalancePrecision(digits: String) async throws {
        let (source, _) = try await seeded()
        // SQLite сам приводит целочисленные строки к INTEGER. При трёх знаках
        // масштаб корректен, но одна тысячная не представима в копейках.
        try await source.writer.write { db in
            try db.execute(sql: "UPDATE transactions SET amountMinor = 1, currencyDigits = ?", arguments: [digits])
        }
        let accounts = GRDBAccountRepository(database: source)
        await #expect(throws: MoneyError.outOfRange) {
            _ = try await accounts.observeBalances().first { _ in true }
        }
        let file = folder.appendingPathComponent("fraction.sqlite")
        try source.exportBackup(to: file)
        let (target, previous) = try await seeded()
        #expect(throws: BackupError.notBackup) { try target.restoreBackup(from: file) }
        let rows = try await GRDBTransactionRepository(database: target).transactions(TransactionQuery())
        #expect(rows.map(\.accountID) == [previous.id])
    }

    @Test("Копия с переполнением текущего остатка не заменяет рабочую базу",
          arguments: [1, -1, -2] as [Int64])
    func incompatibleCurrentBalance(amount: Int64) async throws {
        let (source, _) = try await seeded()
        let opening = amount > 0 ? Int64.max : -Int64.max
        // Старая база содержит корректные отдельные суммы, несовместим их итог.
        let storage = try await source.writer.write { db in
            try db.execute(sql: "UPDATE accounts SET openingBalanceMinor = ?", arguments: [opening])
            try db.execute(sql: "UPDATE transactions SET amountMinor = ?", arguments: [amount])
            return try String.fetchOne(db, sql: """
                SELECT typeof(openingBalanceMinor + SUM(amountMinor))
                FROM accounts JOIN transactions ON transactions.accountID = accounts.id
                """)
        }
        #expect(storage == (amount == -1 ? "integer" : "real"))
        let accounts = GRDBAccountRepository(database: source)
        await #expect(throws: MoneyError.outOfRange) {
            _ = try await accounts.observeBalances().first { _ in true }
        }
        let file = folder.appendingPathComponent("invalid-total.sqlite")
        try source.exportBackup(to: file)
        let (target, previous) = try await seeded()
        #expect(throws: BackupError.notBackup) { try target.restoreBackup(from: file) }
        let rows = try await GRDBTransactionRepository(database: target).transactions(TransactionQuery())
        #expect(rows.map(\.accountID) == [previous.id])
    }

    @Test("Ошибка старого остатка допускает правку заметки и исправление данных без изменения суммы операции")
    func repairLegacyBalance() async throws {
        let (source, card) = try await seeded()
        let accounts = GRDBAccountRepository(database: source)
        let transactions = GRDBTransactionRepository(database: source)
        try await source.writer.write { db in
            try db.execute(sql: "UPDATE accounts SET openingBalanceMinor = ?", arguments: [-Int64.max])
        }
        var payment = try #require(try await transactions.transactions(TransactionQuery()).first)
        payment.note = "Проверено"
        try await transactions.save([payment])
        try await accounts.save(card)
        let balances = try await accounts.observeBalances().first { _ in true }
        #expect(balances?[card.id] == payment.amount)
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 1 && saved.first?.note == payment.note)
    }

    @Test("Большой оборот с допустимым итогом читается точно до и после восстановления",
          arguments: [Int64.max, -Int64.max])
    func wideAccountTurnover(limit: Int64) async throws {
        let source = try AppDatabase.inMemory()
        let card = Account(name: "Карта", kind: .card, currency: .byn,
                           openingBalance: Money(minorUnits: -limit, currency: .byn))
        let rows = [limit, limit, 1, -1].map { amount in
            FinanceTransaction(accountID: card.id, bookedAt: .now, amount: Money(minorUnits: amount, currency: .byn),
                               merchantRaw: "Тест", source: .imported)
        }
        try await GRDBImportRepository(database: source).commitImport(accounts: [card], transactions: rows, links: [])
        let file = folder.appendingPathComponent("wide.sqlite")
        try source.exportBackup(to: file)
        let restored = try AppDatabase.inMemory()
        try restored.restoreBackup(from: file)
        for db in [source, restored] {
            let balances = try await GRDBAccountRepository(database: db).observeBalances().first { _ in true }
            #expect(balances?[card.id]?.minorUnits == limit)
        }
    }

    @Test("Недопустимый остаток старой партии не попадёт в рабочую базу при откате")
    func unsafeBatchBalance() async throws {
        let (source, account) = try await seeded()
        let batch = ImportBatch(id: UUID(), accountID: account.id, bankName: "Тест", fileName: "test.pdf",
                                transactionCount: 0, previousOpeningBalanceMinor: Int64.min)
        try await source.writer.write { db in try ImportBatchRecord(batch).insert(db) }
        let file = folder.appendingPathComponent("invalid-batch.sqlite")
        try source.exportBackup(to: file)
        let (target, previous) = try await seeded()
        #expect(throws: BackupError.notBackup) { try target.restoreBackup(from: file) }
        let rows = try await GRDBTransactionRepository(database: target).transactions(TransactionQuery())
        #expect(rows.map(\.accountID) == [previous.id])
    }

    @Test("Повреждение схемы, ссылок или истории миграций не меняет рабочие данные", arguments: [
        "DROP TABLE exchangeRates",
        "CREATE UNIQUE INDEX grdb_legacy ON accounts(currencyCode)",
        "CREATE UNIQUE INDEX pragma_legacy ON accounts(currencyCode)",
        "UPDATE accounts SET kind = 'invalid'",
        "UPDATE accounts SET currencyDigits = -1",
        "UPDATE transactions SET currencyDigits = 99999",
        "UPDATE transactions SET originalCurrencyDigits = -1",
        "UPDATE transactions SET amountMinor = -9223372036854775808",
        "DELETE FROM transactions; UPDATE accounts SET id = X'01'",
        "UPDATE transactions SET transferPairID = X'01'",
        "UPDATE accounts SET updatedAt = 'invalid-date'",
        "ALTER TABLE exchangeRates RENAME COLUMN bynRate TO wrong",
        "DROP INDEX transactions_booked_at",
        "UPDATE transactions SET accountID = randomblob(16)",
        "DELETE FROM grdb_migrations WHERE identifier = 'v12-merchant-key-place'",
    ])
    func damagedBackup(sql: String) async throws {
        let (source, _) = try await seeded()
        let file = folder.appendingPathComponent("invalid.sqlite")
        try source.exportBackup(to: file)
        var config = Configuration()
        config.foreignKeysEnabled = false
        let queue = try DatabaseQueue(path: file.path, configuration: config)
        try await queue.write { try $0.execute(sql: sql) }
        try queue.close()
        let original = try Data(contentsOf: file)

        let (target, account) = try await seeded(AppDatabase(DatabasePool(path: folder.appendingPathComponent("live.sqlite").path)))
        await #expect(throws: BackupError.notBackup) {
            try await GRDBBackupService(database: target).restoreBackup(from: file)
        }
        #expect(try Data(contentsOf: file) == original)
        let transactions = try await GRDBTransactionRepository(database: target).transactions(TransactionQuery())
        #expect(transactions.map(\.accountID) == [account.id])
        #expect(try await target.writer.read { try $0.tableExists("exchangeRates") })
    }

    @Test("При занятом файле запись копии откатывается, рабочей базой можно пользоваться")
    func busyDestination() async throws {
        let path = folder.appendingPathComponent("live.sqlite").path
        let (target, account) = try await seeded(AppDatabase(DatabasePool(path: path)))
        let file = folder.appendingPathComponent("empty.sqlite")
        try AppDatabase.inMemory().exportBackup(to: file)
        let blocker = try DatabaseQueue(path: path)
        try await blocker.write { _ -> Void in
            #expect(throws: DatabaseError.self) { try target.restoreBackup(from: file) }
        }
        try blocker.close()
        let transactions = try await GRDBTransactionRepository(database: target).transactions(TransactionQuery())
        #expect(transactions.map(\.accountID) == [account.id])
        try await GRDBAccountRepository(database: target).save(account)
    }

    @Test("Повреждение списка свободных страниц при читаемой схеме выявляет integrity_check")
    func corruptPageCount() async throws {
        let (source, _) = try await seeded()
        let file = folder.appendingPathComponent("pages.sqlite")
        try source.exportBackup(to: file)
        var bytes = try Data(contentsOf: file)
        // В заголовке SQLite байты 36...39 хранят число свободных страниц.
        bytes[39] ^= 1
        try bytes.write(to: file)
        let queue = try DatabaseQueue(path: file.path)
        let (current, integrity) = try await queue.read { db in
            (try AppDatabase.migrator.hasCompletedMigrations(db), try String.fetchAll(db, sql: "PRAGMA integrity_check"))
        }
        #expect(current && integrity != ["ok"])
        try queue.close()
        let (target, account) = try await seeded()
        #expect(throws: BackupError.notBackup) { try target.restoreBackup(from: file) }
        let transactions = try await GRDBTransactionRepository(database: target).transactions(TransactionQuery())
        #expect(transactions.map(\.accountID) == [account.id])
    }

    @Test("Старая копия без таблицы курсов мигрирует только во временном файле")
    func legacyBackup() async throws {
        let file = folder.appendingPathComponent("old.sqlite")
        let queue = try DatabaseQueue(path: file.path)
        try AppDatabase.migrator.migrate(queue, upTo: "v6-pending-transactions")
        let account = Account(name: "Старый счёт", kind: .card, currency: .byn)
        try await queue.write { try AccountRecord(account).insert($0) }
        try queue.close()
        let bytes = try Data(contentsOf: file)

        let target = try AppDatabase.inMemory()
        try target.restoreBackup(from: file)
        #expect(try Data(contentsOf: file) == bytes)
        let accounts = try await GRDBAccountRepository(database: target).observeAccounts().first { _ in true }
        #expect(accounts?.map(\.id) == [account.id])
        #expect(try await target.writer.read { try $0.tableExists("exchangeRates") })
    }

    @Test("Уже открытые остатки обновляются, сохраняются правила, обе стороны перевода и холд")
    func history() async throws {
        let (source, card) = try await seeded()
        let cash = Account(name: "Наличные", kind: .cash, currency: .byn)
        try await GRDBAccountRepository(database: source).save(cash)
        let pair = UUID()
        let rule = CategoryRule(
            conditions: [.merchantContains("Кофе")], categoryID: FinanceCategory.systemID(for: "cafes"), origin: .user
        )
        try await GRDBCategoryRuleRepository(database: source).save(rule)
        let hold = FinanceTransaction(
            accountID: card.id, bookedAt: .now, amount: Money(minorUnits: -120, currency: .byn),
            merchantRaw: "Холд", source: .imported, isPending: true
        )
        try await GRDBTransactionRepository(database: source).save([
            FinanceTransaction(
                accountID: card.id, bookedAt: .now, amount: Money(minorUnits: -800, currency: .byn),
                merchantRaw: "Снятие", kind: .transfer, transferPairID: pair, source: .imported
            ),
            FinanceTransaction(
                accountID: cash.id, bookedAt: .now, amount: Money(minorUnits: 800, currency: .byn),
                merchantRaw: "Пополнение", kind: .transfer, transferPairID: pair, source: .manual
            ),
            hold,
        ])
        let file = folder.appendingPathComponent("history.sqlite")
        try source.exportBackup(to: file)

        let (target, previous) = try await seeded()
        var balances = GRDBAccountRepository(database: target).observeBalances().makeAsyncIterator()
        #expect(try await balances.next()?[previous.id]?.minorUnits == -500)
        try target.restoreBackup(from: file)
        #expect(try await balances.next() == [
            card.id: Money(minorUnits: -1_420, currency: .byn), cash.id: Money(minorUnits: 800, currency: .byn),
        ])
        #expect(try await GRDBCategoryRuleRepository(database: target).rules() == [rule])
        let transactions = try await GRDBTransactionRepository(database: target).transactions(TransactionQuery())
        #expect(transactions.filter(\.isPending).map(\.id) == [hold.id])
        #expect(Set(transactions.filter { $0.kind == .transfer && $0.transferPairID == pair }.map(\.accountID)) == [card.id, cash.id])
    }
}
