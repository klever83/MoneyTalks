import Categorization
import Domain
@testable import FeatureTransactions
import Foundation
import Persistence
import Testing

@MainActor
@Suite("Операции: view model")
struct TransactionsViewModelTests {
    let database: AppDatabase
    let transactions: GRDBTransactionRepository
    let accounts: GRDBAccountRepository
    let rules: GRDBCategoryRuleRepository
    let model: TransactionsViewModel
    let groceries = FinanceCategory.systemID(for: "groceries")
    let gifts = FinanceCategory.systemID(for: "gifts")

    init() throws {
        database = try AppDatabase.inMemory()
        transactions = GRDBTransactionRepository(database: database)
        accounts = GRDBAccountRepository(database: database)
        rules = GRDBCategoryRuleRepository(database: database)
        model = TransactionsViewModel(
            transactions: transactions,
            accounts: accounts,
            categories: GRDBCategoryRepository(database: database),
            categorizer: RuleBasedTransactionCategorizer(repository: rules),
            rules: rules
        )
    }

    /// Ждёт, пока поток `observe*` доставит нужное состояние.
    func waitUntil(_ condition: () -> Bool) async throws {
        var attempts = 0
        while !condition(), attempts < 200 {
            try await Task.sleep(for: .milliseconds(10))
            attempts += 1
        }
        #expect(condition())
    }

    /// Как и форма, берём снимок после записи: репозиторий проставляет дату изменения сам.
    func cardAccount(opening: Int64 = 0) async throws -> Account {
        let account = Account(name: "Карта", kind: .card, currency: .byn,
                              openingBalance: Money(minorUnits: opening, currency: .byn))
        try await accounts.save(account)
        var stream = accounts.observeAccounts().makeAsyncIterator()
        let list = try await stream.next()
        return try #require(list?.first { $0.id == account.id })
    }

    /// Исходная версия с точностью дат хранилища, которую получает открытая карточка.
    func stored(_ item: FinanceTransaction) async throws -> FinanceTransaction {
        let rows = try await transactions.transactions(TransactionQuery())
        return try #require(rows.first { $0.id == item.id })
    }

    func imported(_ merchant: String, account: Account, minor: Int64 = -1000, categoryID: FinanceCategory.ID? = nil, locked: Bool = false) -> FinanceTransaction {
        FinanceTransaction(
            accountID: account.id, bookedAt: .now,
            amount: Money(minorUnits: minor, currency: .byn),
            merchantRaw: merchant, categoryID: categoryID, categoryLocked: locked, source: .imported
        )
    }

    @Test("Потоки observe доставляют счета, категории и операции, в том числе после изменений")
    func observeStreams() async throws {
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil { !model.categories.isEmpty }

        let account = try await cardAccount()
        try await waitUntil { model.accounts.map(\.id) == [account.id] }

        try await transactions.save([imported("EVROOPT 12 MINSK", account: account)])
        try await waitUntil { model.transactions.count == 1 }
    }

    @Test("Вставка слишком большой суммы не создаёт ошибочную операцию и оставляет правку доступной")
    func outOfRangeTransaction() async throws {
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        let account = try await cardAccount()
        try await waitUntil { !model.accounts.isEmpty }
        let text = "184467440737095516.17"
        let value = try #require(Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")))
        for isExpense in [true, false] {
            let invalid = ManualTransactionDraft(
                account: account, isExpense: isExpense, amount: value, title: "Тест",
                categoryID: nil, date: .now, note: ""
            )
            await #expect(throws: InvalidTransactionAmount.self) { try await model.addManual(invalid) }
            let transaction = imported("Тест", account: account)
            var draft = TransactionDetailView.Draft(transaction, account: account)
            draft.isExpense = isExpense
            draft.amountText = "5,55"
            #expect(draft.applied() != nil)
            draft.amountText = text
            #expect(draft.applied() == nil)
            draft.amountText = "12,34"
            #expect(draft.applied()?.amount.minorUnits == (isExpense ? -1_234 : 1_234))
        }
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.isEmpty)
    }

    @Test("Ручной ввод: знак суммы, закреплённая категория, подсказка по правилам")
    func addManual() async throws {
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        let account = try await cardAccount()
        try await waitUntil { !model.accounts.isEmpty }

        try await model.addManual(ManualTransactionDraft(
            account: account, isExpense: true, amount: 12.5, title: "Подарок",
            categoryID: gifts, date: .now, note: ""
        ))
        try await model.addManual(ManualTransactionDraft(
            account: account, isExpense: true, amount: -3, title: "Евроопт",
            categoryID: nil, date: .now, note: ""
        ))
        try await model.addManual(ManualTransactionDraft(
            account: account, isExpense: false, amount: 100, title: "Долг вернули",
            categoryID: nil, date: .now, note: ""
        ))

        let saved = try await transactions.transactions(TransactionQuery())
        let gift = try #require(saved.first { $0.merchantRaw == "Подарок" })
        #expect(gift.amount.minorUnits == -1250)
        #expect(gift.kind == .expense)
        #expect(gift.categoryID == gifts && gift.categoryLocked)

        let grocery = try #require(saved.first { $0.merchantRaw == "Евроопт" })
        #expect(grocery.amount.minorUnits == -300)
        #expect(grocery.categoryID == groceries && !grocery.categoryLocked)

        let income = try #require(saved.first { $0.merchantRaw == "Долг вернули" })
        #expect(income.amount.minorUnits == 10_000)
        #expect(income.kind == .income)
        #expect(income.categoryID == nil)
    }

    @Test("Смена категории закрепляет её и предлагает «всегда так» с прошлыми операциями мерчанта")
    func changeCategoryOffersAlways() async throws {
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        let account = try await cardAccount()
        let current = imported("EVROOPT 12 MINSK BY", account: account, categoryID: groceries)
        let pastAuto = imported("EVROOPT 45 GRODNO", account: account, categoryID: groceries)
        let pastLocked = imported("EVROOPT 7", account: account, categoryID: groceries, locked: true)
        let other = imported("GIPPO 3", account: account, categoryID: groceries)
        try await transactions.save([current, pastAuto, pastLocked, other])
        try await waitUntil { model.transactions.count == 4 }

        let currentSnapshot = try await stored(current)
        var edited = currentSnapshot
        edited.categoryID = gifts
        let offer = try #require(try await model.save(edited, original: currentSnapshot, account: account))
        #expect(offer.past.map(\.id) == [pastAuto.id])
        #expect(offer.rule.conditions == [.merchantKey("evroopt"), .merchantSide(.expense)])

        let afterSave = try await transactions.transactions(TransactionQuery())
        #expect(afterSave.first { $0.id == current.id }?.categoryLocked == true)

        await model.acceptAlways(offer, applyToPast: true)
        let all = try await transactions.transactions(TransactionQuery())
        #expect(all.first { $0.id == pastAuto.id }?.categoryID == gifts)
        #expect(all.first { $0.id == pastAuto.id }?.categoryLocked == false)
        #expect(all.first { $0.id == pastLocked.id }?.categoryID == groceries)
        #expect(all.first { $0.id == other.id }?.categoryID == groceries)
        #expect(try await rules.rules().map(\.categoryID) == [gifts])

        // Новая операция мерчанта получает категорию по правилу пользователя.
        let categorizer = RuleBasedTransactionCategorizer(repository: rules)
        let next = try await categorizer.categorize([imported("EVROOPT 99 BREST", account: account)])
        #expect(next.first?.categoryID == gifts)
    }

    @Test("Редактор возврата предлагает только покупки и возвраты, а при подтверждении уважает новое закрепление")
    func refundOffer() async throws {
        let account = try await cardAccount()
        let purchase = imported("LUNA", account: account)
        let refund = imported("Возврат LUNA", account: account, minor: 500)
        let income = imported("LUNA", account: account, minor: 500)
        try await transactions.save([purchase, refund, income])
        let refundSnapshot = try await stored(refund)
        var edited = refundSnapshot
        edited.categoryID = gifts
        let offer = try #require(try await model.save(edited, original: refundSnapshot, account: account))
        #expect(offer.side == .expense && offer.past.map(\.id) == [purchase.id])
        var locked = purchase
        locked.categoryLocked = true
        try await transactions.save([locked])
        await model.acceptAlways(offer, applyToPast: true)

        let incomeSnapshot = try await stored(income)
        var receipt = incomeSnapshot
        receipt.categoryID = FinanceCategory.systemID(for: "salary")
        let incoming = try #require(try await model.save(receipt, original: incomeSnapshot, account: account))
        #expect(incoming.side == .income && incoming.past.isEmpty)
        await model.acceptAlways(incoming, applyToPast: false)
        let saved = try await transactions.transactions(TransactionQuery())
        let kept = try #require(saved.first { $0.id == purchase.id })
        #expect(kept.categoryLocked && kept.categoryID == nil)
        #expect(saved.first { $0.id == refund.id }?.categoryID == gifts)
        #expect(Set(try await rules.rules()) == [offer.rule, incoming.rule])
    }

    @Test("Повторное «всегда так» для того же мерчанта обновляет правило, а не дублирует")
    func alwaysRuleIsUpdated() async throws {
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        let account = try await cardAccount()
        let transaction = imported("EVROOPT 12", account: account)
        try await transactions.save([transaction])
        try await waitUntil { model.transactions.count == 1 }

        let transactionSnapshot = try await stored(transaction)
        var first = transactionSnapshot
        first.categoryID = gifts
        let firstOffer = try #require(try await model.save(first, original: transactionSnapshot, account: account))
        await model.acceptAlways(firstOffer, applyToPast: false)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        var second = saved
        second.categoryID = groceries
        let secondOffer = try #require(try await model.save(second, original: saved, account: account))
        await model.acceptAlways(secondOffer, applyToPast: false)

        #expect(try await rules.rules().map(\.categoryID) == [groceries])
    }

    @Test("Редактор разрешает конфликт для прошлых и будущих покупок без перезаписи прежних правил")
    func savedConflictResolution() async throws {
        let account = try await cardAccount()
        let current = imported("EVROOPT 12", account: account)
        let past = imported("EVROOPT 45", account: account)
        try await transactions.save([current, past])
        let first = try #require(AlwaysRule.make(for: current, categoryID: groceries, existing: []))
        let second = try #require(AlwaysRule.make(for: current, categoryID: gifts, existing: []))
        try await rules.save(first)
        try await rules.save(second)
        let currentSnapshot = try await stored(current)
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil { model.review.count == 2 && !model.categories.isEmpty }
        let editor = TransactionDetailView(model: model, transactionID: current.id)
        var draft = TransactionDetailView.Draft(currentSnapshot, account: account)
        let picker = editor.categoryPicker(
            for: .init(get: { draft }, set: { draft = $0 }), side: model.review.side(of: currentSnapshot)
        )
        #expect(picker.selection == nil && Set(picker.items.map(\.category.id)).isSuperset(of: [groceries, gifts]))
        picker.selection = gifts
        let edited = try #require(draft.applied())
        let offer = try #require(try await model.save(edited, original: currentSnapshot, account: account))
        #expect(offer.past.map(\.id) == [past.id])
        #expect(try await stored(current).categoryLocked)
        #expect(try await stored(past).categoryID == nil)
        #expect(Set(try await rules.rules()) == [first, second])
        await model.acceptAlways(offer, applyToPast: true)
        let saved = try await rules.rules()
        #expect(saved.count == 3 && Set(saved) == [first, second, offer.rule])
        #expect(try await transactions.transactions(TransactionQuery()).allSatisfy { $0.categoryID == gifts })
        let next = imported("EVROOPT 35", account: account)
        #expect(RuleCategorizer(rules: saved).suggest(for: next)?.ruleID == offer.id)
        try await rules.delete(offer.id)
        let remaining = try await rules.rules()
        #expect(RuleCategorizer(rules: remaining + BuiltInRules.all).suggest(for: next) == nil)
    }

    @Test("В группе разовый выбор оставляет конфликт, «Всегда так» разрешает его только для покупок и возвратов",
          arguments: [false, true])
    func groupConflictResolution(always: Bool) async throws {
        let account = try await cardAccount()
        let purchase = imported("LUNA", account: account)
        let refund = imported("Возврат LUNA", account: account, minor: 500)
        let income = imported("LUNA", account: account, minor: 700)
        let fee = imported("Комиссия: LUNA", account: account, minor: -50)
        let first = try #require(AlwaysRule.make(for: purchase, categoryID: groceries, existing: []))
        let second = try #require(AlwaysRule.make(for: purchase, categoryID: gifts, existing: []))
        try await rules.save(first)
        try await rules.save(second)
        try await transactions.save([purchase, refund, income, fee])
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil { model.review.count == 4 && !model.categories.isEmpty }
        let group = try #require(model.review.merchants.first { $0.isExpense })
        #expect(Set(group.transactions.map(\.id)) == [purchase.id, refund.id])
        let side = group.transactions.first.flatMap { model.review.side(of: $0) }
        let options = model.pickerCategories(kind: side).map(\.category.id)
        #expect(side == .expense && Set(options).isSuperset(of: [groceries, gifts]))
        #expect(await model.review.assign(group, to: groceries, always: always))
        for item in [purchase, refund] {
            let saved = try await stored(item)
            #expect(saved.categoryID == groceries && saved.categoryLocked == !always)
        }
        #expect(try await stored(income).categoryID == nil)
        #expect(try await stored(fee).categoryID == nil)
        let saved = try await rules.rules()
        #expect(saved.count == (always ? 3 : 2) && Set(saved).isSuperset(of: [first, second]))
        let engine = RuleCategorizer(rules: saved)
        #expect(engine.suggest(for: purchase)?.categoryID == (always ? groceries : nil))
        #expect(engine.suggest(for: refund)?.categoryID == (always ? groceries : nil))
        #expect(engine.suggest(for: income) == nil && engine.suggest(for: fee) == nil)
    }

    @Test("Правка без смены категории не предлагает правило; смена знака меняет тип")
    func plainEdit() async throws {
        let account = try await cardAccount()
        let transaction = imported("EVROOPT 12", account: account, categoryID: groceries)
        try await transactions.save([transaction])

        let transactionSnapshot = try await stored(transaction)
        var edited = transactionSnapshot
        edited.amount = Money(minorUnits: 1000, currency: .byn)
        edited.note = "возврат"
        #expect(try await model.save(edited, original: transactionSnapshot, account: account) == nil)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.kind == .income)
        #expect(saved.note == "возврат")
        #expect(!saved.categoryLocked)
    }

    @Test("Разбор без категории: группы обновляются, категория группы сохраняется вместе с правилом")
    func reviewUncategorized() async throws {
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        let account = try await cardAccount()
        try await waitUntil { !model.categories.isEmpty }
        let first = imported("KOFEMANIYA 12 MINSK", account: account)
        let second = imported("KOFEMANIYA 45 GOMEL", account: account)
        let payment = imported("MOBILE BANK MINSK", account: account)
        try await transactions.save([first, second, payment])
        try await waitUntil { model.review.count == 3 }
        #expect(model.review.merchants.map(\.transactions.count) == [2])
        #expect(model.review.singles.count == 1)
        #expect(model.pickerCategories(isExpense: true).contains { $0.category.id == groceries })
        #expect(!model.pickerCategories(isExpense: true).contains { $0.category.id == FinanceCategory.systemID(for: "salary") })
        let uncertain = model.pickerCategories(kind: nil)
        #expect(Set(uncertain.map(\.category.kind)) == [.expense, .income])

        let group = try #require(model.review.merchants.first)
        var remembered: Bool?
        await model.review.assign(group, to: gifts, always: true) { ruleSaved in
            remembered = ruleSaved
            #expect(model.review.merchants.isEmpty)
            #expect(model.review.count == 1)
        }
        #expect(remembered == true)

        let saved = try await transactions.transactions(TransactionQuery())
        #expect(Set(saved.filter { $0.categoryID == gifts }.map(\.id)) == [first.id, second.id])
        #expect(try await rules.rules().map(\.conditions) == [[.merchantKey("kofemaniya"), .merchantSide(.expense)]])
    }

    @Test("Анкета: очередь мерчантов, отсрочка на 30 дней, MOBILE BANK становится переводами")
    func quickReview() async throws {
        let defaults = try #require(UserDefaults(suiteName: "QuickReviewTests-\(UUID())"))
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let observing = Task { await review.observe() }
        defer { observing.cancel() }
        let account = try await cardAccount()
        let big = imported("ORION KhOLL MINSK", account: account, minor: -5000)
        let small = imported("FASTEN MINSK", account: account, minor: -300)
        let payment = imported("MOBILE BANK MINSK", account: account, minor: -2000)
        try await transactions.save([big, small, payment])
        try await waitUntil { review.isLoaded && review.count == 3 }

        #expect(review.quickQueue().map(\.transactions.first?.id) == [big.id, small.id])
        #expect(review.channels.map(\.transactions.count) == [1])
        #expect(review.progress.byCurrency.first?.amountShare == 0)

        let first = try #require(review.quickQueue().first)
        review.snooze(first)
        #expect(review.quickQueue().map(\.transactions.first?.id) == [small.id])
        #expect(review.quickQueue(now: .now.addingTimeInterval(31 * 24 * 3600)).count == 2)

        await review.markAsTransfers(try #require(review.channels.first))
        try await waitUntil { review.channels.isEmpty }
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.first { $0.id == payment.id }?.kind == .transfer)
    }

    @Test("Устаревший ответ не меняет группу, не воскрешает операцию и не создаёт правило", arguments: [false, true])
    func staleAnswer(delete: Bool) async throws {
        let account = try await cardAccount()
        var first = imported("LUNA", account: account)
        let second = imported("LUNA", account: account)
        try await transactions.save([first, second])
        let snapshot = try await transactions.transactions(TransactionQuery())
        let group = try #require(UncategorizedReview.groups(snapshot).first)
        #expect(group.transactions.count == 2)
        if delete {
            try await transactions.delete(first.id)
        } else {
            first.categoryID = groceries
            first.categoryLocked = true
            try await transactions.save([first])
        }
        let saved = await model.review.assign(group, to: gifts, always: true)
        #expect(!saved)
        #expect(model.review.errorMessage != nil)
        let rows = try await transactions.transactions(TransactionQuery())
        let original = rows.first { $0.id == first.id }
        if delete {
            #expect(original == nil)
        } else {
            #expect(original?.categoryID == groceries)
            #expect(original?.categoryLocked == true)
        }
        #expect(rows.first { $0.id == second.id }?.categoryID == nil)
        #expect(try await rules.rules().isEmpty)
    }

    private func refundGroup() async throws -> (FinanceTransaction, UncategorizedReview.Group) {
        let account = try await cardAccount()
        var purchase = imported("LUNA", account: account, categoryID: groceries, locked: true)
        purchase.importBatchID = UUID()
        var refund = imported("LUNA", account: account, minor: 500)
        refund.importBatchID = purchase.importBatchID
        refund.bookedAt = purchase.bookedAt.addingTimeInterval(3600)
        try await transactions.save([purchase, refund])
        let snapshot = try await transactions.transactions(TransactionQuery())
        let group = try #require(QuickReview.queue(UncategorizedReview.groups(snapshot)).first)
        #expect(group.transactions.map(\.id) == [refund.id])
        return (try #require(snapshot.first { $0.id == purchase.id }), group)
    }

    @Test("Удаление или правка покупки отменяет устаревший ответ по возврату", arguments: [false, true])
    func staleRefundPurchase(delete: Bool) async throws {
        let (purchase, group) = try await refundGroup()
        if delete {
            try await transactions.delete(purchase.id)
        } else {
            var purchase = purchase
            purchase.amount = Money(minorUnits: -100, currency: .byn)
            purchase.note = "Исправленная сумма"
            try await transactions.save([purchase])
        }
        let before = try await transactions.transactions(TransactionQuery())
        let saved = await model.review.assign(group, to: gifts, always: true)
        #expect(!saved)
        #expect(model.review.errorMessage != nil)
        #expect(try await rules.rules().isEmpty)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
    }

    @Test("Ответ по возврату меняет только возврат, сохраняя закреплённую покупку")
    func saveRefundOnly() async throws {
        let (purchase, group) = try await refundGroup()
        let saved = await model.review.assign(group, to: gifts, always: true)
        #expect(saved)
        let rows = try await transactions.transactions(TransactionQuery())
        #expect(rows.first { $0.id == purchase.id } == purchase)
        let refund = try #require(rows.first { $0.id == group.transactions.first?.id })
        let rule = try #require(try await rules.rules().first)
        #expect(refund.categoryID == gifts)
        #expect(refund.categoryEvidence?.ruleID == rule.id)
    }

    @Test("Разовый ответ подтверждается после обновления списка и не убирает другой MCC")
    func manualCategoryConfirmation() async throws {
        let account = try await cardAccount()
        var shop = imported("LUNA", account: account)
        shop.mcc = 5411
        var cafe = imported("LUNA", account: account)
        cafe.mcc = 5812
        try await transactions.save([shop, cafe])
        let review = model.review
        // Без активной подписки список должен обновиться до закрытия формы.
        let original = try await transactions.transactions(TransactionQuery())
        review.receive(original)
        let group = try #require(review.merchants.first { $0.mcc == 5411 })
        var remembered: Bool?
        let saved = await review.assign(group, to: groceries, always: false) { ruleSaved in
            remembered = ruleSaved
            #expect(review.merchants.map(\.mcc) == [5812])
            #expect(review.count == 1)
        }
        #expect(saved && remembered == false)
        review.receive(original)
        #expect(review.merchants.map(\.mcc) == [5812])
        let last = try #require(review.merchants.first)
        #expect(await review.assign(last, to: gifts, always: false))
        #expect(review.count == 0 && review.groups.isEmpty)
        #expect(try await rules.rules().isEmpty)
    }

    @Test("Если операции нет в базе, ответ не создаёт правило и операцию")
    func missingMerchantAnswer() async throws {
        let missingAccount = Account(name: "Карта", kind: .card, currency: .byn)
        let item = imported("KOFEMANIYA", account: missingAccount)
        let group = try #require(UncategorizedReview.groups([item]).first)
        let saved = await model.review.assign(group, to: gifts, always: true) { _ in
            Issue.record("При отказе базы подтверждения быть не должно")
        }
        #expect(!saved)
        #expect(model.review.errorMessage != nil)
        #expect(try await rules.rules().isEmpty)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }

    @Test("Сохранение ответа: при ошибке можно повторить выбор, другие платежи не меняются")
    func retryMixedPayment() async throws {
        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let own = imported("MOBILE BANK MINSK", account: account)
        let purchase = imported("MOBILE BANK MINSK", account: account)
        let channel = try #require(QuickReview.channelGroups([own, purchase]).first)
        let selected = try #require(channel.selecting([own.id]))
        // Операция из снимка отсутствует в базе.
        let failed = await model.review.markAsTransfers(selected)
        #expect(!failed)
        #expect(model.review.errorMessage != nil)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)

        try await accounts.save(account)
        try await transactions.save([own, purchase])
        let persisted = try await transactions.transactions(TransactionQuery())
        let retried = try #require(QuickReview.channelGroups(persisted).first?.selecting([own.id]))
        let saved = await model.review.markAsTransfers(retried)
        #expect(saved)
        let rows = try await transactions.transactions(TransactionQuery())
        #expect(rows.first { $0.id == own.id }?.kind == .transfer)
        #expect(rows.first { $0.id == purchase.id }?.kind == .expense)
        #expect(try await rules.rules().isEmpty)
    }

    @Test("«Это не перевод» в карточке: операция снова расход и возвращается в «Без категории»")
    func undoTransfer() async throws {
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        let account = try await cardAccount()
        let payment = imported("MOBILE BANK MINSK", account: account, minor: -2000)
        try await transactions.save([payment])
        try await waitUntil { model.review.channels.count == 1 }

        await model.review.markAsTransfers(try #require(model.review.channels.first))
        // Список операций и разбор категорий получают изменения из независимых наблюдений.
        try await waitUntil {
            model.transaction(id: payment.id)?.kind == .transfer && model.review.count == 0
        }

        await model.undoTransfer(try #require(model.transaction(id: payment.id)))
        try await waitUntil { model.transaction(id: payment.id)?.kind == .expense }
        try await waitUntil { model.review.count == 1 }
        #expect(model.transaction(id: payment.id)?.categoryID == nil)
    }
}
