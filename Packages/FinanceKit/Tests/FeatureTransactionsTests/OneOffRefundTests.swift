import Categorization
import Domain
@testable import FeatureTransactions
import Foundation
import Persistence
import SwiftUI
import Testing

extension TransactionsViewModelTests {
    @Test("Зачисление без пары: разовый возврат, смена категории и снятие после повторного открытия")
    func oneOffRefund() async throws {
        let account = try await cardAccount()
        var credit = imported("LUNA", account: account, minor: 500)
        credit.importBatchID = UUID()
        credit.note = "Сохранить заметку"
        try await transactions.save([credit])
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil { model.review.count == 1 && !model.categories.isEmpty }
        let editor = TransactionDetailView(model: model, transactionID: credit.id)
        let period = DateInterval(start: credit.bookedAt.addingTimeInterval(-60), duration: 120)
        let analytics = GRDBAnalyticsRepository(database: database)

        for choice in [groceries, gifts, nil] {
            let original = try await stored(credit)
            var draft = TransactionDetailView.Draft(original, account: account)
            let picker = editor.categoryPicker(
                for: .init(get: { draft }, set: { draft = $0 }), side: model.review.side(of: original)
            )
            try #require(picker.showsOneOffRefunds)
            #expect(picker.isOneOffRefund == (original.categoryID != nil))
            #expect(!draft.oneOffRefund)
            let available = Set(picker.items.map(\.category.id))
            #expect(available.isSuperset(of: [groceries, gifts, FinanceCategory.systemID(for: "salary")]))
            picker.selection = choice
            #expect(picker.isOneOffRefund == (choice != nil))
            let edited = try #require(draft.applied())
            #expect(try await editor.saveChanges(edited, from: draft) == nil)

            let saved = try await stored(credit)
            #expect(saved.amount == credit.amount && saved.kind == .income)
            #expect(saved.categoryID == choice && saved.categoryLocked && saved.categoryEvidence == nil)
            #expect(saved.note == credit.note && saved.merchantRaw == credit.merchantRaw)
            #expect(!UncategorizedReview.isPending(saved))
            #expect(try await rules.rules().isEmpty)
            var summaries = analytics.observeSummaries([period], convertingTo: nil).makeAsyncIterator()
            let summary = try #require(try await summaries.next()?.first)
            let totals = try #require(summary.incomeExpense(in: .byn))
            #expect(totals.expense.minorUnits == (choice == nil ? 0 : -500))
            #expect(totals.income.minorUnits == (choice == nil ? 500 : 0))
        }
    }

    @Test("Разовый возврат не меняет выбор для покупки, дохода с категорией, перевода, холда и распознанного возврата")
    func oneOffRefundScope() async throws {
        let account = try await cardAccount()
        let salary = FinanceCategory.systemID(for: "salary")
        for category in try await GRDBCategoryRepository(database: database).categories() {
            model.didCreateCategory(category)
        }
        var purchase = imported("LUNA", account: account)
        purchase.importBatchID = UUID()
        var credit = imported("LUNA", account: account, minor: 500)
        credit.importBatchID = purchase.importBatchID
        credit.bookedAt = purchase.bookedAt.addingTimeInterval(3600)
        func picker(_ item: FinanceTransaction) -> TransactionCategoryPicker {
            let editor = TransactionDetailView(model: model, transactionID: item.id)
            return editor.categoryPicker(
                for: .constant(.init(item, account: account)), side: model.review.side(of: item)
            )
        }
        #expect(!picker(credit).showsOneOffRefunds)
        model.review.receive([purchase, credit])
        let marked = imported("Возврат LUNA", account: account, minor: 500)
        for item in [purchase, credit, marked] {
            let options = picker(item)
            #expect(!options.showsOneOffRefunds)
            #expect(options.items.allSatisfy { $0.category.kind == .expense })
        }
        let income = imported("LUNA", account: account, minor: 500, categoryID: salary, locked: true)
        #expect(picker(income).items.allSatisfy { $0.category.kind == .income })
        var transfer = imported("LUNA", account: account, minor: 500)
        var hold = transfer
        hold.isPending = true
        transfer.kind = .transfer
        #expect(!picker(hold).showsOneOffRefunds)
        #expect(!picker(transfer).showsOneOffRefunds)
    }

    @Test("Снятие категории, выбор дохода или переход к расходу отменяют разовый возврат")
    func oneOffRefundCancelled() async throws {
        let account = try await cardAccount()
        let credit = imported("LUNA", account: account, minor: 500)
        for category in try await GRDBCategoryRepository(database: database).categories() {
            model.didCreateCategory(category)
        }
        let editor = TransactionDetailView(model: model, transactionID: credit.id)
        var draft = TransactionDetailView.Draft(credit, account: account)
        let picker = editor.categoryPicker(
            for: .init(get: { draft }, set: { draft = $0 }), side: .income
        )
        for choice in [nil, FinanceCategory.systemID(for: "salary")] {
            picker.selection = gifts
            try #require(draft.oneOffRefund)
            picker.selection = choice
            #expect(!draft.oneOffRefund)
        }
        picker.selection = gifts
        draft.isExpense = true
        #expect(!draft.oneOffRefund)
    }

    @Test("При поздней покупке даже смена категории возврата не создаёт предложения правила",
          arguments: [false, true])
    func oneOffRefundLatePurchase(changeCategory: Bool) async throws {
        let account = try await cardAccount()
        var credit = imported("LUNA", account: account, minor: 500)
        credit.importBatchID = UUID()
        try await transactions.save([credit])
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil {
            model.review.isLoaded && model.transaction(id: credit.id) != nil
                && model.account(for: credit) == account && model.categories.contains { $0.id == gifts }
        }
        let original = try #require(model.transaction(id: credit.id))
        let editor = TransactionDetailView(model: model, transactionID: credit.id)
        var draft = TransactionDetailView.Draft(original, account: account)
        let binding = Binding(get: { draft }, set: { draft = $0 })
        let picker = editor.categoryPicker(for: binding, side: model.review.side(of: original))
        try #require(picker.showsOneOffRefunds)
        picker.selection = gifts
        try #require(picker.isOneOffRefund)

        var purchase = imported("LUNA", account: account, minor: -1000)
        purchase.importBatchID = credit.importBatchID
        purchase.bookedAt = credit.bookedAt.addingTimeInterval(-3600)
        try await transactions.save([purchase])
        try await waitUntil {
            model.review.side(of: original) == .expense && model.transactions.count == 2
        }
        let updated = editor.categoryPicker(for: binding, side: model.review.side(of: original))
        #expect(!updated.showsOneOffRefunds && updated.isOneOffRefund)
        if changeCategory { updated.selection = groceries }
        let current = binding.wrappedValue
        let edited = try #require(current.applied())
        try #require(model.transaction(id: credit.id) == original && model.account(for: original) == account)
        #expect(current.oneOffRefund)
        #expect(try await editor.saveChanges(edited, from: current) == nil)
        #expect(try await stored(purchase).categoryID == nil)
        let expected = changeCategory ? groceries : gifts
        #expect(try await stored(credit).categoryID == expected)
        #expect(try await rules.rules().isEmpty)
    }

    @Test("До получения подписки предложение требует видимой категории той же стороны")
    func oneOffRefundRuleCompatibility() async throws {
        let account = try await cardAccount()
        let hidden = FinanceCategory(name: "Скрытая", systemImage: "star", colorHex: "123456",
                                     kind: .income, isHidden: true)
        try await GRDBCategoryRepository(database: database).save(hidden)
        let salary = FinanceCategory.systemID(for: "salary")
        #expect(model.categories.isEmpty)
        for category in [gifts, hidden.id, salary] {
            let credit = imported("LUNA", account: account, minor: 500)
            try await transactions.save([credit])
            let original = try await stored(credit)
            var edited = original
            edited.categoryID = category
            let offer = try await model.save(edited, original: original, account: account)
            #expect(offer?.category.id == (category == salary ? salary : nil))
            #expect(try await stored(credit).categoryID == category)
        }
        #expect(try await rules.rules().isEmpty)
    }
}
