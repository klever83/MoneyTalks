import Domain
import Foundation
import StatementImport
import Testing

extension ImportPlannerTests {
    @Test("Повтор кода авторизации не совпадает с банковским кодом, оканчивающимся на #1")
    func manualHoldBankReferences() throws {
        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let period = DateInterval(start: day.addingTimeInterval(-86_400), duration: 45 * 86_400)
        let rows = ["123456", "123456", "123456#1"].map { code in
            ParsedRow(
                bookedAt: day.addingTimeInterval(86_400), amount: Money(minorUnits: -3_498, currency: .byn),
                originalAmount: Money(minorUnits: -1_000, currency: .eur), description: "LU NA",
                mcc: 5812, bankReference: "1800086400/\(code)"
            )
        }
        let input = ParsedStatement(accountHint: AccountHint(currency: .byn), period: period, rows: rows)

        // Без холда планировщик выдаёт те же ID, но не строит словарь спорных строк.
        let plain = ImportPlanner.plan(
            statement: input, bank: bank, account: account, isNewAccount: false,
            existingFingerprints: [], existingAccounts: [account], earliestTransactionDate: nil,
            recentTransactions: [], walletName: "Наличные"
        )
        let ids = plain.newTransactions.map(\.id)
        try #require(ids.count == 3)
        let keys = plain.newTransactions.compactMap(\.fingerprint)
        try #require(Set(ids).count == 3, "Три строки должны иметь разные ID. Отпечатки \(keys)")
        var pending = rows[0]
        pending.description = "LUNA"
        pending.bookedAt = day
        pending.amount = Money(minorUnits: -3_510, currency: .byn)
        pending.bankReference = "1800000000/654321"
        pending.isPending = true
        let history = ImportPlanner.plan(
            statement: ParsedStatement(accountHint: input.accountHint, period: period, rows: [pending]),
            bank: bank, account: account, isNewAccount: false, existingFingerprints: [],
            existingAccounts: [account], earliestTransactionDate: nil, recentTransactions: [], walletName: "Наличные"
        )
        let hold = try #require(history.newTransactions.first)
        func plan(_ prior: [FinanceTransaction], _ choices: [FinanceTransaction.ID: HoldDecision] = [:]) -> ImportPlan {
            ImportPlanner.plan(
                statement: input, bank: bank, account: account, isNewAccount: false,
                existingFingerprints: Set(prior.compactMap(\.fingerprint)), existingAccounts: [account],
                earliestTransactionDate: day, recentTransactions: [], accountTransactions: prior,
                walletName: "Наличные", holdDecisions: choices
            )
        }
        let review = try #require(plan([hold]).holdReview)
        #expect(review.rows.map(\.id) == ids)
        let imported = plan([hold], [ids[0]: .same(hold.id), ids[1]: .separate, ids[2]: .separate])
        #expect(imported.newTransactions.map(\.id) == ids)
        #expect(imported.supersededHolds == [hold.id])
        let repeated = plan(imported.newTransactions)
        #expect(repeated.duplicates == 3 && repeated.transactionsToSave.isEmpty)
    }

    @Test("Старый ключ с решёткой защищает ранее учтённую покупку от повторной записи")
    func manualHoldLegacyNumber() {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        var row = row(-100, "LUNA")
        row.bankReference = "ABC#1"
        let input = ParsedStatement(accountHint: AccountHint(currency: .byn), rows: [row])
        let plan = ImportPlanner.plan(
            statement: input, bank: bank, account: card, isNewAccount: false, existingFingerprints: ["ref:ABC#1"],
            existingAccounts: [card], earliestTransactionDate: nil, recentTransactions: [], walletName: "Наличные"
        )
        #expect(plan.transactionsToSave.isEmpty)
        #expect(plan.statement.warnings.last?.reason == .deferredTransactions(count: 1))
    }
}
