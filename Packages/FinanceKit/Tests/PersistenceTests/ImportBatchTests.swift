import Domain
import Foundation
import Persistence
import Testing

@Suite("Партии импорта")
struct ImportBatchTests {
    let database: AppDatabase
    let accounts: GRDBAccountRepository
    let transactions: GRDBTransactionRepository
    let imports: GRDBImportRepository

    init() throws {
        database = try AppDatabase.inMemory()
        accounts = GRDBAccountRepository(database: database)
        transactions = GRDBTransactionRepository(database: database)
        imports = GRDBImportRepository(database: database)
    }

    func firstValue<T>(_ stream: AsyncThrowingStream<T, any Error>) async throws -> T? {
        for try await value in stream { return value }
        return nil
    }

    @Test("Откат с остатком в долях копейки сохраняет партию и обе операции")
    func rollbackFractionalBalance() async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let batch = ImportBatch(id: UUID(), accountID: card.id, bankName: "Банк", fileName: "Тест", transactionCount: 1)
        let date = Date(timeIntervalSince1970: 1_000)
        var payment = FinanceTransaction(
            accountID: card.id, bookedAt: date, amount: Money(minorUnits: -1, currency: .byn),
            merchantRaw: "Тест", source: .imported, importBatchID: batch.id
        )
        try await imports.commitImport(batch: batch, accounts: [card], transactions: [payment], links: [])
        // Правка и возврат проведены вместе. После удаления партии осталась бы одна тысячная.
        payment.amount.currency = Currency(code: "BYN", minorUnitDigits: 3)
        let refund = FinanceTransaction(
            accountID: card.id, bookedAt: date, amount: Money(minorUnits: 1, currency: payment.amount.currency),
            merchantRaw: "Возврат", source: .manual
        )
        try await transactions.save([payment, refund])
        await #expect(throws: MoneyError.outOfRange) { try await imports.rollback(batch.id) }
        #expect(try await firstValue(imports.observeBatches())?.map(\.id) == [batch.id])
        #expect(try await transactions.transactions(TransactionQuery()).count == 2)
        #expect(try await firstValue(accounts.observeBalances())?[card.id] == .zero(.byn))
    }

    @Test("Откат второй выписки возвращает покупке валюты её исходный тип перевода без пары")
    func rollbackCurrencyPurchase() async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let usd = Account(name: "Доллары", kind: .card, currency: .usd)
        try await accounts.save(card)
        let out = FinanceTransaction(accountID: card.id, bookedAt: .now, amount: Money(minorUnits: -30000, currency: .byn),
                                     merchantRaw: "Payment From Client Contract", kind: .transfer, source: .imported)
        try await transactions.save([out])
        let batch = ImportBatch(id: UUID(), accountID: usd.id, bankName: "Банк", fileName: "test", transactionCount: 1)
        let pair = UUID()
        let income = FinanceTransaction(accountID: usd.id, bookedAt: .now, amount: Money(minorUnits: 10000, currency: .usd),
                                        merchantRaw: "Перевод", kind: .transfer, transferPairID: pair, source: .imported, importBatchID: batch.id)
        try await imports.commitImport(batch: batch, accounts: [usd], transactions: [income],
                                       links: [TransferLink(transactionID: out.id, pairID: pair)])
        let restored = try #require(try await imports.rollback(batch.id).first)
        #expect(restored.id == out.id && restored.kind == .transfer && restored.transferPairID == nil)
        #expect(try await transactions.transactions(TransactionQuery()).first?.kind == .transfer)
    }

    @Test("Откат удаляет операции партии, снимает переводы и возвращает остаток")
    func rollback() async throws {
        // Сохранённое ранее пополнение другого счёта: импорт свяжет его переводом.
        let wallet = Account(name: "Вторая карта", kind: .card, currency: .byn)
        try await accounts.save(wallet)
        let incoming = FinanceTransaction(
            accountID: wallet.id, bookedAt: Date(timeIntervalSince1970: 2_000),
            amount: Money(minorUnits: 5_000, currency: .byn), merchantRaw: "Пополнение", source: .manual
        )
        try await transactions.save([incoming])

        let card = Account(
            name: "Карта", kind: .card, currency: .byn, openingBalance: Money(minorUnits: 90_000, currency: .byn)
        )
        try await accounts.save(Account(id: card.id, name: "Карта", kind: .card, currency: .byn,
                                        openingBalance: Money(minorUnits: 10_000, currency: .byn)))
        let batchID = UUID()
        let pairID = UUID()
        let purchase = FinanceTransaction(
            accountID: card.id, bookedAt: Date(timeIntervalSince1970: 1_000),
            amount: Money(minorUnits: -1_500, currency: .byn), merchantRaw: "Кофе",
            source: .imported, importBatchID: batchID, fingerprint: "h:1"
        )
        let transfer = FinanceTransaction(
            accountID: card.id, bookedAt: Date(timeIntervalSince1970: 2_000),
            amount: Money(minorUnits: -5_000, currency: .byn), merchantRaw: "Перевод", kind: .transfer,
            transferPairID: pairID, source: .imported, importBatchID: batchID, fingerprint: "h:2"
        )
        let batch = ImportBatch(
            id: batchID, accountID: card.id, bankName: "Тестбанк", fileName: "statement.pdf",
            fileHash: "abc", period: DateInterval(start: Date(timeIntervalSince1970: 0), duration: 86_400),
            transactionCount: 2, duplicateCount: 1, previousOpeningBalanceMinor: 10_000
        )
        // Импорт более ранней выписки заменил начальный остаток: 100 → 900.
        try await imports.commitImport(
            batch: batch, accounts: [card], transactions: [purchase, transfer],
            links: [TransferLink(transactionID: incoming.id, pairID: pairID)]
        )

        let listed = try #require(try await firstValue(imports.observeBatches()))
        #expect(listed.map(\.id) == [batchID])
        #expect(listed.first?.period == batch.period && listed.first?.duplicateCount == 1)
        #expect(try await imports.batch(fileHash: "abc")?.id == batchID)
        #expect(try await transactions.transactions(TransactionQuery(accountID: wallet.id)).first?.kind == .transfer)

        let released = try await imports.rollback(batchID)
        #expect(released.map(\.id) == [incoming.id])
        #expect(released.first?.kind == .income && released.first?.categoryID == nil)

        // Остались только операции других выписок, пополнение снова доход.
        let left = try await transactions.transactions(TransactionQuery())
        #expect(left.map(\.id) == [incoming.id])
        #expect(left.first?.kind == .income && left.first?.transferPairID == nil)
        // Отпечатков нет: ту же выписку можно загрузить заново.
        #expect(try await transactions.fingerprints(accountID: card.id).isEmpty)
        #expect(try await firstValue(imports.observeBatches())?.isEmpty == true)
        #expect(try await imports.batch(fileHash: "abc") == nil)
        let balances = try #require(try await firstValue(accounts.observeBalances()))
        #expect(balances[card.id] == Money(minorUnits: 10_000, currency: .byn))

        // Повторный откат ничего не делает.
        #expect(try await imports.rollback(batchID).isEmpty)

        // Ту же выписку можно загрузить заново: идентификаторы операций те же, и сохранение
        // поднимает мягко удалённые строки.
        let again = ImportBatch(
            id: UUID(), accountID: card.id, bankName: "Тестбанк", fileName: "statement.pdf",
            fileHash: "abc", transactionCount: 2
        )
        try await imports.commitImport(batch: again, accounts: [], transactions: [purchase, transfer], links: [])
        #expect(Set(try await transactions.transactions(TransactionQuery(accountID: card.id)).map(\.id)) == [purchase.id, transfer.id])
        #expect(try await transactions.fingerprints(accountID: card.id) == ["h:1", "h:2"])
        #expect(try await imports.batch(fileHash: "abc")?.id == again.id)
        let reloaded = try #require(try await firstValue(accounts.observeBalances()))
        #expect(reloaded[card.id] == Money(minorUnits: 10_000 - 1_500 - 5_000, currency: .byn))
    }

    @Test("Откат не по порядку не портит остаток, поставленный позже")
    func rollbackOutOfOrder() async throws {
        func money(_ minor: Int64) -> Money { Money(minorUnits: minor, currency: .byn) }
        var card = Account(name: "Карта", kind: .card, currency: .byn, openingBalance: money(10_000))
        try await accounts.save(card)
        func importBatch(applying applied: Int64, previous: Int64) async throws -> UUID {
            card.openingBalance = money(applied)
            let id = UUID()
            try await imports.commitImport(
                batch: ImportBatch(
                    id: id, accountID: card.id, bankName: "Тестбанк", fileName: "\(applied).pdf", transactionCount: 0,
                    previousOpeningBalanceMinor: previous, appliedOpeningBalanceMinor: applied
                ),
                accounts: [card], transactions: [], links: []
            )
            return id
        }
        // Сентябрь, затем август: каждая выписка раньше предыдущей и заменяет остаток.
        let september = try await importBatch(applying: 20_000, previous: 10_000)
        let august = try await importBatch(applying: 30_000, previous: 20_000)

        // Откат сентября: остаток уже поставил август, он новее и остаётся.
        try await imports.rollback(september)
        #expect(try await firstValue(accounts.observeBalances())?[card.id] == money(30_000))

        // Откат августа: остаток с его импорта не менялся. Возвращается остаток до обоих импортов,
        // потому что откат сентября передал августу свой прежний.
        try await imports.rollback(august)
        #expect(try await firstValue(accounts.observeBalances())?[card.id] == money(10_000))
    }

    @Test("Партия с хешем требует снимка именно этого файла, даже если история пуста",
          arguments: [nil, "другой файл"] as [String?])
    func missingOrWrongFileSnapshot(hash: String?) async throws {
        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let batch = ImportBatch(id: UUID(), accountID: account.id, bankName: "Банк", fileName: "file.pdf",
                                fileHash: "файл", transactionCount: 0, createdAccount: true)
        var snapshot = ImportSnapshot(account: nil, fingerprints: [], earliest: nil,
                                      relatedAccounts: [], supersededHolds: [])
        if let hash { snapshot.file = try await imports.fileSnapshot(fileHash: hash) }
        await #expect(throws: ImportCommitError.stalePreview) {
            try await imports.commitImport(batch: batch, accounts: [account], transactions: [],
                                           links: [], supersededHolds: [], snapshot: snapshot)
        }
        #expect(try await firstValue(imports.observeBatches())?.isEmpty == true)
        #expect(try await firstValue(accounts.observeAccounts())?.isEmpty == true)
    }

    @Test("Партии удалённого счёта не показываются")
    func deletedAccountBatches() async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        try await imports.commitImport(
            batch: ImportBatch(id: UUID(), accountID: card.id, bankName: "Тестбанк", fileName: "a.pdf", fileHash: "a", transactionCount: 0),
            accounts: [card], transactions: [], links: []
        )
        #expect(try await firstValue(imports.observeBatches())?.count == 1)
        try await accounts.delete(card.id)
        #expect(try await firstValue(imports.observeBatches())?.isEmpty == true)
        // Повторная загрузка того же файла после удаления счёта — не повтор.
        #expect(try await imports.batch(fileHash: "a") == nil)
    }

    @Test("Импорт снимает заменённый холд, откат его возвращает; холд откаченной выписки не воскресает")
    func supersededHolds() async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        try await accounts.save(card)
        func batch(_ id: UUID) -> ImportBatch {
            ImportBatch(id: id, accountID: card.id, bankName: "БНБ", fileName: "\(id).pdf", transactionCount: 1)
        }
        let first = UUID()
        let hold = FinanceTransaction(
            accountID: card.id, bookedAt: Date(timeIntervalSince1970: 1_000),
            amount: Money(minorUnits: -441, currency: .byn), merchantRaw: "SHOP",
            source: .imported, importBatchID: first, fingerprint: "ph:1", isPending: true
        )
        try await imports.commitImport(batch: batch(first), accounts: [], transactions: [hold], links: [])
        // Холд входит в остаток, как и в банковский.
        #expect(try await firstValue(accounts.observeBalances())?[card.id] == Money(minorUnits: -441, currency: .byn))
        #expect(try await transactions.transactions(TransactionQuery(accountID: card.id)).first?.isPending == true)

        let second = UUID()
        let posted = FinanceTransaction(
            accountID: card.id, bookedAt: Date(timeIntervalSince1970: 90_000),
            amount: Money(minorUnits: -441, currency: .byn), merchantRaw: "SHOP",
            source: .imported, importBatchID: second, fingerprint: "h:1"
        )
        try await imports.commitImport(
            batch: batch(second), accounts: [], transactions: [posted], links: [], supersededHolds: [hold.id]
        )
        #expect(try await transactions.transactions(TransactionQuery(accountID: card.id)).map(\.id) == [posted.id])
        #expect(try await firstValue(accounts.observeBalances())?[card.id] == Money(minorUnits: -441, currency: .byn))
        // Отпечаток холда остаётся: повтор первой выписки его не вернёт.
        #expect(try await transactions.fingerprints(accountID: card.id) == ["ph:1", "h:1"])

        // Холд уже снят: второй такой импорт не проходит целиком.
        let third = UUID()
        await #expect(throws: ImportCommitError.transactionChanged) {
            try await imports.commitImport(
                batch: batch(third), accounts: [], transactions: [], links: [], supersededHolds: [hold.id]
            )
        }
        #expect(try await firstValue(imports.observeBatches())?.contains { $0.id == third } == false)

        try await imports.rollback(second)
        let restored = try await transactions.transactions(TransactionQuery(accountID: card.id))
        #expect(restored.map(\.id) == [hold.id] && restored.first?.isPending == true)

        // Снова провели, затем откатили первую выписку и только потом вторую: холд не возвращается.
        let fourth = UUID()
        try await imports.commitImport(
            batch: batch(fourth), accounts: [], transactions: [], links: [], supersededHolds: [hold.id]
        )
        try await imports.rollback(first)
        try await imports.rollback(fourth)
        #expect(try await transactions.transactions(TransactionQuery(accountID: card.id)).isEmpty)
    }
}
