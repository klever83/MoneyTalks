import Categorization
import Domain
@testable import FeatureTransactions
import Foundation
import Persistence
import Testing

extension TransactionsViewModelTests {
    @Test("Создание из пустого списка не назначает категорию до отдельного выбора", arguments: [false, true])
    func categoryCreation(always: Bool) async throws {
        let account = try await cardAccount()
        try await transactions.save([
            imported("LUNA", account: account), imported("LUNA", account: account),
            imported("ORION", account: account)
        ])
        let before = try await transactions.transactions(TransactionQuery())
        let review = model.review
        review.receive(before)
        let group = try #require(review.merchants.first)
        let first = try #require(group.transactions.first)
        let side = try #require(review.side(of: first))
        #expect(side == .expense && group.transactions.count == 2)

        // Без подписки даже первая категоризация должна быть доступна сразу после сохранения.
        #expect(model.pickerCategories(kind: side).isEmpty)
        let form = model.newCategory(kind: side)
        var draft = form.draft
        draft.name = "  Хобби \n"
        #expect(await form.save(draft, onCreated: model.didCreateCategory))
        let choices = model.pickerCategories(kind: side).map(\.category)
        #expect(choices.map(\.id) == [draft.id])
        #expect(choices.first?.name == "Хобби")
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        #expect(try await rules.rules().isEmpty)
        #expect(review.merchants.first?.id == group.id)

        #expect(await review.assign(group, to: draft.id, always: always))
        #expect(review.count == 1)
        let saved = try await transactions.transactions(TransactionQuery())
        let assigned = saved.filter { $0.categoryID == draft.id }
        #expect(Set(assigned.map(\.id)) == Set(group.transactions.map(\.id)))
        #expect(assigned.allSatisfy { $0.categoryLocked == !always })
        #expect(try await rules.rules().map(\.categoryID) == (always ? [draft.id] : []))

        let restarted = TransactionsViewModel(
            transactions: transactions, accounts: accounts, categories: GRDBCategoryRepository(database: database),
            categorizer: RuleBasedTransactionCategorizer(repository: rules), rules: rules
        )
        let observing = Task { await restarted.observe() }
        defer { observing.cancel() }
        try await waitUntil { restarted.review.isLoaded && !restarted.categories.isEmpty }
        #expect(restarted.review.count == 1)
        #expect(restarted.pickerCategories(kind: side).filter { $0.category.id == draft.id }.count == 1)
    }

    @Test("Возврат относится к расходам, для спорного зачисления можно создать категорию любой стороны",
          arguments: FinanceCategory.Kind.allCases)
    func reviewCategorySide(choice: FinanceCategory.Kind) async throws {
        let account = try await cardAccount()
        var purchase = imported("LUNA", account: account, categoryID: groceries)
        purchase.importBatchID = UUID()
        var credit = imported("LUNA", account: account, minor: 500)
        credit.importBatchID = purchase.importBatchID
        credit.bookedAt = purchase.bookedAt.addingTimeInterval(3600)
        let review = model.review
        review.receive([purchase, credit])
        #expect(review.side(of: credit) == .expense)

        // Два одинаковых зачисления подходят к одной покупке. Ни одно не выбираем автоматически.
        var second = credit
        second.id = FinanceTransaction.ID()
        try await transactions.save([purchase, credit, second])
        review.receive(try await transactions.transactions(TransactionQuery()))
        #expect(review.side(of: credit) == nil)
        let group = try #require(review.singles.first { $0.transactions.first?.id == credit.id })
        let form = model.newCategory(kind: choice)
        var draft = form.draft
        draft.name = "Мой выбор"
        #expect(await form.save(draft, onCreated: model.didCreateCategory))
        #expect(model.pickerCategories(kind: nil).map(\.category.kind) == [choice])
        #expect(await review.assign(group, to: draft.id, always: false))
        #expect(try await stored(credit).categoryID == draft.id)
        #expect(try await stored(second).categoryID == nil)
        #expect(try await rules.rules().isEmpty)
    }

    @Test("Ошибка создания оставляет доход без категории, исправление и повтор назначения используют один ID")
    func createdCategoryRetry() async throws {
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        let account = try await cardAccount()
        let item = imported("ORION", account: account, minor: 500)
        try await transactions.save([item])
        try await waitUntil { model.review.count == 1 && !model.categories.isEmpty }
        let review = model.review
        let group = try #require(review.merchants.first)
        let side = try #require(review.side(of: item))
        #expect(side == .income)
        let form = model.newCategory(kind: side)
        var draft = form.draft
        draft.name = "Подработка"
        draft.parentID = groceries
        #expect(await !form.save(draft, onCreated: model.didCreateCategory))
        #expect(!model.categories.contains { $0.id == draft.id })
        #expect(try await stored(item).categoryID == nil)

        draft.parentID = FinanceCategory.systemID(for: "salary")
        #expect(await form.save(draft, onCreated: model.didCreateCategory))
        let choices = model.pickerCategories(kind: side).filter { $0.category.id == draft.id }
        #expect(choices.count == 1 && choices.first?.depth == 1)

        // Пока создавали категорию, исходную операцию изменили. Устаревший ответ не пройдёт.
        var changed = try await stored(item)
        changed.note = "Уточнение"
        try await transactions.save([changed])
        #expect(await !review.assign(group, to: draft.id, always: true))
        #expect(review.errorMessage != nil)
        #expect(try await stored(item).categoryID == nil)
        #expect(try await rules.rules().isEmpty)
        review.errorMessage = nil
        try await waitUntil { review.merchants.first?.transactions.first?.note == changed.note }
        let refreshed = try #require(review.merchants.first)
        #expect(await review.assign(refreshed, to: draft.id, always: true))
        #expect(try await stored(item).categoryID == draft.id)
        #expect(try await rules.rules().map(\.categoryID) == [draft.id])
        let categories = try await GRDBCategoryRepository(database: database).categories()
        #expect(categories.filter { $0.name == draft.name }.map(\.id) == [draft.id])
    }
}
