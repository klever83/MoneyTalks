import Domain
import Foundation
import GRDB
import Persistence
import Testing

@Suite("Удаление связанных переводов")
struct TransferDeletionTests {
    let queue: DatabaseQueue
    let accounts: GRDBAccountRepository
    let transactions: GRDBTransactionRepository
    let imports: GRDBImportRepository
    let card = Account(name: "Карта", kind: .card, currency: .byn)
    let other = Account(name: "Второй счёт", kind: .current, currency: .byn)
    let wallet = Account(name: "Наличные", kind: .cash, currency: .byn)

    init() async throws {
        queue = try DatabaseQueue()
        let database = try AppDatabase(queue)
        accounts = GRDBAccountRepository(database: database)
        transactions = GRDBTransactionRepository(database: database)
        imports = GRDBImportRepository(database: database)
        for account in [card, other, wallet] {
            try await accounts.save(account)
        }
    }

    private func side(
        _ account: Account, _ amount: Int64, pair: UUID?, source: FinanceTransaction.Source = .imported,
        batch: UUID? = nil, fingerprint: String? = nil
    ) -> FinanceTransaction {
        FinanceTransaction(
            accountID: account.id, bookedAt: Date(timeIntervalSince1970: 1_000),
            amount: Money(minorUnits: amount, currency: account.currency),
            merchantRaw: "Перевод", kind: .transfer, transferPairID: pair, note: "Заметка",
            source: source, importBatchID: batch, fingerprint: fingerprint
        )
    }

    private func delete(_ transaction: FinanceTransaction, wholeAccount: Bool) async throws {
        if wholeAccount {
            try await accounts.delete(transaction.accountID)
        } else {
            try await transactions.delete(transaction.id)
        }
    }

    @Test("Вторая банковская строка возвращается в доходы или расходы без потери данных",
          arguments: [false, true], [Int64(-500), 500])
    func bankRows(wholeAccount: Bool, amount: Int64) async throws {
        let pair = UUID()
        let removed = side(card, -amount, pair: pair, fingerprint: "h:1")
        var saved = side(other, amount, pair: pair, batch: UUID(), fingerprint: "h:2")
        saved.originalAmount = Money(minorUnits: amount / 2, currency: .eur)
        try await transactions.save([removed, saved])

        try await delete(removed, wholeAccount: wholeAccount)
        let remaining = try await transactions.transactions(TransactionQuery())
        let restored = try #require(remaining.first)
        #expect(remaining.count == 1)
        #expect(restored.id == saved.id && restored.transferPairID == nil)
        #expect(restored.kind == (amount < 0 ? .expense : .income))
        #expect(restored.amount == saved.amount && restored.originalAmount == saved.originalAmount)
        #expect(restored.note == saved.note && restored.importBatchID == saved.importBatchID)
        #expect(restored.fingerprint == saved.fingerprint)
        #expect(try await transactions.fingerprints(accountID: card.id) == ["h:1"])
    }

    @Test("Удаление ручного перевода убирает обе стороны, не затрагивая другие пары", arguments: [false, true])
    func manualPair(wholeAccount: Bool) async throws {
        let pair = UUID(), untouched = UUID()
        let removed = side(card, -500, pair: pair, source: .manual)
        let first = side(other, -200, pair: untouched)
        let second = side(wallet, 200, pair: untouched, source: .manual)
        try await transactions.save([removed, side(other, 500, pair: pair, source: .manual), first, second])

        try await delete(removed, wholeAccount: wholeAccount)
        let remaining = try await transactions.transactions(TransactionQuery())
        #expect(Set(remaining.map(\.id)) == [first.id, second.id])
        #expect(remaining.allSatisfy { $0.transferPairID == untouched && $0.kind == .transfer })
    }

    @Test("Удаление ручного перевода не оставляет второй счёт с переполненным остатком",
          arguments: [false, true])
    func overflowOnPartner(wholeAccount: Bool) async throws {
        var changed = other
        changed.openingBalance.minorUnits = .max
        try await accounts.save(changed)
        let pair = UUID()
        let incoming = side(card, 1, pair: pair, source: .manual)
        let outgoing = side(other, -1, pair: pair, source: .manual)
        try await transactions.save([incoming, outgoing, side(other, 1, pair: nil)])
        let before = try await transactions.transactions(TransactionQuery())
        await #expect(throws: MoneyError.outOfRange) { try await delete(incoming, wholeAccount: wholeAccount) }
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        #expect(try await accounts.deletedAccountIDs().isEmpty)
    }

    @Test("При переносе расхода прежний счёт также должен сохранить допустимый остаток")
    func overflowOnMove() async throws {
        var changed = card
        changed.openingBalance.minorUnits = .max
        try await accounts.save(changed)
        var expense = side(card, -1, pair: nil, source: .manual)
        try await transactions.save([expense, side(card, 1, pair: nil)])
        let before = try await transactions.transactions(TransactionQuery())
        expense.accountID = other.id
        await #expect(throws: MoneyError.outOfRange) { try await transactions.save([expense]) }
        #expect(try await transactions.transactions(TransactionQuery()) == before)
    }

    @Test("Ручная операция, связанная при импорте, и банковская строка самостоятельны", arguments: [false, true])
    func mixedPair(deleteManual: Bool) async throws {
        let pair = UUID()
        let manual = side(wallet, 500, pair: pair, source: .manual)
        let imported = side(card, -500, pair: pair, fingerprint: "h:bank")
        try await transactions.save([manual, imported])

        try await transactions.delete(deleteManual ? manual.id : imported.id)
        let remaining = try await transactions.transactions(TransactionQuery())
        #expect(remaining.map(\.id) == [deleteManual ? imported.id : manual.id])
        #expect(remaining.first?.kind == (deleteManual ? .expense : .income))
        #expect(remaining.first?.transferPairID == nil)
    }

    @Test("Только созданная для снятия запись наличных удаляется вместе с банковской",
          arguments: [false, true], [false, true])
    func cash(wholeAccount: Bool, deleteWallet: Bool) async throws {
        let pair = UUID(), batch = UUID()
        let bank = side(card, -500, pair: pair, batch: batch, fingerprint: "h:bank")
        let cash = side(wallet, 500, pair: pair, batch: batch, fingerprint: "cash:h:bank")
        try await transactions.save([bank, cash])

        try await delete(deleteWallet ? cash : bank, wholeAccount: wholeAccount)
        let remaining = try await transactions.transactions(TransactionQuery())
        if deleteWallet {
            #expect(remaining.map(\.id) == [bank.id])
            #expect(remaining.first?.kind == .expense && remaining.first?.transferPairID == nil)
        } else {
            #expect(remaining.isEmpty)
        }
        #expect(try await transactions.fingerprints(accountID: wallet.id) == ["cash:h:bank"])
        #expect(try await transactions.fingerprints(accountID: card.id) == ["h:bank"])
    }

    @Test("Похожий отпечаток и неоднозначная ручная связь не приводят к лишним удалениям")
    func ambiguousPartners() async throws {
        let cashPair = UUID(), manualPair = UUID(), batch = UUID()
        let cash = side(wallet, 500, pair: cashPair, batch: batch, fingerprint: "cash:h:other")
        let first = side(wallet, 100, pair: manualPair, source: .manual)
        let second = side(other, 100, pair: manualPair, source: .manual)
        try await transactions.save([
            side(card, -500, pair: cashPair, batch: batch, fingerprint: "h:bank"), cash,
            side(card, -100, pair: manualPair, source: .manual), first, second,
        ])

        try await accounts.delete(card.id)
        let remaining = try await transactions.transactions(TransactionQuery())
        #expect(Set(remaining.map(\.id)) == [cash.id, first.id, second.id])
        #expect(remaining.allSatisfy { $0.transferPairID == nil && $0.kind == .income })
    }

    @Test("Прежний одиночный перевод восстанавливается, повторное удаление и откат не разрывают новую пару",
          arguments: [false, true])
    func previousTransfer(wholeAccount: Bool) async throws {
        let saved = side(other, -500, pair: nil, fingerprint: "h:original")
        try await transactions.save([saved])
        let pair = UUID()
        let batch = ImportBatch(id: UUID(), accountID: card.id, bankName: "Банк", fileName: "1", transactionCount: 1)
        let removed = side(card, 500, pair: pair, batch: batch.id, fingerprint: "h:1")
        let link = TransferLink(transactionID: saved.id, pairID: pair)
        try await imports.commitImport(batch: batch, accounts: [], transactions: [removed], links: [link])

        try await delete(removed, wholeAccount: wholeAccount)
        let restored = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(restored.id == saved.id && restored.kind == .transfer && restored.transferPairID == nil)
        let priorCount = try await queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM importPriorTransfers")
        }
        #expect(priorCount == 0)

        // Повторно используем ID пары, чтобы обнаружить даже обращение к старой связи по одному ID.
        let replacement = Account(name: "Другая карта", kind: .card, currency: .byn)
        let next = ImportBatch(id: UUID(), accountID: replacement.id, bankName: "Банк", fileName: "2", transactionCount: 1)
        let incoming = side(replacement, 500, pair: pair, batch: next.id, fingerprint: "h:2")
        try await imports.commitImport(batch: next, accounts: [replacement], transactions: [incoming], links: [link])
        try await delete(removed, wholeAccount: wholeAccount)
        #expect(try await imports.rollback(batch.id).isEmpty)
        let linked = try await transactions.transactions(TransactionQuery())
        #expect(Set(linked.map(\.id)) == [saved.id, incoming.id])
        #expect(linked.allSatisfy { $0.transferPairID == pair && $0.kind == .transfer })
        let released = try await imports.rollback(next.id)
        #expect(released.map(\.id) == [saved.id])
        #expect(released.first?.kind == .transfer && released.first?.transferPairID == nil)
    }

    @Test("Откат после удаления в старой версии с повторным открытием базы и без него",
          arguments: [false, true], [false, true])
    func rollbackLegacyDeletion(wasTransfer: Bool, reopen: Bool) async throws {
        var saved = side(other, -500, pair: nil, fingerprint: "h:saved")
        if !wasTransfer { saved.kind = .expense }
        try await transactions.save([saved])
        let pair = UUID()
        let batch = ImportBatch(id: UUID(), accountID: card.id, bankName: "Банк", fileName: "1", transactionCount: 1)
        let removed = side(card, 500, pair: pair, batch: batch.id, fingerprint: "h:removed")
        try await imports.commitImport(
            batch: batch, accounts: [], transactions: [removed],
            links: [TransferLink(transactionID: saved.id, pairID: pair)]
        )
        // До #17 удаление меняло только даты, оставляя идентификатор пары на обеих строках.
        try await queue.write { db in
            try db.execute(sql: "UPDATE transactions SET deletedAt = ?, updatedAt = ? WHERE id = ?",
                           arguments: [Date.now, Date.now, removed.id.rawValue])
        }

        if reopen {
            _ = try AppDatabase(queue)
            let priorCount = try await queue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM importPriorTransfers")
            }
            #expect(priorCount == 0)
            #expect(try await transactions.fingerprints(accountID: card.id) == ["h:removed"])
        }
        let released = try await imports.rollback(batch.id)
        #expect(released.map(\.id) == (reopen ? [] : [saved.id]))
        let remaining = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(remaining.id == saved.id && remaining.kind == saved.kind && remaining.transferPairID == nil)
        #expect(try await transactions.fingerprints(accountID: card.id).isEmpty)
        #expect(try await transactions.fingerprints(accountID: other.id) == ["h:saved"])
        #expect(try await imports.rollback(batch.id).isEmpty)
        let linked = try await queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM transactions WHERE transferPairID IS NOT NULL")
        }
        #expect(linked == 0)
    }

    @Test("Восстановление копии со старой парой исправляет её до перезапуска")
    func repairOnRestore() async throws {
        let pair = UUID()
        var removed = side(card, -500, pair: pair, fingerprint: "h:removed")
        removed.deletedAt = .now
        let credit = side(other, 500, pair: pair, fingerprint: "h:credit")
        try await transactions.save([removed, credit])

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("legacy-\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try DatabaseQueue(path: url.path)
        try queue.backup(to: source)
        try source.close()

        let target = try AppDatabase.inMemory()
        try await GRDBBackupService(database: target).restoreBackup(from: url)
        let restored = try await GRDBTransactionRepository(database: target).transactions(TransactionQuery())
        #expect(restored.map(\.id) == [credit.id])
        #expect(restored.first?.kind == .income && restored.first?.transferPairID == nil)
    }

    @Test("Открытие базы исправляет старые связи один раз, не затрагивая новую пару с тем же ID")
    func repairLegacyPairs() async throws {
        let broken = UUID(), reused = UUID()
        var removed = side(card, -500, pair: broken, fingerprint: "h:removed")
        removed.deletedAt = .now
        let credit = side(other, 500, pair: broken, fingerprint: "h:credit")
        var orphan = side(other, -200, pair: UUID(), fingerprint: "h:orphan")
        orphan.merchantRaw = "Payment From Client Contract"
        orphan.transferDeclined = true
        var stale = side(card, -300, pair: reused, fingerprint: "h:old")
        stale.deletedAt = .now
        let first = side(other, -300, pair: reused)
        let second = side(wallet, 300, pair: reused)
        try await transactions.save([removed, credit, orphan, stale, first, second])

        _ = try AppDatabase(queue)
        let repaired = try await transactions.transactions(TransactionQuery())
        #expect(Set(repaired.map(\.id)) == [credit.id, orphan.id, first.id, second.id])
        let income = try #require(repaired.first { $0.id == credit.id })
        #expect(income.kind == .income && income.transferPairID == nil)
        #expect(income.note == credit.note && income.fingerprint == credit.fingerprint)
        let expense = try #require(repaired.first { $0.id == orphan.id })
        #expect(expense.kind == .expense && expense.transferPairID == nil && expense.transferDeclined)
        #expect(repaired.filter { $0.transferPairID == reused && $0.kind == .transfer }.count == 2)
        #expect(try await transactions.fingerprints(accountID: card.id) == ["h:removed", "h:old"])

        _ = try AppDatabase(queue)
        #expect(try await transactions.transactions(TransactionQuery()) == repaired)
        let linked = try await queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM transactions WHERE transferPairID IS NOT NULL")
        }
        #expect(linked == 2)
    }

    @Test("При ошибке восстановления зависимых сторон все изменения откатываются")
    func atomicLegacyRepair() async throws {
        let cashPair = UUID(), manualPair = UUID(), batch = UUID()
        var bank = side(card, -500, pair: cashPair, batch: batch, fingerprint: "h:bank")
        var manual = side(card, -200, pair: manualPair, source: .manual)
        bank.deletedAt = .now
        manual.deletedAt = .now
        let cash = side(wallet, 500, pair: cashPair, batch: batch, fingerprint: "cash:h:bank")
        let partner = side(other, 200, pair: manualPair, source: .manual)
        try await transactions.save([bank, manual, cash, partner])

        // Ошибка при очистке старых ссылок, когда зависимые строки уже обработаны.
        try await queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER rejectRepair BEFORE UPDATE OF transferPairID ON transactions
                WHEN OLD.deletedAt IS NOT NULL
                BEGIN SELECT RAISE(ABORT, 'Ошибка восстановления'); END
                """)
        }
        #expect(throws: DatabaseError.self) { _ = try AppDatabase(queue) }
        let unchanged = try await transactions.transactions(TransactionQuery())
        #expect(Set(unchanged.map(\.id)) == [cash.id, partner.id])
        #expect(Set(unchanged.compactMap(\.transferPairID)) == [cashPair, manualPair])

        try await queue.write { db in try db.execute(sql: "DROP TRIGGER rejectRepair") }
        _ = try AppDatabase(queue)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
        #expect(try await transactions.fingerprints(accountID: wallet.id) == ["cash:h:bank"])
    }

    @Test("При удалении счёта его внутренние переводы исчезают, а внешние строки сохраняются")
    func severalPairs() async throws {
        let internalPair = UUID(), outgoing = UUID(), incoming = UUID()
        let credit = side(other, 200, pair: outgoing, fingerprint: "h:in")
        let debit = side(other, -400, pair: incoming, fingerprint: "h:out")
        try await transactions.save([
            side(card, -100, pair: internalPair), side(card, 100, pair: internalPair),
            side(card, -200, pair: outgoing), credit, side(card, 400, pair: incoming), debit,
        ])

        try await accounts.delete(card.id)
        let remaining = try await transactions.transactions(TransactionQuery())
        #expect(remaining.count == 2 && remaining.allSatisfy { $0.transferPairID == nil })
        #expect(remaining.first { $0.id == credit.id }?.kind == .income)
        #expect(remaining.first { $0.id == debit.id }?.kind == .expense)
        let detached = try await queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM transactions WHERE deletedAt IS NOT NULL AND transferPairID IS NULL")
        }
        #expect(detached == 4)
    }

    @Test("Откат после удаления счёта не возвращает на него холд вместо удалённого перевода")
    func rollbackAfterDeletingAccount() async throws {
        let batch = ImportBatch(id: UUID(), accountID: card.id, bankName: "Банк", fileName: "1", transactionCount: 1)
        var hold = side(card, -500, pair: nil, fingerprint: "ph:1")
        hold.kind = .expense
        hold.isPending = true
        let pair = UUID()
        var saved = side(other, 500, pair: nil, fingerprint: "h:2")
        saved.kind = .income
        try await transactions.save([hold, saved])
        let posted = side(card, -500, pair: pair, batch: batch.id, fingerprint: "h:1")
        try await imports.commitImport(
            batch: batch, accounts: [], transactions: [posted],
            links: [TransferLink(transactionID: saved.id, pairID: pair)], supersededHolds: [hold.id]
        )

        try await accounts.delete(card.id)
        #expect(try await imports.rollback(batch.id).isEmpty)
        let remaining = try await transactions.transactions(TransactionQuery())
        #expect(remaining.map(\.id) == [saved.id])
        #expect(remaining.first?.kind == .income && remaining.first?.transferPairID == nil)
    }

    @Test("Временно скрытый холд не возвращает разорванную пару при откате", arguments: [false, true])
    func supersededPartner(deleteHoldAccount: Bool) async throws {
        // Планировщик пропускает холды, но в сохранённых данных связь возможна.
        let pair = UUID()
        let posted = side(card, -500, pair: pair, fingerprint: "h:1")
        var hold = side(other, 500, pair: pair, fingerprint: "ph:2")
        hold.isPending = true
        try await transactions.save([posted, hold])
        let batch = ImportBatch(id: UUID(), accountID: other.id, bankName: "Банк", fileName: "1", transactionCount: 0)
        try await imports.commitImport(
            batch: batch, accounts: [], transactions: [], links: [], supersededHolds: [hold.id]
        )

        _ = try AppDatabase(queue)
        let visible = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(visible.id == posted.id && visible.transferPairID == pair)
        if deleteHoldAccount {
            try await accounts.delete(other.id)
        } else {
            try await transactions.delete(posted.id)
            #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
        }
        try await imports.rollback(batch.id)
        let remaining = try await transactions.transactions(TransactionQuery())
        #expect(remaining.map(\.id) == [deleteHoldAccount ? posted.id : hold.id])
        #expect(remaining.first?.kind == (deleteHoldAccount ? .expense : .income))
        #expect(remaining.first?.transferPairID == nil)
    }

    @Test("Ошибка удаления откатывает изменения счёта и обеих сторон")
    func atomicDeletion() async throws {
        let pair = UUID()
        try await transactions.save([side(card, -500, pair: pair), side(other, 500, pair: pair)])
        try await queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER rejectDeletion BEFORE UPDATE OF deletedAt ON transactions
                WHEN NEW.deletedAt IS NOT NULL
                BEGIN SELECT RAISE(ABORT, 'Ошибка удаления'); END
                """)
        }
        await #expect(throws: DatabaseError.self) {
            try await accounts.delete(card.id)
        }
        #expect(try await accounts.deletedAccountIDs().isEmpty)
        let remaining = try await transactions.transactions(TransactionQuery())
        #expect(remaining.count == 2)
        #expect(remaining.allSatisfy { $0.transferPairID == pair && $0.kind == .transfer })
    }
}
