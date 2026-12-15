import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    /// На счёт с другой маской карточную выписку направили явно. Та же
    /// четвёрка цифр в выписке по договору не даёт разрешения их объединить.
    @Test("Подсказка Приора не заменяет сверку холда и не даёт перезаписать черновик",
          arguments: [ImportAccountKey.Source.card, .account], [false, true])
    func priorHeldPayment(source: ImportAccountKey.Source, repriced: Bool) async throws {
        let account = Account(name: "Основной", kind: .current, currency: .byn,
                              bankID: "by.priorbank", maskedNumber: "•• 1122")
        try await accounts.save(account)
        let initial = try await hintPreview(1)
        _ = try await remember(initial, on: account)

        let date = Self.day.addingTimeInterval(3 * 86_400)
        let eur = Money(minorUnits: -1000, currency: .eur)
        let price = Money(minorUnits: -3510, currency: .byn)
        var row = ParsedRow(bookedAt: date, amount: price, description: "LUNA", mcc: 5812, isPending: true)
        row.originalAmount = eur
        let key = ImportDeduplicator.fingerprint(for: row, accountID: account.id, occurrence: 0)
        let pending = FinanceTransaction(
            accountID: account.id, bookedAt: date, amount: price, originalAmount: eur,
            merchantRaw: row.description, mcc: row.mcc, source: .imported, fingerprint: key, isPending: true
        )
        let gifts = FinanceCategory.systemID(for: "gifts")
        let rule = try #require(AlwaysRule.make(for: pending, categoryID: gifts, existing: []))
        try await transactions.save([pending.applying(rule.evidence(userConfirmed: true))])
        let query = TransactionQuery(accountID: account.id)
        let before = try await transactions.transactions(query)
        let hold = try #require(before.first { $0.id == pending.id })

        row.isPending = false
        row.description = "LU NA"
        row.mcc = nil
        if repriced { row.amount.minorUnits = -3498 }
        let other = ParsedRow(bookedAt: date, amount: Money(minorUnits: -195, currency: .byn), description: "NOVA")
        let rows: [ParsedRow] = source == .card ? [other, row] : [row, other]
        let preview = try await hintPreview(3, source: source, rows: rows)
        if source == .account {
            try #require(preview.suggestedAccount == nil && preview.target != .existing(account.id))
            await preview.setTarget(.existing(account.id))
        } else {
            try #require(preview.suggestedAccount?.id == account.id && preview.target == .existing(account.id))
        }
        let plan = try #require(preview.plan)
        try #require(preview.canConfirm)
        let live = try #require(preview.accounts.first { $0.id == account.id })
        if repriced {
            #expect(plan.newTransactions.map(\.merchantRaw) == ["NOVA"])
            #expect(plan.statement.warnings.last?.reason == .ambiguousHolds(count: 1))
            #expect(plan.supersededHolds.isEmpty && plan.duplicates == 0)
            await preview.confirm()
            try #require(preview.phase == .done(imported: 1))
            let saved = try await transactions.transactions(query)
            #expect(saved.contains(hold) && saved.count == before.count + 1)
            #expect(saved.reduce(Int64.zero) { $0 + $1.amount.minorUnits } == -3825)
            let repeated = try await hintPreview(3, source: source, rows: rows)
            #expect(repeated.plan?.duplicates == 1 && repeated.plan?.hasChanges == false)
            #expect(repeated.plan?.statement.warnings.last?.reason == .ambiguousHolds(count: 1))
            return
        }

        // Правка из формы между показом и записью отменяет всю попытку,
        // в том числе согласие запомнить привязку второго формата.
        try #require(plan.replacedHolds == [hold])
        if source == .account {
            preview.setRememberAccount(true, for: account.id, batchID: plan.batchID)
            try #require(preview.rememberAccount)
        }
        var edited = hold
        edited.note = "Сохранено в форме"
        try await transactions.saveFromForm(edited, replacing: hold, in: live)
        await preview.confirm()
        #expect(preview.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        let currentRows = try await transactions.transactions(query)
        try #require(currentRows.count == before.count)
        let current = try #require(currentRows.first { $0.id == hold.id })
        let retry = try await hintPreview(3, source: source, rows: rows)
        if source == .account {
            #expect(retry.suggestedAccount == nil && !retry.rememberAccount)
            await retry.setTarget(.existing(account.id))
        }
        let batch = try #require(retry.plan?.batchID)
        await retry.confirm()
        try #require(retry.phase == .done(imported: 2))
        let postedRows = try await transactions.transactions(query)
        let posted = try #require(postedRows.first { $0.merchantRaw == "LU NA" })
        #expect(posted.note == edited.note && posted.categoryID == gifts)
        #expect(posted.categoryEvidence?.userConfirmed == true && posted.confirmedHoldMCC == 5812)
        #expect(posted.mcc == nil && posted.holdDecisionSource?.merchantRaw == "LUNA")
        await #expect(throws: TransactionReviewError.changed) {
            try await transactions.saveFromForm(edited, replacing: current, in: live)
        }
        #expect(try await transactions.transactions(query) == postedRows)
        _ = try await GRDBImportRepository(database: database).rollback(batch)
        let restored = try await transactions.transactions(query)
        let original = try #require(restored.first { $0.id == hold.id })
        #expect(restored.count == before.count && original.isPending)
        #expect(original.note == edited.note && original.categoryEvidence?.userConfirmed == true)
    }
}
