import Domain
import Foundation
import Persistence
import StatementImport
import Testing

@Test("После удаления зачисления покупка валюты остаётся переводом при любом порядке импорта",
      arguments: [false, true], [false, true])
func currencyTransferDeletion(creditFirst: Bool, rollback: Bool) async throws {
    let database = try AppDatabase.inMemory()
    let transactions = GRDBTransactionRepository(database: database)
    let imports = GRDBImportRepository(database: database)
    let bank = BankInfo(id: "test.bank", name: "Банк", country: "BY")
    let rubles = Account(name: "Рубли", kind: .card, currency: .byn)
    let dollars = Account(name: "Доллары", kind: .card, currency: .usd)
    let day = Date(timeIntervalSince1970: 1_000)
    let credit = ParsedRow(bookedAt: day, amount: Money(minorUnits: 10_000, currency: .usd),
                           description: "Поступление на контракт клиента")
    let debit = ParsedRow(bookedAt: day, amount: Money(minorUnits: -30_000, currency: .byn),
                          originalAmount: Money(minorUnits: -10_000, currency: .usd),
                          description: "Payment From Client Contract")
    let rows = creditFirst ? [(credit, dollars), (debit, rubles)] : [(debit, rubles), (credit, dollars)]
    for (row, account) in rows {
        let plan = ImportPlanner.plan(
            statement: ParsedStatement(accountHint: AccountHint(currency: account.currency), rows: [row]),
            bank: bank, account: account, isNewAccount: true, existingFingerprints: [],
            existingAccounts: [], earliestTransactionDate: nil,
            recentTransactions: try await transactions.transactions(TransactionQuery()), walletName: "Наличные"
        )
        let batch = ImportBatch(id: plan.batchID, accountID: account.id, bankName: bank.name,
                                fileName: account.name, transactionCount: 1)
        try await imports.commitImport(batch: batch, accounts: plan.accountsToSave,
                                       transactions: plan.transactionsToSave, links: plan.transferLinks)
    }
    let paired = try await transactions.transactions(TransactionQuery())
    let incoming = try #require(paired.first { $0.accountID == dollars.id })
    let pair = try #require(incoming.transferPairID)
    #expect(paired.count == 2 && paired.allSatisfy { $0.transferPairID == pair })
    if rollback {
        try await imports.rollback(try #require(incoming.importBatchID))
    } else {
        try await transactions.delete(incoming.id)
    }

    let remaining = try await transactions.transactions(TransactionQuery())
    let purchase = try #require(remaining.first)
    #expect(remaining.count == 1 && purchase.accountID == rubles.id)
    #expect(purchase.amount == debit.amount && purchase.originalAmount == debit.originalAmount)
    #expect(purchase.kind == .transfer && purchase.transferPairID == nil)
}
