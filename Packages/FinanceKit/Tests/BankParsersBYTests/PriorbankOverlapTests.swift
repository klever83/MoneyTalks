import BankParsersBY
import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

@MainActor
@Suite("Приорбанк: две выписки об одних платежах")
struct PriorbankOverlapTests {
    /// Шесть вымышленных платежей на 418,34 BYN с учётом начального остатка.
    /// В контракте они совершены 8–9 октября, в выписке по счёту проведены 10-го.
    private func document(_ format: CategoryPDF, in folder: URL, revised: Bool = false) throws -> URL {
        let statement = CategoryStatement(format: format, currency: .byn, set: .holdout,
                                          includeMCC: false, afterReview: false)
        var pdf = statement.pdf()
        if format == .priorAccount {
            for index in pdf.pages[0].indices where ["08.10.2026", "09.10.2026"].contains(pdf.pages[0][index].text) {
                pdf.pages[0][index].text = "10.10.2026"
            }
        }
        if revised {
            for index in pdf.pages[0].indices {
                pdf.pages[0][index].text = pdf.pages[0][index].text.replacingOccurrences(of: "HOTEL LARCH", with: "LARCH INN")
            }
        }
        let url = folder.appendingPathComponent((revised ? "v2-" : "") + statement.fileName)
        try pdf.data().write(to: url)
        return url
    }

    private func wait(for condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    @Test("Оба порядка PDF: пропуск всех шести, один счёт и тот же остаток даже после повтора",
          arguments: [false, true], [false, true])
    func fullOverlap(contractFirst: Bool, remember: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Priorbank-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let card = try document(.priorCard, in: folder)
        let account = try document(.priorAccount, in: folder)
        let second = contractFirst ? account : card
        let db = try AppDatabase.inMemory()
        let accounts = GRDBAccountRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let model = ImportModel(
            registry: ParserRegistry(parsers: [PriorbankParser()]), accounts: accounts, transactions: transactions,
            imports: GRDBImportRepository(database: db), categories: GRDBCategoryRepository(database: db),
            categorizer: RuleBasedTransactionCategorizer(repository: GRDBCategoryRuleRepository(database: db))
        )
        let a = Task { await model.observeAccounts() }
        let b = Task { await model.observeBatches() }
        defer { a.cancel(); b.cancel() }
        await model.open(contractFirst ? card : account)
        try await wait { !model.overlapBlocksImport }
        await model.confirm()
        try #require(model.phase == .done(imported: 6))
        try await wait { model.accounts.count == 1 && model.batches.count == 1 }
        let original = try #require(model.accounts.first)
        let before = try await transactions.transactions(TransactionQuery())
        let balance = [original.id: Money(minorUnits: 41_834, currency: .byn)]
        var initial = accounts.observeBalances().makeAsyncIterator()
        #expect(try await initial.next() == balance)

        await model.open(second)
        try #require(model.target == .new)
        #expect(original.maskedNumber != model.proposedAccount?.maskedNumber)
        #expect(model.overlapBlocksImport)
        let comparing = Task { await model.observePostingMatches() }
        defer { comparing.cancel() }
        try await wait { model.postingCounts.values.first == 6 }
        let previous = try #require(model.postingMatches)
        #expect(previous.groups.isEmpty)
        await model.confirm()
        #expect(model.phase == .preview)

        await model.setTarget(.existing(original.id))
        let watching = Task { await model.observePostingMatches() }
        defer { watching.cancel() }
        try await wait { model.postingMatches != nil }
        let review = try #require(model.postingMatches)
        try #require(review.groups.count == 6 && review.groups.allSatisfy(\.isSinglePair))
        for group in review.groups {
            let lhs = group.incoming[0], rhs = group.saved[0]
            #expect(lhs.bookedAt != rhs.bookedAt && lhs.merchantRaw != rhs.merchantRaw)
            #expect(lhs.amount == rhs.amount && lhs.postedAt == rhs.postedAt)
        }
        await model.setAllSinglePostings(true, reviewID: previous.id)
        #expect(model.postingSelection.isEmpty)
        await model.setAllSinglePostings(true, reviewID: review.id)
        let plan = try #require(model.plan)
        #expect(plan.onlyPostingDecisions && plan.excludedPostings.count == 6)
        #expect(plan.accountsToSave.isEmpty && plan.transactionsToSave.isEmpty && plan.links.isEmpty)
        #expect(model.overlapBlocksImport)
        #expect(model.canRememberAccount && !model.rememberAccount)
        model.setRememberAccount(remember, for: original.id)
        #expect(model.rememberAccount == remember)
        await model.confirm()
        #expect(model.phase == .preview)
        #expect(model.accountSelection?.hint == nil)
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 0))
        try await wait { model.batches.count == 2 }
        #expect(model.batches.first?.transactionCount == 0 && model.batches.first?.duplicateCount == 6)
        #expect(model.accounts == [original])
        #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(before))
        var final = accounts.observeBalances().makeAsyncIterator()
        #expect(try await final.next() == balance)

        await model.open(second)
        #expect(model.target == .existing(original.id))
        #expect(model.plan?.duplicates == 6 && model.plan?.hasChanges == false)
        await model.confirm()
        #expect(model.phase == .preview)
        await model.setTarget(.new)
        model.overlapAccepted = true
        await model.confirm()
        #expect(model.overlapBlocksImport && model.accounts.count == 1)

        // Даже при явно запомненном счёте для изменённого описания нужно новое
        // решение. Без согласия на связь по-прежнему выбираем счёт вручную.
        let changed = try document(contractFirst ? .priorAccount : .priorCard, in: folder, revised: true)
        await model.open(changed)
        #expect(model.suggestedAccount?.id == (remember ? original.id : nil))
        #expect(!model.rememberAccount && model.postingSelection.isEmpty && !model.overlapAccepted)
        try #require(model.target == (remember ? .existing(original.id) : .new))
        if !remember { await model.setTarget(.existing(original.id)) }
        try #require(model.plan?.duplicates == 5 && model.plan?.newTransactions.count == 1)
        let updated = Task { await model.observePostingMatches() }
        defer { updated.cancel() }
        try await wait { model.postingMatches != nil }
        let revision = try #require(model.postingMatches)
        try #require(revision.possibleCount == 1)
        let group = try #require(revision.groups.first)
        #expect(group.incoming.first?.merchantRaw.contains("LARCH INN") == true)
        #expect(group.saved.first?.merchantRaw.contains("HOTEL LARCH") == true)
        #expect(model.postingSelection.isEmpty && model.overlapBlocksImport)
        await model.setAllSinglePostings(true, reviewID: revision.id)
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 0))
        #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(before))
        var unchanged = accounts.observeBalances().makeAsyncIterator()
        #expect(try await unchanged.next() == balance)
        for url in [second, changed] {
            await model.open(url)
            #expect(model.target == .existing(original.id))
            #expect(model.plan?.duplicates == 6 && model.plan?.hasChanges == false)
        }
        if remember {
            let shown = try #require(model.accountSelection)
            let previewID = try #require(model.plan?.batchID)
            await model.checkAccountSelection(for: previewID)
            await model.forgetAccountHint(shown, for: previewID)
            #expect(model.suggestedAccount == nil)
            await model.open(second)
            #expect(model.target == .existing(original.id) && model.suggestedAccount == nil)
            #expect(model.plan?.duplicates == 6 && model.plan?.hasChanges == false)
            #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(before))
        }
    }
}
