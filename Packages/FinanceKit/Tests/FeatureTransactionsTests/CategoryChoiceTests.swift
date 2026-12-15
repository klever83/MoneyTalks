import Categorization
import Domain
@testable import FeatureTransactions
import Foundation
import Persistence
import Testing

extension TransactionsViewModelTests {
    @Test("Спорные правила LUNA видны раньше трёх частых категорий при любом порядке сохранения",
          arguments: [false, true])
    func conflictChoices(reverse: Bool) async throws {
        let account = try await cardAccount()
        let purchase = imported("LUNA", account: account)
        let candidates = reverse ? [gifts, groceries] : [groceries, gifts]
        for id in candidates {
            try await rules.save(try #require(AlwaysRule.make(for: purchase, categoryID: id, existing: [])))
        }
        let history = ["cafes", "taxi", "health"].flatMap { key in
            (0..<2).map { _ in
                imported("LUNA", account: account, categoryID: FinanceCategory.systemID(for: key), locked: true)
            }
        }
        try await transactions.save(history + [purchase])
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil { model.review.count == 1 && !model.categories.isEmpty }
        let group = try #require(model.review.quickQueue().first)
        let conflict = try #require(group.conflict)
        #expect(conflict.reason == .categories)
        #expect(Set(conflict.categories) == Set(candidates))
        let visible = model.pickerCategories(isExpense: true).map(\.category)
        let ids = model.review.suggestions(for: group, categories: visible)
        #expect(ids.count == 3 && Set(ids.prefix(2)) == Set(candidates))
        let notice = MerchantConflictNotice(group: group, model: model, conflict: conflict)
        let names = visible.filter { candidates.contains($0.id) }.map(\.displayName)
        #expect(Set(notice.alternatives) == Set(names))

        // Скрытие во время разбора убирает вариант и из пояснения, и из тройки.
        var hidden = try #require(visible.first { $0.id == groceries })
        hidden.isHidden = true
        try await GRDBCategoryRepository(database: database).save(hidden)
        try await waitUntil { model.categories.contains { $0.id == groceries && $0.isHidden } }
        let remaining = model.review.suggestions(for: group, categories: model.categories)
        #expect(remaining.first == gifts && !remaining.contains(groceries) && remaining.count == 3)
        #expect(notice.alternatives == names.filter { $0 != hidden.displayName })

        let before = try await transactions.transactions(TransactionQuery())
        let oldRules = try await rules.rules()
        #expect(before.first { $0.id == purchase.id }?.categoryID == nil)
        #expect(await model.review.assign(group, to: gifts, always: false))
        let after = try await transactions.transactions(TransactionQuery())
        let assigned = try #require(after.first { $0.id == purchase.id })
        #expect(assigned.categoryID == gifts && assigned.categoryLocked)
        #expect(Set(after.filter { $0.id != purchase.id }) == Set(before.filter { $0.id != purchase.id }))
        #expect(try await rules.rules() == oldRules)
    }

    @Test("LUNA +5 без покупки и маркера можно отнести к расходам или исправить выбор превью",
          arguments: [false, true])
    func unmarkedRefundChoice(assigned: Bool) async throws {
        let account = try await cardAccount()
        let batch = ImportBatch(
            id: UUID(), accountID: account.id, bankName: "Тестбанк", fileName: "Синтетика", transactionCount: 1
        )
        var credit = imported("LUNA", account: account, minor: 500, categoryID: assigned ? groceries : nil, locked: assigned)
        credit.importBatchID = batch.id
        try await GRDBImportRepository(database: database).commitImport(
            batch: batch, accounts: [], transactions: [credit], links: []
        )
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil { model.transactions.count == 1 && !model.categories.isEmpty }
        let original = try #require(model.transaction(id: credit.id))
        let initial = TransactionDetailView.CategoryChoice(original, model: model)
        #expect(initial.isCredit && initial.isRefund == assigned)
        #expect(initial.expenseReduction == (assigned ? credit.amount : nil))
        let salary = FinanceCategory.systemID(for: "salary")
        let options = Set(initial.options.map(\.category.id))
        #expect(options.isSuperset(of: [groceries, gifts, salary]))

        var draft = TransactionDetailView.Draft(original)
        draft.categoryID = gifts
        let edited = try #require(draft.applied(to: original))
        let preview = TransactionDetailView.CategoryChoice(edited, model: model)
        #expect(preview.isRefund && preview.expenseReduction == credit.amount)
        #expect(try await transactions.transactions(TransactionQuery()) == [original])
        #expect(await model.save(edited, original: original) == nil)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.amount == credit.amount && saved.kind == .income)
        #expect(saved.categoryID == gifts && saved.categoryLocked && saved.categoryEvidence == nil)
        #expect(try await rules.rules().isEmpty)

        let interval = DateInterval(start: saved.bookedAt.addingTimeInterval(-60), duration: 120)
        let analytics = GRDBAnalyticsRepository(database: database)
        var summaries = analytics.observeSummaries([interval], convertingTo: nil).makeAsyncIterator()
        let summary = try #require(try await summaries.next()?.first)
        #expect(summary.incomeExpense(in: .byn).income.isZero)
        #expect(summary.expenses(in: .byn).first { $0.categoryID == gifts }?.amount == credit.amount.negated)

        // Можно вернуться к доходу или снять категорию без смены знака.
        for id in [salary, nil] {
            draft.categoryID = id
            let receipt = try #require(draft.applied(to: saved))
            let choice = TransactionDetailView.CategoryChoice(receipt, model: model)
            #expect(receipt.amount == credit.amount && !choice.isRefund && choice.expenseReduction == nil)
        }
        let next = imported("LUNA", account: account, minor: 500)
        let categorizer = RuleBasedTransactionCategorizer(repository: rules)
        #expect(try await categorizer.categorize([next]) == [next])
    }

    @Test("Пометка возврата сама не уменьшает расходы, переводы и списания остаются отдельно")
    func refundHintAndOtherSides() async throws {
        let account = try await cardAccount()
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil { !model.categories.isEmpty }
        let marked = imported("Возврат LUNA", account: account, minor: 500)
        let hint = TransactionDetailView.CategoryChoice(marked, model: model)
        #expect(hint.isRefund && hint.expenseReduction == nil)
        let purchase = TransactionDetailView.CategoryChoice(imported("LUNA", account: account), model: model)
        #expect(!purchase.isCredit && !purchase.isRefund && purchase.expenseReduction == nil)
        #expect(!purchase.options.isEmpty && purchase.options.allSatisfy { $0.category.kind == .expense })
        var transfer = marked
        transfer.kind = .transfer
        let excluded = TransactionDetailView.CategoryChoice(transfer, model: model)
        #expect(!excluded.isCredit && !excluded.isRefund && excluded.expenseReduction == nil && excluded.options.isEmpty)
    }

    @Test("Правка возврата без покупки до загрузки каталога не предлагает правило на все поступления")
    func refundBeforeObservation() async throws {
        let account = try await cardAccount()
        let credit = imported("LUNA", account: account, minor: 500)
        try await transactions.save([credit])
        var draft = TransactionDetailView.Draft(credit)
        draft.categoryID = gifts
        let edited = try #require(draft.applied(to: credit))
        #expect(await model.save(edited, original: credit) == nil)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.amount == credit.amount && saved.categoryLocked && saved.categoryID == gifts)
        #expect(try await rules.rules().isEmpty)
    }
}
