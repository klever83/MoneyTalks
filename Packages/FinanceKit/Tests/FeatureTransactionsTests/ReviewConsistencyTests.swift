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
        // Несуществующая категория нарушает внешний ключ в транзакции записи правила.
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

    @Test("Повторная отмена из старой карточки не стирает поздний ответ и заметку")
    func staleTransferUndo() async throws {
        let account = try await cardAccount()
        var row = imported("P2P LUNA", account: account, minor: -700)
        row.confirmOwnTransfer()
        try await transactions.save([row])
        let old = try #require(try await transactions.transactions(TransactionQuery()).first)
        var newer = try #require(QuickReview.undoTransfer(old)).applying(CategoryEvidence(
            categoryID: gifts, reason: .user, ruleID: CategoryRule.ID(), rulesVersion: nil, userConfirmed: true
        ))
        newer.note = "Последняя правка"
        try await transactions.save([newer])
        let saved = try await transactions.transactions(TransactionQuery())
        await model.undoTransfer(old)
        #expect(model.errorMessage != nil)
        #expect(try await transactions.transactions(TransactionQuery()) == saved)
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
