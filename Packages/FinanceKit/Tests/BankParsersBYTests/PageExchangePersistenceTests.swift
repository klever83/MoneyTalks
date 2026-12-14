import BankParsersBY
import Domain
import Foundation
import Persistence
import StatementImport
import Testing

@Suite("БНБ • обновление формата на сохранённой истории")
struct PageExchangePersistenceTests {
    @Test("Смена курса, два холда и повторная выписка без валютной суммы", arguments: [0, 60], [false, true])
    func previousHolds(offset: Int, reverse: Bool) async throws {
        // Для покупки в BYN курс не меняется. Для валютной проверяем
        // переоценку ни одной, одной из двух и обеих покупок.
        let euro = Currency(code: "EUR")
        let cases: [(Currency?, Bool, Bool)] = [
            (nil, false, false), (euro, false, false), (euro, true, false),
            (euro, false, true), (euro, true, true),
        ]
        for missing in [0, 1, 2] {
            for (currency, first, second) in cases {
                try await checkHolds(offset: offset, reverse: reverse, currency: currency,
                                     changedFirst: first, changedSecond: second, missing: missing)
            }
        }
    }

    private func checkHolds(
        offset: Int, reverse: Bool, currency: Currency?, changedFirst: Bool, changedSecond: Bool, missing: Int
    ) async throws {
        let scenario = "Валюта \(currency?.code ?? "BYN"), курс 1 \(changedFirst), курс 2 \(changedSecond), без MCC \(missing)"
        let database = try AppDatabase.inMemory()
        let transactions = GRDBTransactionRepository(database: database)
        let imports = GRDBImportRepository(database: database)
        let bank = BankParsersBY.bnb
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        let original = currency.map { Money(minorUnits: -1000, currency: $0) }
        let oldAmount = Money(minorUnits: -3510, currency: .byn)
        let newAmount = Money(minorUnits: -3498, currency: .byn)
        let credit = ParsedRow(bookedAt: date, amount: Money(minorUnits: 1234, currency: .byn), description: "EAST")
        let first = ParsedRow(bookedAt: date, amount: oldAmount, originalAmount: original,
                              description: "SHOP SOUTH", mcc: 5411, isPending: true)
        var second = first
        second.bookedAt.addTimeInterval(Double(offset))
        second.mcc = 5912
        let old = ParsedStatement(accountHint: AccountHint(currency: .byn), rows: [credit, first, second])
        let account = ImportPlanner.proposedAccount(for: old, bank: bank, now: date)
        var initial = ImportPlanner.plan(
            statement: old, bank: bank, account: account, isNewAccount: true, existingFingerprints: [],
            existingAccounts: [], earliestTransactionDate: nil, recentTransactions: [], walletName: "Наличные", now: date
        )
        initial.newTransactions[1].note = "Один"
        initial.newTransactions[2].note = "Два"
        func commit(_ plan: ImportPlan) async throws {
            let batch = ImportBatch(
                id: plan.batchID, accountID: account.id, bankName: bank.name, fileName: "sample.pdf",
                transactionCount: plan.newTransactions.count, duplicateCount: plan.duplicates,
                createdAccount: plan.isNewAccount
            )
            try await imports.commitImport(
                batch: batch, accounts: plan.accountsToSave, transactions: plan.transactionsToSave,
                links: plan.transferLinks, supersededHolds: plan.supersededHolds, snapshot: plan.snapshot
            )
        }
        try await commit(initial)
        var current = old
        current.rows[0].previousPageDescription = credit.description
        current.rows[0].previousPageBreaks = [1]
        current.rows[0].description = "EAST SHOP"
        current.rows[1].previousPageDescription = first.description
        current.rows[1].previousPageBreaks = [1]
        current.rows[1].description = "SOUTH"
        current.rows[1].isPending = false
        current.rows[2].isPending = false
        if changedFirst { current.rows[1].amount = newAmount }
        if changedSecond { current.rows[2].amount = newAmount }
        // У одного проведения банк может не указать MCC. У второго он
        // различает исходные холды, даже при обратном порядке строк.
        if missing > 0 { current.rows[missing].mcc = nil }
        if reverse { current.rows.reverse() }
        func replan(_ statement: ParsedStatement) async throws -> ImportPlan {
            let history = try await transactions.transactions(TransactionQuery())
            var accounts = GRDBAccountRepository(database: database).observeAccounts().makeAsyncIterator()
            let account = try #require(try await accounts.next()?.first)
            return ImportPlanner.plan(
                statement: statement, bank: bank, account: account, isNewAccount: false,
                existingFingerprints: try await transactions.fingerprints(accountID: account.id),
                existingAccounts: [account], earliestTransactionDate: try await transactions.earliestBookedAt(accountID: account.id),
                recentTransactions: [], accountTransactions: history, walletName: "Наличные"
            )
        }
        let posted = try await replan(current)
        #expect(posted.duplicates == 1)
        #expect(posted.replacedHolds.count == 2, "\(scenario)")
        #expect(posted.newTransactions.first { $0.merchantRaw == "SOUTH" }?.note == "Один")
        #expect(posted.newTransactions.first { $0.merchantRaw == "SHOP SOUTH" }?.note == "Два")
        try await commit(posted)
        for index in current.rows.indices { current.rows[index].originalAmount = nil }
        let repeated = try await replan(current)
        #expect(repeated.duplicates == 3)
        #expect(!repeated.hasChanges && repeated.statement.warnings.isEmpty)
        let history = try await transactions.transactions(TransactionQuery())
        #expect(history.count == 3 && history.allSatisfy { !$0.isPending })
        let expected = credit.amount.minorUnits + (changedFirst ? newAmount : oldAmount).minorUnits
            + (changedSecond ? newAmount : oldAmount).minorUnits
        let actual = history.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(actual == expected, "\(scenario)")

        try await imports.rollback(posted.batchID)
        let restored = try await transactions.transactions(TransactionQuery())
        #expect(Set(restored.filter(\.isPending).map(\.id)) == Set(posted.supersededHolds))
        for index in current.rows.indices where current.rows[index].amount.isNegative {
            current.rows[index].originalAmount = original
        }
        let retry = try await replan(current)
        #expect(retry.replacedHolds.count == 2)
        try await commit(retry)
        #expect(try await replan(current).duplicates == 3)
    }
}
