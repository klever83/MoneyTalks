import Categorization
import Domain
@testable import FeatureTransactions
import Foundation
import Persistence
import Testing

extension TransactionsViewModelTests {
    /// Синтетическая партия проходит тем же движком правил и той же записью GRDB, что и превью.
    private func importForReview(_ rows: [FinanceTransaction], account: Account) async throws {
        let batch = ImportBatch(
            id: UUID(), accountID: account.id, bankName: "Тестбанк",
            fileName: "Синтетика", transactionCount: rows.count
        )
        var items = rows
        for index in items.indices { items[index].importBatchID = batch.id }
        let categorizer = RuleBasedTransactionCategorizer(
            repository: rules, categories: GRDBCategoryRepository(database: database)
        )
        try await GRDBImportRepository(database: database).commitImport(
            batch: batch, accounts: [],
            transactions: try await categorizer.categorize(items), links: []
        )
    }

    @Test("Равные правила видны раньше частой истории с MCC и без него", arguments: [false, true], [false, true])
    func conflictChoices(withCode: Bool, reverse: Bool) async throws {
        let account = try await cardAccount()
        var purchase = imported("LUNA", account: account)
        if withCode { purchase.mcc = 5812 }
        let first = try #require(AlwaysRule.make(for: purchase, categoryID: groceries, existing: []))
        let second = try #require(AlwaysRule.make(for: purchase, categoryID: gifts, existing: []))
        for rule in reverse ? [second, first] : [first, second] { try await rules.save(rule) }
        let history = ["taxi", "health", "travel"].map {
            imported("LUNA", account: account, categoryID: FinanceCategory.systemID(for: $0), locked: true)
        }
        try await importForReview(history + [purchase], account: account)
        let defaults = try #require(UserDefaults(suiteName: "Review-\(UUID())"))
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let session = try #require(await review.startSession())
        let question = try #require(session.current)
        guard case .merchant(let group) = question else {
            Issue.record("Ожидался вопрос о покупке с двумя равными правилами")
            return
        }
        let categories = GRDBCategoryRepository(database: database)
        let catalog = try await categories.categories()
        let hints = review.suggestions(for: group, categories: catalog)
        #expect(hints.count == 3 && Set(hints.prefix(2)) == [groceries, gifts])
        var hidden = try #require(catalog.first { $0.id == groceries })
        hidden.isHidden = true
        try await categories.save(hidden)
        let remaining = review.suggestions(for: group, categories: try await categories.categories())
        #expect(remaining.first == gifts && !remaining.contains(groceries) && remaining.count == 3)
        #expect(try await stored(purchase).categoryID == nil)

        await session.answerMerchant(question.id, categoryID: gifts)
        #expect(session.current == nil)
        #expect(try await stored(purchase).categoryID == gifts)
        let saved = try await rules.rules()
        #expect(saved.count == 3 && Set(saved).isSuperset(of: [first, second]))
        #expect(RuleCategorizer(rules: saved).suggest(for: purchase)?.categoryID == gifts)
        for item in history {
            let kept = try await stored(item)
            #expect(kept.categoryLocked && kept.categoryID == item.categoryID)
        }
    }

    @Test("Сохранённое уточнение видно в подсказках после перехода в другой месяц")
    func earlierMonthHints() async throws {
        let account = try await cardAccount()
        let defaults = try #require(UserDefaults(suiteName: "Review-\(UUID())"))
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        var payment = imported("BRAVO", account: account, minor: -700)
        let general = try #require(AlwaysRule.make(for: payment, categoryID: groceries, existing: []))
        try await rules.save(general)
        payment.mcc = 5812
        let now = try #require(ISO8601DateFormatter().date(from: "2026-10-15T12:00:00Z"))
        payment.bookedAt = now
        var earlier = imported("BRAVO", account: account, minor: -600)
        earlier.mcc = 5812
        earlier.bookedAt = now.addingTimeInterval(-30 * 86_400)
        try await transactions.save([payment, earlier])
        let session = try #require(await review.startSession())
        let question = try #require(session.current)
        await session.answerMerchant(question.id, categoryID: gifts)
        let previous = review.session(in: session.months.last, months: session.months)
        guard case .merchant(let group) = previous.current else {
            Issue.record("Покупка за прошлый месяц должна остаться в очереди")
            return
        }
        let catalog = try await GRDBCategoryRepository(database: database).categories()
        #expect(review.suggestions(for: group, categories: catalog).first == gifts)
        #expect(try await stored(earlier).categoryID == nil)
    }

    @Test("Месяц по Минску, три магазина и два равных платежа одного канала с разными ответами")
    func monthlyReview() async throws {
        let account = try await cardAccount()
        let defaults = try #require(UserDefaults(suiteName: "QuickReviewTests-\(UUID())"))
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let start = try #require(ISO8601DateFormatter().date(from: "2026-09-30T21:00:00Z"))
        func row(_ name: String, _ amount: Int64, _ offset: TimeInterval = 0) -> FinanceTransaction {
            var item = imported(name, account: account, minor: amount)
            item.bookedAt = start.addingTimeInterval(offset)
            return item
        }
        let previous = row("LUNA", -800, -1)
        let first = row("MOBILE BANK", -900, 2)
        let second = row("MOBILE BANK", -900, 1)
        let skipped = row("MOBILE BANK", -200, 3)
        var locked = row("MOBILE BANK", -9_000, 40 * 86_400)
        locked.categoryLocked = true
        try await transactions.save([
            previous, row("LUNA", -600), row("Alpha", -400), row("Bravo", -300),
            first, second, skipped, locked
        ])
        let session = try #require(await review.startSession())
        #expect(session.month?.start == start)
        #expect(session.months.count == 2)
        #expect(session.start.byCurrency.first?.count == 6)
        #expect(session.questions.map(\.id) == [
            "merchant-luna", "merchant-alpha", "merchant-bravo", "payment-\(first.id)", "payment-\(second.id)"
        ])
        let earlier = review.session(in: session.months.last, months: session.months)
        #expect(earlier.start.byCurrency.first?.count == 1)
        let all = review.session(in: nil, months: session.months)
        #expect(all.questions.last?.id == "channel-mobile")
        await session.answerMerchant("merchant-luna", categoryID: groceries)
        #expect(try await stored(previous).categoryID == nil)
        session.skip()
        session.skip()
        let question = try #require(session.current)
        await session.answerChannel(question.id, answers: [second.id: .ownTransfer])
        #expect(session.current?.id == question.id)
        await session.answerChannel(question.id, answers: [first.id: .expense(gifts)])
        await session.answerChannel(question.id, answers: [second.id: .ownTransfer])
        #expect(session.index == 4)
        await session.answerChannel("payment-\(second.id)", answers: [second.id: .ownTransfer])
        #expect(session.current == nil && session.ownTransfers == 1)
        #expect(review.progress(in: session.month).byCurrency.first?.count == 5)
        #expect(try await stored(first).categoryID == gifts)
        #expect(try await stored(second).kind == .transfer)
        #expect(try await stored(locked).categoryLocked)
        #expect(try await rules.rules().map(\.categoryID) == [groceries])
        let again = try #require(await review.startSession())
        #expect(again.questions.map(\.id) == ["payment-\(skipped.id)"])
        again.skip()
        #expect(try await stored(skipped).categoryID == nil)
    }

    @Test("QA-93 и #95: импорт, магазин, смешанный канал, остаток, новый импорт без обучения канала")
    func shortReviewImport() async throws {
        let account = try await cardAccount()
        let defaults = try #require(UserDefaults(suiteName: "QuickReviewTests-\(UUID())"))
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        review.receive([]) // Подписка ещё не доставила новую выписку.
        let own = imported("MOBILE BANK", account: account, minor: -700)
        let payment = imported("MOBILE BANK", account: account, minor: -800)
        let skipped = imported("MOBILE BANK", account: account, minor: -200)
        try await importForReview([
            imported("LUNA 1", account: account, minor: -500),
            imported("LUNA 2", account: account, minor: -600),
            imported("MARKET", account: account, minor: -400, categoryID: groceries),
            imported("Аванс", account: account, minor: 50_000),
            own, payment, skipped
        ], account: account)
        let session = try #require(await review.startSession(allHistory: true))
        #expect(session.questions.map(\.id) == ["merchant-luna", "channel-mobile"])
        let first = try #require(session.current)
        await session.answerMerchant(first.id, categoryID: groceries)
        let channel = try #require(session.current)
        #expect(channel.id == "channel-mobile")
        await session.answerMerchant(first.id, categoryID: gifts)
        #expect(session.current?.id == channel.id)
        #expect(try await rules.rules().map(\.categoryID) == [groceries])

        await session.answerChannel(channel.id, answers: [own.id: .ownTransfer, payment.id: .expense(gifts)])
        #expect(session.current == nil && session.ownTransfers == 1)
        let before = try #require(review.progress.baseline(from: session.start)[.byn])
        let after = try #require(review.progress.byCurrency.first)
        #expect(before.count == 5 && before.amount.money == Money(minorUnits: 2_500, currency: .byn))
        #expect(before.countShare == 0.2 && before.amountShare == 0.16)
        #expect(after.countShare == 0.8 && after.amountShare == 0.92)
        #expect(after.remainingCount == 1 && after.remainingAmount.money == Money(minorUnits: 200, currency: .byn))
        #expect(review.count == 2) // В полном списке доступен и неразобранный аванс.
        #expect(review.channels.first?.transactions.map(\.id) == [skipped.id])

        let restarted = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let next = try #require(await restarted.startSession(allHistory: true))
        #expect(next.questions.map(\.id) == ["channel-mobile"])
        #expect(next.start == review.progress)
        next.skip()
        #expect(next.current == nil && next.start == restarted.progress)

        let laterShop = imported("LUNA 3", account: account, minor: -150)
        let laterChannel = imported("MOBILE BANK", account: account, minor: -250)
        try await importForReview([laterShop, laterChannel], account: account)
        let again = try #require(await restarted.startSession(allHistory: true))
        #expect(again.questions.map(\.id) == ["channel-mobile"])
        let rows = try await transactions.transactions(TransactionQuery())
        #expect(rows.first { $0.id == laterShop.id }?.categoryID == groceries)
        #expect(rows.first { $0.id == own.id }?.kind == .transfer)
        let saved = try #require(rows.first { $0.id == payment.id })
        #expect(saved.categoryID == gifts && saved.categoryLocked)
        let undecided = rows.filter { $0.id == laterChannel.id || $0.id == skipped.id }
        #expect(undecided.count == 2 && undecided.allSatisfy { $0.kind == .expense && $0.categoryID == nil })
        #expect(try await rules.rules().count == 1)
    }

    @Test("Карточка и подтверждение перевода показывают все разряды только отмеченных сумм")
    func largeChannelAmounts() async throws {
        let account = try await cardAccount()
        let review = UncategorizedViewModel(transactions: transactions, rules: rules)
        let payments = (0..<3).map { _ in imported("MOBILE BANK", account: account, minor: -(1 << 62)) }
        var dollars = imported("MOBILE BANK", account: account, minor: -500)
        dollars.amount.currency = .usd
        review.receive(payments + [dollars])
        let channel = try #require(review.channels.first)
        #expect(channel.currencyTotals.map(\.currency) == [.byn, .usd])
        let total = try #require(channel.currencyTotals.first)
        #expect(total.reviewAmount.filter(\.isNumber) == "13835058055282163712")
        #expect(channel.currencyTotals.last?.money == dollars.amount)
        let marked = try #require(channel.selecting(Set(payments.prefix(2).map(\.id))))
        let message = review.transfersSummary(marked)
        #expect(message.filter(\.isNumber).contains("9223372036854775808"))
        #expect(message.contains("BYN") && !message.contains("USD"))
        #expect(review.progress.byCurrency.first?.amount.minorUnits == -total.minorUnits)
    }

    @Test("Ошибка записи оставляет карточку, частичный ответ не записывается, повтор проходит")
    func shortReviewRetry() async throws {
        let account = try await cardAccount()
        let own = imported("MOBILE BANK", account: account)
        let payment = imported("MOBILE BANK", account: account)
        let shop = imported("LUNA", account: account)
        try await transactions.save([own, payment, shop])
        let defaults = try #require(UserDefaults(suiteName: "QuickReviewTests-\(UUID())"))
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let first = try #require(await review.startSession(allHistory: true))
        let merchant = try #require(first.current)
        await first.answerMerchant(merchant.id, categoryID: FinanceCategory.ID())
        #expect(first.index == 0 && !first.saving && review.errorMessage != nil)
        #expect(try await rules.rules().isEmpty)
        review.errorMessage = nil
        await first.answerMerchant(merchant.id, categoryID: groceries)
        #expect(first.index == 1)

        // Закрываем сессию до ответа на второй вопрос и открываем анкету заново.
        let session = try #require(await review.startSession(allHistory: true))
        #expect(session.questions.map(\.id) == ["channel-mobile"])
        let channel = try #require(session.current)
        await session.answerChannel(channel.id, answers: [:])
        await session.answerChannel(channel.id, answers: [own.id: .ownTransfer, shop.id: .expense(gifts)])
        #expect(session.index == 0 && review.progress == session.start)
        await session.answerChannel(channel.id, answers: [
            own.id: .ownTransfer, payment.id: .expense(FinanceCategory.ID())
        ])
        #expect(session.index == 0 && !session.saving && review.errorMessage != nil)
        #expect(session.ownTransfers == 0 && review.progress == session.start)
        let rows = try await transactions.transactions(TransactionQuery())
        #expect(rows.first { $0.id == shop.id }?.categoryID == groceries)
        #expect(rows.first { $0.id == own.id }?.kind == .expense)
        #expect(rows.first { $0.id == payment.id }?.categoryID == nil)

        review.errorMessage = nil
        let people = FinanceCategory.systemID(for: "transfers_people")
        await session.answerChannel(channel.id, answers: [own.id: .ownTransfer, payment.id: .expense(people)])
        #expect(session.current == nil && session.ownTransfers == 1)
        #expect(review.progress.byCurrency.first?.count == 2)
        #expect(review.progress.byCurrency.first?.remainingCount == 0)
        #expect(try await rules.rules().count == 1)
    }

    @Test("Пустая история даёт три видимые подсказки даже при скрытой категории с подкатегорией")
    func shortReviewVisibleSuggestions() async throws {
        let categories = GRDBCategoryRepository(database: database)
        let catalog = try await categories.categories()
        var parent = try #require(catalog.first { $0.id == groceries })
        parent.isHidden = true
        try await categories.save(parent)
        let child = FinanceCategory(
            name: "Подкатегория", systemImage: "cart", colorHex: "#112233",
            parentID: parent.id, kind: .expense
        )
        try await categories.save(child)
        let account = try await cardAccount()
        try await transactions.save([imported("LUNA", account: account)])
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil { model.review.isLoaded && !model.categories.isEmpty }
        let group = try #require(model.review.quickQueue().first)
        let visible = model.pickerCategories(isExpense: true).map(\.category)
        let ids = model.review.suggestions(for: group, categories: visible)
        #expect(ids.count == 3 && Set(ids).count == 3)
        #expect(!ids.contains(parent.id) && !ids.contains(child.id))
        #expect(Set(ids).isSubset(of: Set(visible.map(\.id))))
        #expect(visible.allSatisfy { $0.kind == .expense && !$0.isHidden })
    }

    @Test("Отсрочка по возврату оставляет отдельный счётчик при полностью разобранных расходах")
    func skippedRefundSummary() async throws {
        let account = try await cardAccount()
        let defaults = try #require(UserDefaults(suiteName: "QuickReviewTests-\(UUID())"))
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let batch = UUID()
        var purchase = imported("LUNA 1", account: account, minor: -700, categoryID: groceries)
        purchase.importBatchID = batch
        var refund = imported("LUNA 1", account: account, minor: 500)
        refund.bookedAt = purchase.bookedAt.addingTimeInterval(3600)
        refund.importBatchID = batch
        #expect(refund.amount.merchantAmount == "+" + refund.amount.reviewAmount)
        #expect(purchase.amount.merchantAmount == purchase.amount.reviewAmount)
        #expect(Money(minorUnits: 0, currency: .byn).merchantAmount.first != "+")
        try await transactions.save([purchase, refund, imported("Зарплата", account: account, minor: 50_000)])
        let session = try #require(await review.startSession())
        #expect(session.questions.map(\.id) == ["merchant-luna"])
        let refundTotal = try #require(review.groups.first { $0.id == .merchant("luna") }?.currencyTotals.first)
        #expect(refundTotal.merchantAmount == refund.amount.merchantAmount)
        session.skip()
        #expect(session.current == nil && review.progress.needsReview)
        #expect(review.progress.pendingRefundCount == 1)
        let expenses = try #require(review.progress.byCurrency.first)
        #expect(expenses.count == 1 && expenses.countShare == 1 && expenses.amountShare == 1)
        #expect(expenses.needsReviewCount == 0)
        #expect(review.progress.baseline(from: session.start)[.byn] == expenses)

        let again = try #require(await review.startSession())
        #expect(again.current == nil && again.start.pendingRefundCount == 1)
        let group = try #require(review.groups.first { $0.id == .merchant("luna") })
        #expect(await review.assign(group, to: groceries, always: false))
        #expect(review.progress.pendingRefundCount == 0 && !review.progress.needsReview)
        #expect(review.progress.byCurrency == [expenses] && review.count == 1)
    }

    @Test("Пропуск каналов освобождает места для магазинов и не скрывает остаток")
    func shortReviewDeferral() async throws {
        let account = try await cardAccount()
        let defaults = try #require(UserDefaults(suiteName: "QuickReviewTests-\(UUID())"))
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        try await transactions.save(["MOBILE BANK", "INTERNET BANK"].map { imported($0, account: account) })
        let first = try #require(await review.startSession(allHistory: true))
        first.skip()
        first.skip()
        #expect(first.current == nil && first.start == review.progress)
        #expect(review.progress.byCurrency.first?.remainingCount == 2)

        let shops = ["Alpha", "Bravo", "Charlie", "Delta", "Echo"]
        try await transactions.save(shops.map { imported($0, account: account) })
        let restarted = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let second = try #require(await restarted.startSession(allHistory: true))
        #expect(second.questions.count == 5)
        #expect(second.questions.allSatisfy { if case .merchant = $0 { true } else { false } })
        for _ in second.questions { second.skip() }
        let third = try #require(await restarted.startSession(allHistory: true))
        #expect(third.questions.count == 2)
        #expect(third.questions.allSatisfy { if case .channel = $0 { true } else { false } })
        #expect(restarted.progress.byCurrency.first?.remainingAmount.money == Money(minorUnits: 7_000, currency: .byn))
        #expect(try await rules.rules().isEmpty)
    }
}
