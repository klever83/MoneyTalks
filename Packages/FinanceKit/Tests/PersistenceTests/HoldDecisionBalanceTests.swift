import Categorization
import Domain
import Foundation
@testable import Persistence
import Testing

extension CategoryEvidenceTests {
    @Test("Переполнение отменяет правку вместе с правилом, допустимая правка сохраняет MCC холда")
    func decisionAtBalanceLimit() async throws {
        let db = try AppDatabase.inMemory()
        let transactions = GRDBTransactionRepository(database: db)
        let rules = GRDBCategoryRuleRepository(database: db)
        var account = card
        account.openingBalance.minorUnits = -Int64.max + 100
        try await GRDBAccountRepository(database: db).save(account)
        var posted = purchase("LUNA", category: groceries, locked: true)
        posted.retainHoldMCC(5812)
        try await transactions.save([posted])
        let original = try #require(try await transactions.transactions(TransactionQuery()).first)
        var change = original
        change.categoryID = gifts
        change.amount.minorUnits = -101
        let rule = try #require(AlwaysRule.make(for: change, categoryID: gifts, existing: []))

        await #expect(throws: MoneyError.outOfRange) {
            try await transactions.save([change], with: rule)
        }
        #expect(try await rules.rules().isEmpty)
        #expect(try await transactions.transactions(TransactionQuery()) == [original])

        change.amount = original.amount
        try await transactions.saveReview([change], replacing: [original], rule: rule)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.categoryID == gifts && saved.categoryLocked)
        #expect(saved.mcc == nil && saved.confirmedHoldMCC == 5812)
        #expect(try await rules.rules() == [rule])
        var target = purchase("LUNA")
        target.accountID = Account.ID()
        #expect(try await RuleBasedTransactionCategorizer(repository: rules).categorize([target]) == [target])
    }

    @Test("Смена одной точности при ответе за холд сохраняет или отменяет всё решение вместе с правилом",
          arguments: [false, true])
    func reviewAtDifferentPrecision(exact: Bool) async throws {
        let db = try AppDatabase.inMemory()
        let accounts = GRDBAccountRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let rules = GRDBCategoryRuleRepository(database: db)
        try await accounts.save(card)
        var posted = purchase("LUNA", category: groceries, locked: true)
        posted.amount.minorUnits = exact ? -100 : -101
        posted.fingerprint = "h:purchase"
        posted.retainHoldMCC(5812, merchantRaw: "Lu Na")
        try await transactions.save([posted])
        let original = try #require(try await transactions.transactions(TransactionQuery()).first)

        // Код и число минимальных единиц прежние. В точности счёта только
        // −0,100 BYN даёт целое число копеек, а −0,101 BYN должно отменить ответ.
        var answer = original
        answer.amount.currency = Currency(code: "BYN", minorUnitDigits: 3)
        answer.categoryID = gifts
        let rule = try #require(AlwaysRule.make(for: answer, categoryID: gifts, existing: []))
        if exact {
            try await transactions.saveReview([answer], replacing: [original], rule: rule)
        } else {
            await #expect(throws: MoneyError.outOfRange) {
                try await transactions.saveReview([answer], replacing: [original], rule: rule)
            }
        }
        let stored = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(stored.categoryID == (exact ? gifts : groceries) && stored.categoryLocked)
        #expect(stored.amount == (exact ? answer.amount : original.amount))
        #expect(stored.holdDecisionSource?.merchantRaw == "Lu Na" && stored.confirmedHoldMCC == 5812)
        #expect(stored.fingerprint == posted.fingerprint)
        let expectedRules: [CategoryRule] = exact ? [rule] : []
        #expect(try await rules.rules() == expectedRules)
        var balances = accounts.observeBalances().makeAsyncIterator()
        let balance = try await balances.next()?[card.id]
        #expect(balance == Money(minorUnits: exact ? -10 : -101, currency: .byn))
        if !exact { #expect(stored == original) }
    }

    @Test("Сначала заменяем холд, затем проверяем остаток с учётом всех партий и исправления")
    func holdReplacementAtBalanceLimit() async throws {
        let db = try AppDatabase.inMemory()
        let accounts = GRDBAccountRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let imports = GRDBImportRepository(database: db)
        var account = card
        account.openingBalance.minorUnits = -Int64.max + 100
        let first = ImportBatch(id: UUID(), accountID: card.id, bankName: "Банк", fileName: "Холд",
                                fileHash: "hold", importedAt: date, transactionCount: 1)
        var hold = purchase("ATM LUNA", category: gifts, locked: true)
        hold.isPending = true
        hold.mcc = 5812
        hold.originalAmount = Money(minorUnits: -30, currency: .usd)
        hold.fingerprint = "ph:luna"
        hold.importBatchID = first.id
        try await imports.commitImport(batch: first, accounts: [account], transactions: [hold], links: [])
        let original = try await transactions.transactions(TransactionQuery())
        let period = DateInterval(start: date, duration: 86_400)
        let hash = "posting"
        let second = ImportBatch(id: UUID(), accountID: card.id, bankName: "Банк", fileName: "Проведение",
                                 fileHash: hash, period: period, importedAt: period.end, transactionCount: 1)
        var posted = hold
        posted.id = FinanceTransaction.ID()
        posted.isPending = false
        posted.mcc = nil
        posted.retainHoldMCC(hold.mcc)
        posted.fingerprint = "h:luna"
        posted.importBatchID = second.id
        posted.amount.minorUnits = -101
        await #expect(throws: MoneyError.outOfRange) {
            try await imports.commitImport(batch: second, accounts: [], transactions: [posted],
                                           links: [], supersededHolds: [hold.id])
        }
        #expect(try await imports.batches(fileHash: hash).isEmpty)
        #expect(try await transactions.transactions(TransactionQuery()) == original)
        #expect(try await transactions.fingerprints(accountID: card.id) == ["ph:luna"])

        // Промежуточный итог с обеими строками за пределами диапазона, конечный допустим.
        posted.amount.minorUnits = -99
        try await imports.commitImport(batch: second, accounts: [], transactions: [posted],
                                       links: [], supersededHolds: [hold.id])
        let saved = try await transactions.transactions(TransactionQuery())
        try #require(saved.count == 1 && saved[0].id == posted.id)
        #expect(saved[0].confirmedHoldMCC == 5812 && saved[0].mcc == nil)
        let fingerprints = try await transactions.fingerprints(accountID: card.id)
        #expect(fingerprints == ["h:luna", "ph:luna"])

        // У ручного счёта исправление подтверждается исходной партией этого файла.
        let loaded = try await accounts.observeAccounts().first { _ in true }
        let current = try #require(loaded?.first)
        let snapshot = ImportSnapshot(account: current, fingerprints: fingerprints, earliest: date,
                                      relatedAccounts: [], supersededHolds: [], openingBalanceRows: Set(saved))
        var corrected = current
        corrected.openingBalance.minorUnits -= 1
        let correction = ImportBatch(
            id: UUID(), accountID: card.id, bankName: second.bankName, fileName: second.fileName,
            fileHash: hash, period: period, importedAt: period.end.addingTimeInterval(60),
            transactionCount: 0, duplicateCount: 1, previousOpeningBalanceMinor: current.openingBalance.minorUnits,
            appliedOpeningBalanceMinor: corrected.openingBalance.minorUnits
        )
        // Даже подтверждённая замена холда не позволяет исправить остаток
        // без снимка всех партий того же файла.
        await #expect(throws: ImportCommitError.stalePreview) {
            try await imports.commitImport(batch: correction, accounts: [corrected], transactions: [],
                                           links: [], supersededHolds: [], snapshot: snapshot)
        }
        var reviewed = snapshot
        reviewed.file = try await imports.fileSnapshot(fileHash: hash)
        try await imports.commitImport(batch: correction, accounts: [corrected], transactions: [],
                                       links: [], supersededHolds: [], snapshot: reviewed)
        let batches = try await imports.batches(fileHash: hash)
        #expect(batches.map(\.id) == [correction.id, second.id])
        #expect(ImportBatch.confirmsSource(in: batches, bankName: second.bankName, accountID: card.id, rows: Set(saved)))

        // Возврат прежней суммы холда теперь переполнил бы остаток на одну копейку.
        await #expect(throws: MoneyError.outOfRange) { try await imports.rollback(second.id) }
        #expect(try await imports.batches(fileHash: hash) == batches)
        #expect(try await transactions.transactions(TransactionQuery()) == saved)
        #expect(try await transactions.fingerprints(accountID: card.id) == fingerprints)
        try await imports.rollback(correction.id)
        try await imports.rollback(second.id)
        let restored = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(restored.id == hold.id && restored.isPending && restored.categoryLocked && restored.mcc == 5812)
        #expect(try await imports.batches(fileHash: hash).isEmpty)

        // Повтор активирует прежнюю строку проведения через UPDATE с триггером v16.
        var retry = second
        retry.id = UUID()
        posted.importBatchID = retry.id
        try await imports.commitImport(batch: retry, accounts: [], transactions: [posted],
                                       links: [], supersededHolds: [hold.id])
        let repeated = try await transactions.transactions(TransactionQuery())
        try #require(repeated.count == 1 && repeated[0].id == posted.id)
        #expect(repeated[0].mcc == nil && repeated[0].confirmedHoldMCC == 5812)
        #expect(repeated[0].categoryID == gifts && repeated[0].categoryLocked)
        #expect(try await imports.batches(fileHash: hash).map(\.id) == [retry.id])
    }
}
