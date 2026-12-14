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
