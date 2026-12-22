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
        let session = try #require(await review.startSession())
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
        let next = try #require(await restarted.startSession())
        #expect(next.questions.map(\.id) == ["channel-mobile"])
        #expect(next.start == review.progress)
        next.skip()
        #expect(next.current == nil && next.start == restarted.progress)

        let laterShop = imported("LUNA 3", account: account, minor: -150)
        let laterChannel = imported("MOBILE BANK", account: account, minor: -250)
        try await importForReview([laterShop, laterChannel], account: account)
        let again = try #require(await restarted.startSession())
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

    @Test("Откат одной или обеих выписок сохраняет отдельные ответы счетов в анкете и новом импорте",
          arguments: [false, true], [false, true])
    func choicesAfterRollback(partial: Bool, reverse: Bool) async throws {
        let suite = "QuickReviewTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let first = try await cardAccount()
        let second = try await cardAccount()
        let cafes = FinanceCategory.systemID(for: "cafes")
        let a = imported("LUNA", account: first, minor: reverse ? -1000 : -2000)
        let b = imported("BANK CARD PAYMENT LUNA", account: second, minor: reverse ? -2000 : -1000)
        // Эти покупки ждали разбора до создания правил по другим выпискам.
        try await transactions.save([a, b])
        try await saveSeparateChoices(first: first, second: second, partial: partial)

        let session = try #require(await review.startSession())
        try #require(session.questions.count == 2)
        let categories = try await GRDBCategoryRepository(database: database).categories()
        let original = reverse ? groceries : cafes
        let remaining = reverse ? cafes : groceries
        guard case .merchant(let selected) = session.current else { Issue.record("Нет первого вопроса"); return }
        #expect(selected.transactions.map(\.id) == [reverse ? b.id : a.id])
        #expect(review.suggestions(for: selected, categories: categories).first == original)
        await session.answerMerchant(session.questions[0].id, categoryID: gifts)
        guard case .merchant(let next) = session.current else { Issue.record("Потерян второй вопрос"); return }
        #expect(next.transactions.map(\.id) == [reverse ? a.id : b.id])
        #expect(next.conflict?.reason == .categories)
        #expect(review.suggestions(for: next, categories: categories).first == remaining)
        session.skip()
        #expect(try await rules.rules().count == 2)
        let laterA = imported("LUNA", account: first)
        let laterB = imported("LUNA", account: second)
        try await importForReview([laterA], account: first)
        try await importForReview([laterB], account: second)
        let rows = try await transactions.transactions(TransactionQuery())
        #expect(rows.first { $0.id == laterA.id }?.categoryID == (reverse ? cafes : gifts))
        #expect(rows.first { $0.id == laterB.id }?.categoryID == (reverse ? gifts : groceries))
        let skipped = try #require(rows.first { $0.id == (reverse ? a.id : b.id) })
        #expect(skipped.categoryID == nil && !skipped.categoryLocked)
    }

    private func saveSeparateChoices(first: Account, second: Account, partial: Bool) async throws {
        let cafes = FinanceCategory.systemID(for: "cafes")
        for account in [first, second] {
            try await importForReview([imported("LUNA", account: account)], account: account)
        }
        let sources = try await transactions.transactions(TransactionQuery()).filter { $0.importBatchID != nil }
        try #require(sources.count == 2)
        for row in sources {
            let group = try #require(UncategorizedReview.groups([row]).first)
            let answer = UncategorizedReview.assign(
                group, to: row.accountID == first.id ? cafes : groceries, always: true, rules: []
            )
            try await transactions.saveReview(answer.updated, replacing: [row], rule: answer.rule)
            if !partial || row.accountID == first.id {
                try await GRDBImportRepository(database: database).rollback(try #require(row.importBatchID))
            }
        }
    }

    @Test("Скрытие ответа после отката не освобождает его счёт для чужого правила",
          arguments: [false, true], [false, true])
    func hiddenChoiceAfterRollback(partial: Bool, hideParent: Bool) async throws {
        let hidden = try await cardAccount()
        let visible = try await cardAccount()
        let third = try await cardAccount()
        let cafes = FinanceCategory.systemID(for: "cafes")
        try await saveSeparateChoices(first: hidden, second: visible, partial: partial)

        let catalog = GRDBCategoryRepository(database: database)
        let engine = RuleBasedTransactionCategorizer(repository: rules, categories: catalog)
        let categories = try await catalog.categories()
        if hideParent {
            var child = try #require(categories.first { $0.id == cafes })
            child.parentID = gifts
            try await catalog.save(child)
        }
        let target = hideParent ? gifts : cafes
        var category = try #require(categories.first { $0.id == target })
        category.isHidden = true
        try await catalog.save(category)
        let local = imported("LUNA", account: hidden)
        let own = imported("BANK CARD PAYMENT LUNA", account: visible)
        let unconfirmed = imported("LUNA", account: third)
        let input = [local, own, unconfirmed]
        let expected: [FinanceCategory.ID?] = [nil, groceries, nil]
        let result = try await engine.categorize(input)
        let history = try await transactions.transactions(TransactionQuery())
        let replay = try await engine.categorizeHistory(input + history)
        #expect(result.map(\.categoryID) == expected)
        #expect(replay.prefix(3).map(\.categoryID) == expected)
        var snapshot = ImportSnapshot(account: hidden, fingerprints: [], earliest: nil,
                                      relatedAccounts: [], supersededHolds: [])
        let preview = try await engine.categorizeForImport([local], snapshot: &snapshot)
        #expect(preview == [local])
        let check = try #require(snapshot.categoryCheck)
        let active = try await rules.rules()
        let current = try await catalog.categories()
        let known = try await rules.merchantHistory(for: ["luna"])
        let accepted = try check([local], active, current) { _ in known }
        #expect(accepted)
        try await importForReview([local], account: hidden)
        let saved = try await stored(local)
        #expect(saved.categoryID == nil)
        #expect(saved.categoryEvidence == nil)
        #expect(active.count == 2)
        let groups = UncategorizedReview.groups(input, rules: active)
        #expect(groups.count == 3)
        #expect(groups.allSatisfy { $0.conflict?.reason == .categories })

        category.isHidden = false
        try await catalog.save(category)
        let restored = try await engine.categorize(input)
        #expect(restored.map(\.categoryID) == [cafes, groceries, nil])
        let updated = try await catalog.categories()
        let stillValid = try check([local], active, updated) { _ in known }
        #expect(!stillValid)
    }

    @Test("Без подписки новое правило разделяет магазин по счёту и MCC, «Не знаю» пропускает только один вопрос")
    func separateChoicesOnSessionStart() async throws {
        let suite = "QuickReviewTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let first = try await cardAccount()
        let second = try await cardAccount()
        var a = imported("BANK CARD PAYMENT LUNA", account: first, minor: -3000)
        var b = imported("LUNA", account: first, minor: -2000)
        var c = imported("LUNA", account: second, minor: -1000)
        a.mcc = 5812
        b.mcc = 5814
        c.mcc = 5812
        try await transactions.save([a, b, c, imported("MOBILE BANK", account: first)])
        let combined = try #require(await review.startSession())
        #expect(combined.questions.map(\.id) == ["merchant-luna", "channel-mobile"])

        // Сохранилось правило из другой выписки. Сами операции не изменились.
        let source = imported("LUNA", account: try await cardAccount())
        let rule = try #require(AlwaysRule.make(for: source, categoryID: gifts, existing: []))
        try await rules.save(rule)
        let split = try #require(await review.startSession())
        #expect(split.questions.count == 4 && Set(split.questions.map(\.id)).count == 4)
        #expect(review.quickQueue().allSatisfy { $0.conflict?.reason == .mcc })
        #expect(review.quickQueue().flatMap(\.transactions).map(\.id) == [a.id, b.id, c.id])
        // Устаревший групповой ответ не должен войти в разделённые карточки.
        #expect(combined.current?.id == "channel-mobile")
        await combined.answerMerchant("merchant-luna", categoryID: groceries)
        #expect(review.count == 4)
        #expect(try await rules.rules() == [rule])

        let skipped = try #require(split.current)
        split.skip(skipped.id)
        let next = try #require(await review.startSession())
        #expect(next.questions.map(\.id) == split.questions.dropFirst().map(\.id))
        #expect(review.quickQueue().flatMap(\.transactions).map(\.id) == [b.id, c.id])
        let expiry = try #require(review.snoozedUntil.values.first)
        #expect(review.quickQueue(now: expiry).flatMap(\.transactions).map(\.id) == [a.id, b.id, c.id])
    }

    @Test("Два неизвестных MCC на одном счёте различают покупку и возврат после места платежа",
          arguments: [false, true])
    func unknownCodesInSession(reverse: Bool) async throws {
        let suite = "QuickReviewTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let first = try await cardAccount()
        let second = try await cardAccount()
        let source = imported("LUNA", account: reverse ? second : first)
        let rule = try #require(AlwaysRule.make(for: source, categoryID: gifts, existing: []))
        try await rules.save(rule)
        let account = reverse ? first : second
        var sale = imported("Retail KAZ ALMATY BANK CARD PAYMENT LUNA", account: account)
        var refund = imported("Retail GEO TBILISI REFUND BANK CARD PAYMENT LUNA", account: account, minor: 500)
        sale.mcc = 9998
        refund.mcc = 9999
        try await transactions.save(reverse ? [refund, sale] : [sale, refund])
        let session = try #require(await review.startSession())
        try #require(session.questions.count == 2)
        #expect(session.questions[0].id != session.questions[1].id)
        for item in [sale, refund] {
            guard case .merchant(let group) = session.current else {
                Issue.record("Пропал вопрос по MCC")
                return
            }
            #expect(group.merchantKey == "luna" && group.transactions.map(\.id) == [item.id])
            #expect(group.conflict?.reason == .mcc && group.conflict?.conflictingMCC == item.mcc)
            #expect(group.conflict?.categories == [gifts])
            if item.id == sale.id { session.skip(session.questions[0].id) }
        }
        await session.answerMerchant(session.questions[0].id, categoryID: groceries)
        #expect(session.index == 1 && review.progress.pendingRefundCount == 1)
        await session.answerMerchant(session.questions[1].id, categoryID: groceries)
        #expect(session.current == nil && review.progress.pendingRefundCount == 0)
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.first { $0.id == sale.id }?.categoryID == nil)
        #expect(saved.first { $0.id == refund.id }?.categoryID == groceries)
        #expect(try await rules.rules().contains(rule))
    }

    @Test("Изменение канала не добавляет новый платёж и не позволяет частично записать устаревший набор")
    func liveChannelSelection() async throws {
        let suite = "QuickReviewTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let account = try await cardAccount()
        let own = imported("Оплата через MOBILE BANK 123", account: account, minor: -700)
        var paid = imported("MOBILEBANK 456", account: account, minor: -500)
        try await transactions.save([own, paid])
        let session = try #require(await review.startSession())
        let question = try #require(session.current)
        #expect(question.id == "channel-mobile")

        paid.categoryID = gifts
        paid.categoryLocked = true
        let later = imported("MOBILE BANK 789", account: account, minor: -300)
        try await transactions.save([paid, later])
        review.receive(try await transactions.transactions(TransactionQuery()))
        guard case .channel(let channel) = session.current else {
            Issue.record("Потерялся вопрос по оставшемуся платежу")
            return
        }
        #expect(channel.transactions.map(\.id) == [own.id])
        #expect(channel.totals == [own.amount])
        await session.answerChannel(question.id, answers: [own.id: .ownTransfer, paid.id: .expense(groceries)])
        #expect(session.current?.id == question.id && session.ownTransfers == 0)
        let unchanged = try await transactions.transactions(TransactionQuery())
        #expect(unchanged.first { $0.id == own.id }?.kind == .expense)
        #expect(unchanged.first { $0.id == paid.id }?.categoryID == gifts)

        await session.answerChannel(question.id, answers: [own.id: .ownTransfer])
        #expect(session.current == nil && session.ownTransfers == 1)
        #expect(review.channels.first?.transactions.map(\.id) == [later.id])
        #expect(review.progress.byCurrency.first?.remainingAmount.minorUnits == 300)
        #expect(try await rules.rules().isEmpty)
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
        let first = try #require(await review.startSession())
        let merchant = try #require(first.current)
        await first.answerMerchant(merchant.id, categoryID: FinanceCategory.ID())
        #expect(first.index == 0 && !first.saving && review.errorMessage != nil)
        #expect(try await rules.rules().isEmpty)
        review.errorMessage = nil
        await first.answerMerchant(merchant.id, categoryID: groceries)
        #expect(first.index == 1)

        // Закрываем сессию до ответа на второй вопрос и открываем анкету заново.
        let session = try #require(await review.startSession())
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

    @Test("«Не знаю» по возврату оставляет отдельный счётчик при полностью разобранных расходах")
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
        try await transactions.save([purchase, refund, imported("Зарплата", account: account, minor: 50_000)])
        let session = try #require(await review.startSession())
        #expect(session.questions.map(\.id) == ["merchant-luna"])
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
        let first = try #require(await review.startSession())
        first.skip()
        first.skip()
        #expect(first.current == nil && first.start == review.progress)
        #expect(review.progress.byCurrency.first?.remainingCount == 2)

        let shops = ["Alpha", "Bravo", "Charlie", "Delta", "Echo"]
        try await transactions.save(shops.map { imported($0, account: account) })
        let restarted = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let second = try #require(await restarted.startSession())
        #expect(second.questions.count == 5)
        #expect(second.questions.allSatisfy { if case .merchant = $0 { true } else { false } })
        for _ in second.questions { second.skip() }
        let third = try #require(await restarted.startSession())
        #expect(third.questions.count == 2)
        #expect(third.questions.allSatisfy { if case .channel = $0 { true } else { false } })
        #expect(restarted.progress.byCurrency.first?.remainingAmount.money == Money(minorUnits: 7_000, currency: .byn))
        #expect(try await rules.rules().isEmpty)
    }
}
