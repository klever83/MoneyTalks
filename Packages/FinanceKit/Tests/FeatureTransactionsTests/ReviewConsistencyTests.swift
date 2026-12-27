import Categorization
import Domain
@testable import FeatureTransactions
import Foundation
import Persistence
import Testing

extension TransactionsViewModelTests {
    /// Оставляем только исходный снимок, чтобы никакая доставка GRDB не успела исправить итог за модель.
    private func pauseReviewAfterLoading() async throws {
        let observing = Task { await model.review.observe() }
        try await waitUntil { model.review.isLoaded }
        observing.cancel()
        await observing.value
    }

    @Test("QA-93: выбор части канала и ответ по LUNA видны до уведомлений и после повторного запуска")
    func reviewWithoutNotifications() async throws {
        let account = try await cardAccount()
        let own = imported("MOBILE BANK", account: account, minor: -700)
        let other = imported("MOBILE BANK", account: account, minor: -800)
        try await transactions.save([
            own, other,
            imported("LUNA", account: account, minor: -500),
            imported("LUNA", account: account, minor: -600),
            imported("MARKET", account: account, minor: -400, categoryID: groceries)
        ])
        try await pauseReviewAfterLoading()
        let review = model.review
        let selected = try #require(review.channels.first?.selecting([own.id]))
        #expect(await review.markAsTransfers(selected))
        #expect(review.channels.first?.transactions.map(\.id) == [other.id])
        #expect(review.count == 3)
        #expect(review.progress.byCurrency.first?.amountShare == 4.0 / 23)

        let beforeLuna = try await transactions.transactions(TransactionQuery())
        // При повторном открытии пропускаем оставшийся платёж канала.
        let luna = try #require(review.quickQueue().first)
        #expect(luna.transactions.count == 2)
        #expect(await review.assign(luna, to: groceries, always: true))
        #expect(review.quickQueue().isEmpty)
        #expect(review.count == 1)
        #expect(review.progress.byCurrency.first?.amountShare == 15.0 / 23)
        #expect(review.singles.first?.transactions.first?.id == other.id)

        // Запоздалый снимок уже содержит перевод, но ещё не содержит ответ по LUNA.
        review.receive(beforeLuna)
        #expect(review.quickQueue().isEmpty)
        #expect(review.count == 1)
        #expect(review.progress.byCurrency.first?.amountShare == 15.0 / 23)
        #expect(await review.assign(luna, to: gifts, always: true) == false)
        #expect(try await rules.rules().map(\.categoryID) == [groceries])

        let period = DateInterval(start: own.bookedAt.addingTimeInterval(-60), duration: 120)
        let analytics = GRDBAnalyticsRepository(database: database)
        var summaries = analytics.observeSummaries([period], convertingTo: nil).makeAsyncIterator()
        let summary = try #require(try await summaries.next()?.first)
        #expect(summary.incomeExpense(in: .byn)?.expense.minorUnits == 2300)
        #expect(summary.expenses(in: .byn)?.first { $0.categoryID == nil }?.amount.minorUnits == 800)

        let restarted = UncategorizedViewModel(transactions: transactions, rules: rules)
        let observing = Task { await restarted.observe() }
        defer { observing.cancel() }
        try await waitUntil { restarted.isLoaded }
        #expect(restarted.count == review.count)
        #expect(restarted.progress == review.progress)
        #expect(restarted.channels.first?.transactions.map(\.id) == [other.id])
        #expect(restarted.quickQueue().isEmpty)
    }

    @Test("Ошибка записи не сдвигает очередь, пропуск не меняет итог, повторный ответ проходит")
    func failedReviewAndSkip() async throws {
        let account = try await cardAccount()
        let defaults = try #require(UserDefaults(suiteName: "QuickReviewTests-\(UUID())"))
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        try await transactions.save([imported("LUNA", account: account)])
        review.receive(try await transactions.transactions(TransactionQuery()))
        let group = try #require(review.quickQueue().first)
        // Несуществующая категория должна отклонить весь ответ, включая правило.
        #expect(await review.assign(group, to: FinanceCategory.ID(), always: true) == false)
        #expect(review.errorMessage != nil)
        #expect(review.quickQueue().first?.id == group.id)
        #expect(try await rules.rules().isEmpty)

        review.snooze(group)
        #expect(review.quickQueue().isEmpty)
        #expect(review.count == 1)
        #expect(review.progress.byCurrency.first?.amountShare == 0)
        review.errorMessage = nil
        let retry = try #require(review.merchants.first)
        #expect(await review.assign(retry, to: groceries, always: true))
        #expect(review.errorMessage == nil)
        #expect(review.count == 0)
        #expect(review.progress.byCurrency.first?.amountShare == 1)
    }

    @Test("Удаление категории до подтверждения оставляет группу для повторного выбора", arguments: [false, true])
    func deletedReviewCategory(always: Bool) async throws {
        let account = try await cardAccount()
        let categories = GRDBCategoryRepository(database: database)
        let chosen = FinanceCategory(name: "Тест", systemImage: "cart", colorHex: "123456", kind: .expense)
        try await categories.save(chosen)
        try await transactions.save([imported("LUNA", account: account), imported("LUNA", account: account, minor: -500)])
        let before = try await transactions.transactions(TransactionQuery())
        let review = model.review
        review.receive(before)
        let group = try #require(review.merchants.first)
        let progress = review.progress
        var confirmations: [Bool] = []

        try await categories.delete(chosen.id)
        let saved = await review.assign(group, to: chosen.id, always: always) { confirmations.append($0) }
        #expect(!saved)
        #expect(confirmations.isEmpty)
        #expect(review.errorMessage == String(localized: "Эта категория больше недоступна. Выберите другую категорию."))
        #expect(review.merchants.first?.transactions == group.transactions)
        #expect(review.progress == progress)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        #expect(try await rules.rules().isEmpty)

        review.errorMessage = nil
        let retried = await review.assign(group, to: groceries, always: always) { confirmations.append($0) }
        #expect(retried && review.count == 0 && review.errorMessage == nil)
        #expect(confirmations == [always])
        let after = try await transactions.transactions(TransactionQuery())
        #expect(after.count == 2 && after.allSatisfy { $0.categoryID == groceries && $0.categoryLocked == !always })
        #expect(try await rules.rules().map(\.categoryID) == (always ? [groceries] : []))
    }

    @Test("Разбор проверяет и второе назначение, и правило без операций, но позволяет снять старую категорию")
    func reviewCategoryHistory() async throws {
        let account = try await cardAccount()
        let categories = GRDBCategoryRepository(database: database)
        let removed = FinanceCategory(name: "Тест", systemImage: "cart", colorHex: "123456", kind: .expense)
        try await categories.save(removed)
        try await categories.delete(removed.id)

        // В старой истории возможна ссылка на уже удалённую категорию.
        let old = imported("MARKET", account: account, categoryID: removed.id, locked: true)
        let other = imported("LUNA", account: account)
        try await transactions.save([old, other])
        let original = try await stored(old)
        let pending = try await stored(other)
        var cleared = original
        cleared.categoryID = nil
        var answer = pending
        answer.categoryID = removed.id
        await #expect(throws: CategoryError.unavailable) {
            try await transactions.saveReview([cleared, answer], replacing: [original, pending], rule: nil)
        }
        let existing = try #require(AlwaysRule.make(for: pending, categoryID: groceries, existing: []))
        try await rules.save(existing)
        var rule = existing
        rule.categoryID = removed.id
        await #expect(throws: CategoryError.unavailable) {
            try await transactions.saveReview([], replacing: [], rule: rule)
        }
        #expect(try await rules.rules() == [existing])
        #expect(try await stored(old) == original)
        #expect(try await stored(other) == pending)

        answer.categoryID = gifts
        try await transactions.saveReview([answer], replacing: [pending], rule: nil, checking: [original])
        #expect(try await stored(old) == original)
        try await transactions.saveReview([cleared], replacing: [original], rule: nil)
        let saved = try await stored(old)
        #expect(saved.categoryID == nil && saved.categoryLocked)
        #expect(try await stored(other).categoryID == gifts)
    }

    @Test("Перевод без пары получает свою подпись и значок, отмена возвращает платёж в разбор")
    func transferRowAndUndo() async throws {
        let account = try await cardAccount()
        try await transactions.save([imported("MOBILE BANK", account: account)])
        let review = model.review
        review.receive(try await transactions.transactions(TransactionQuery()))
        let channel = try #require(review.channels.first)
        #expect(await review.markAsTransfers(channel))
        #expect(review.count == 0)
        #expect(review.progress.byCurrency.isEmpty)
        let transfer = try #require(try await transactions.transactions(TransactionQuery()).first)
        let row = TransactionRow(transaction: transfer, category: nil)
        #expect(row.subtitle == String(localized: "Перевод"))
        #expect(row.systemImage == "arrow.left.arrow.right")

        await model.undoTransfer(transfer)
        review.receive(try await transactions.transactions(TransactionQuery()))
        let restored = try #require(review.channels.first?.transactions.first)
        #expect(restored.id == transfer.id)
        #expect(review.count == 1)
        #expect(review.progress.byCurrency.first?.amountShare == 0)
        let restoredRow = TransactionRow(transaction: restored, category: nil)
        #expect(restoredRow.subtitle == String(localized: "Без категории"))
        #expect(restoredRow.systemImage == "questionmark.circle")
    }

    @Test("Обе стороны парного перевода имеют одну метку, обычная покупка сохраняет категорию")
    func pairedTransferRows() async throws {
        let card = try await cardAccount()
        let other = try await cardAccount()
        let pairID = UUID()
        let category = FinanceCategory(name: "Магазин", systemImage: "cart", colorHex: "123456", kind: .expense)
        let purchase = imported("LUNA", account: card, categoryID: category.id)
        let row = TransactionRow(transaction: purchase, category: category)
        #expect(row.subtitle == category.name)
        #expect(row.systemImage == category.systemImage)

        for var item in [purchase, imported("Пополнение", account: other, minor: 1000)] {
            item.kind = .transfer
            item.transferPairID = pairID
            let transfer = TransactionRow(transaction: item, category: item.categoryID == nil ? nil : category)
            #expect(transfer.subtitle == String(localized: "Перевод"))
            #expect(transfer.systemImage == "arrow.left.arrow.right")
            #expect(QuickReview.undoTransfer(item) == nil)
        }
    }
}
