import Categorization
import Domain
@testable import FeatureTransactions
import Foundation
import Persistence
import Testing

extension TransactionsViewModelTests {
    @Test("При переходе от зачисления к расходу «Зарплата» исчезает из выбора и из расчёта доходов",
          arguments: ["", "5,001", "184467440737095516.17"])
    func creditToExpense(invalidAmount: String) async throws {
        let account = try await cardAccount()
        let salary = FinanceCategory.systemID(for: "salary")
        let credit = imported("Возврат LUNA", account: account, minor: 500)
        try await transactions.save([credit])
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil { !model.categories.isEmpty }
        var draft = TransactionDetailView.Draft(try await stored(credit), account: account)
        draft.selectCategory(salary)
        draft.amountText = invalidAmount
        draft.setExpense(true, categories: model.categories)
        let invalid = draft.applied()
        #expect(invalid == nil && draft.categoryID == nil)
        let pending = TransactionDetailView.CategoryChoice(invalid, model: model, draft: draft)
        #expect(!pending.isCredit && pending.options.allSatisfy { $0.category.kind == .expense })
        draft.amountText = "5"
        let edited = try #require(draft.applied())
        let choice = TransactionDetailView.CategoryChoice(edited, model: model)
        #expect(draft.categoryID == nil && edited.categoryID == nil)
        #expect(choice.options.allSatisfy { $0.category.kind == .expense })
        #expect(!model.pickerCategories(kind: .expense, current: salary).contains { $0.category.id == salary })
        #expect(try await model.save(edited, original: draft.original, account: draft.account) == nil)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.amount == credit.amount.negated && saved.kind == .expense && saved.categoryID == nil)
        let period = DateInterval(start: credit.bookedAt.addingTimeInterval(-60), duration: 120)
        let analytics = GRDBAnalyticsRepository(database: database)
        var summaries = analytics.observeSummaries([period], convertingTo: nil).makeAsyncIterator()
        let summary = try #require(try await summaries.next()?.first)
        try #require(!summary.isIncomplete)
        let total = try #require(summary.incomeExpense(in: .byn))
        #expect(total.income.isZero && total.expense == credit.amount && total.balance == saved.amount)
        #expect(try await rules.rules().isEmpty)
    }

    @Test("Переход к доходу не создаёт возврат, явный выбор расходной категории создаёт его без смены знака")
    func expenseToCredit() async throws {
        let account = try await cardAccount()
        let purchase = imported("LUNA", account: account, minor: -500, categoryID: groceries, locked: true)
        try await transactions.save([purchase])
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil { !model.categories.isEmpty }
        var draft = TransactionDetailView.Draft(try await stored(purchase), account: account)
        draft.setExpense(false, categories: model.categories)
        let income = try #require(draft.applied())
        let choice = TransactionDetailView.CategoryChoice(income, model: model)
        #expect(choice.isCredit && !choice.isRefund && income.categoryID == nil)
        #expect(income.amount == purchase.amount.negated)
        draft.selectCategory(gifts)
        let refund = try #require(draft.applied())
        #expect(TransactionDetailView.CategoryChoice(refund, model: model).expenseReduction == income.amount)
        // Расходная категория возврата совместима и с обычным списанием.
        draft.setExpense(true, categories: model.categories)
        #expect(draft.categoryID == gifts)
        draft.setExpense(false, categories: model.categories)
        let salary = FinanceCategory.systemID(for: "salary")
        draft.selectCategory(salary)
        let edited = try #require(draft.applied())
        let offer = try #require(try await model.save(edited, original: draft.original, account: draft.account))
        #expect(offer.side == .income && offer.category.id == salary)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.amount == income.amount && saved.kind == .income && saved.categoryID == salary)
        #expect(saved.categoryLocked && saved.categoryEvidence == nil)
        #expect(try await rules.rules().isEmpty)
    }

    @Test("До загрузки каталога смена знака сохраняет подтверждение расхода и MCC, но исключает доход",
          arguments: [false, true], [false, true])
    func signedCategoryBeforeObservation(refund: Bool, locked: Bool) async throws {
        let account = try await cardAccount()
        let category = refund ? groceries : FinanceCategory.systemID(for: "salary")
        var original = imported(refund ? "Возврат LUNA" : "LUNA", account: account, minor: 500,
                                categoryID: category, locked: locked)
        if !locked {
            let rule = try #require(AlwaysRule.make(for: original, categoryID: category, existing: []))
            original = original.applying(rule.evidence(userConfirmed: true))
        }
        original.retainHoldMCC(5812)
        try await transactions.save([original])
        #expect(model.categories.isEmpty)
        var draft = TransactionDetailView.Draft(try await stored(original), account: account)
        draft.setExpense(true, categories: model.categories)
        draft.setExpense(false, categories: model.categories)
        #expect(draft.applied() == draft.original)
        draft.setExpense(true, categories: model.categories)
        let edited = try #require(draft.applied())
        if refund { #expect(edited.categoryID == groceries && edited.confirmedHoldMCC == 5812) }
        #expect(try await model.save(edited, original: draft.original, account: draft.account) == nil)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.kind == .expense && saved.amount == original.amount.negated)
        #expect(saved.categoryID == (refund ? groceries : nil))
        #expect(saved.mcc == nil && saved.confirmedHoldMCC == (refund ? 5812 : nil))
        #expect(saved.holdDecisionSource?.merchantRaw == (refund ? original.merchantRaw : nil))
        if refund {
            #expect(saved.categoryLocked == locked && saved.categoryEvidence == original.categoryEvidence)
        } else {
            #expect(!saved.categoryLocked && saved.categoryEvidence == nil)
            #expect(UncategorizedReview.isPending(saved) && saved.canLinkAutomatically)
        }
    }

    @Test("Явное снятие категории возврата убирает MCC холда и не отменяется сменой типа")
    func clearConfirmedRefund() async throws {
        let account = try await cardAccount()
        let item = imported("Возврат LUNA", account: account, minor: 500)
        let rule = try #require(AlwaysRule.make(for: item, categoryID: groceries, existing: []))
        var original = item.applying(rule.evidence(userConfirmed: true))
        original.retainHoldMCC(5812)
        try await transactions.save([original])
        var draft = TransactionDetailView.Draft(try await stored(original), account: account)
        draft.selectCategory(nil)
        draft.setExpense(true, categories: model.categories)
        draft.setExpense(false, categories: model.categories)
        let edited = try #require(draft.applied())
        #expect(try await model.save(edited, original: draft.original, account: draft.account) == nil)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.amount == original.amount && saved.categoryLocked && saved.categoryID == nil)
        #expect(saved.categoryEvidence == nil && saved.confirmedHoldMCC == nil)
        #expect(saved.holdDecisionSource == nil && !saved.canLinkAutomatically)
        #expect(!UncategorizedReview.isPending(saved))
    }

    @Test("Повторный выбор дохода или возврата без смены ID закрепляет только выбранную операцию",
          arguments: [false, true])
    func reselectCreditCategory(refund: Bool) async throws {
        let account = try await cardAccount()
        let item = imported(refund ? "Возврат LUNA" : "LUNA", account: account, minor: 500)
        let id = refund ? groceries : FinanceCategory.systemID(for: "salary")
        let rule = try #require(AlwaysRule.make(for: item, categoryID: id, existing: []))
        let original = item.applying(rule.evidence(userConfirmed: false))
        try await transactions.save([original])
        var draft = TransactionDetailView.Draft(try await stored(original), account: account)
        if refund {
            let catalog = try await GRDBCategoryRepository(database: database).categories()
            draft.setExpense(true, categories: catalog)
            let debit = try #require(draft.applied())
            #expect(debit.categoryID == groceries && !debit.categoryLocked)
            #expect(debit.categoryEvidence == original.categoryEvidence)
            draft.setExpense(false, categories: catalog)
            #expect(draft.applied() == draft.original)
        }
        draft.selectCategory(id)
        let edited = try #require(draft.applied())
        #expect(edited != draft.original)
        #expect(try await model.save(edited, original: draft.original, account: draft.account) == nil)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.categoryID == id && saved.categoryLocked && saved.categoryEvidence == nil)
        #expect(saved.kind == .income && saved.amount == original.amount)
        #expect(try await rules.rules().isEmpty)
    }

    @Test("Повторный выбор той же категории защищает возврат и покупку от «Всегда, и для прошлых»",
          arguments: [false, true])
    func repeatChoiceProtectsPast(backToExpense: Bool) async throws {
        let account = try await cardAccount()
        let purchase = imported("LUNA", account: account, minor: -500)
        let automatic = try #require(AlwaysRule.make(for: purchase, categoryID: groceries, existing: []))
        let original = purchase.applying(automatic.evidence(userConfirmed: false))
        let other = imported("LUNA", account: account).applying(automatic.evidence(userConfirmed: false))
        let current = imported("LUNA", account: account, minor: -200)
        try await transactions.save([original, other, current])
        let catalog = try await GRDBCategoryRepository(database: database).categories()
        var draft = TransactionDetailView.Draft(try await stored(original), account: account)
        draft.setExpense(false, categories: catalog)
        #expect(draft.categoryID == nil)
        draft.selectCategory(groceries)
        if backToExpense { draft.setExpense(true, categories: catalog) }
        let edited = try #require(draft.applied())
        #expect(edited != draft.original)
        #expect(try await model.save(edited, original: draft.original, account: draft.account) == nil)
        let before = try await transactions.transactions(TransactionQuery())
        let saved = try #require(before.first { $0.id == original.id })
        #expect(saved.amount.minorUnits == (backToExpense ? -500 : 500))
        #expect(saved.categoryID == groceries && saved.categoryLocked && saved.categoryEvidence == nil)
        #expect(try await rules.rules().isEmpty)

        var next = TransactionDetailView.Draft(try await stored(current), account: account)
        next.selectCategory(gifts)
        let changed = try #require(next.applied())
        let offer = try #require(try await model.save(changed, original: next.original, account: next.account))
        #expect(!saved.canLinkAutomatically && other.canLinkAutomatically)
        #expect(offer.past.map(\.id) == [other.id])
        await model.acceptAlways(offer, applyToPast: true)
        let after = try await transactions.transactions(TransactionQuery())
        #expect(after.first { $0.id == original.id } == saved)
        #expect(after.first { $0.id == other.id }?.categoryID == gifts)
    }

    @Test("Правка названия и возврат к исходному типу без выбора сохраняют автоназначение",
          arguments: [false, true], [false, true])
    func automaticChoiceUnchanged(credit: Bool, roundTrip: Bool) async throws {
        let account = try await cardAccount()
        let item = imported("LUNA", account: account, minor: credit ? 500 : -500)
        let id = credit ? FinanceCategory.systemID(for: "salary") : groceries
        let rule = try #require(AlwaysRule.make(for: item, categoryID: id, existing: []))
        let original = item.applying(rule.evidence(userConfirmed: false))
        try await transactions.save([original])
        let catalog = try await GRDBCategoryRepository(database: database).categories()
        var draft = TransactionDetailView.Draft(try await stored(original), account: account)
        if roundTrip {
            draft.setExpense(credit, categories: catalog)
            #expect(draft.categoryID == nil)
            draft.setExpense(!credit, categories: catalog)
        }
        #expect(draft.applied() == draft.original)
        draft.title = "Луна"
        let edited = try #require(draft.applied())
        #expect(try await model.save(edited, original: draft.original, account: draft.account) == nil)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.merchantNormalized == "Луна" && saved.amount == original.amount)
        #expect(!saved.categoryLocked && saved.categoryID == id)
        #expect(saved.categoryEvidence == original.categoryEvidence)
    }

    @Test("Сброс при смене знака не закрепляет пустую категорию, явное снятие закрепляет",
          arguments: [false, true], [false, true])
    func clearCategoryOnSwitch(credit: Bool, explicit: Bool) async throws {
        let account = try await cardAccount()
        let item = imported("LUNA", account: account, minor: credit ? 500 : -500)
        let id = credit ? FinanceCategory.systemID(for: "salary") : groceries
        let rule = try #require(AlwaysRule.make(for: item, categoryID: id, existing: []))
        let original = item.applying(rule.evidence(userConfirmed: false))
        try await transactions.save([original])
        let catalog = try await GRDBCategoryRepository(database: database).categories()
        var draft = TransactionDetailView.Draft(try await stored(original), account: account)
        draft.setExpense(credit, categories: catalog)
        if explicit { draft.selectCategory(nil) }
        let edited = try #require(draft.applied())
        #expect(try await model.save(edited, original: draft.original, account: draft.account) == nil)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.amount == original.amount.negated && saved.categoryID == nil)
        #expect(saved.categoryEvidence == nil && saved.categoryLocked == explicit)
        #expect(UncategorizedReview.isPending(saved) == !explicit)
    }

    @Test("Отброшенный выбор не закрепляет пустую категорию при возврате к исходному знаку",
          arguments: [false, true], [false, true])
    func discardedChoiceAfterRoundTrip(credit: Bool, locked: Bool) async throws {
        let account = try await cardAccount()
        let salary = FinanceCategory.systemID(for: "salary")
        let initial = credit ? salary : groceries
        let replacement = credit ? gifts : salary
        let catalog = try await GRDBCategoryRepository(database: database).categories()
        #expect(model.categories.isEmpty)
        for categories in [catalog, model.categories] {
            var original = imported("LUNA", account: account, minor: credit ? 500 : -500,
                                    categoryID: initial, locked: locked)
            if !locked {
                let rule = try #require(AlwaysRule.make(for: original, categoryID: initial, existing: []))
                original = original.applying(rule.evidence(userConfirmed: false))
            }
            try await transactions.save([original])
            var draft = TransactionDetailView.Draft(try await stored(original), account: account)
            draft.setExpense(credit, categories: categories)
            draft.selectCategory(replacement)
            draft.setExpense(!credit, categories: categories)
            let edited = try #require(draft.applied())
            if credit || !categories.isEmpty {
                #expect(edited.categoryID == nil && !edited.categoryLocked)
            }
            // Последний выбор восстанавливается лишь там, где он совместим.
            var back = draft
            back.setExpense(credit, categories: categories)
            let restored = try #require(back.applied())
            #expect(restored.categoryID == replacement && restored.categoryLocked)

            #expect(try await model.save(edited, original: draft.original, account: draft.account) == nil)
            let rows = try await transactions.transactions(TransactionQuery())
            let saved = try #require(rows.first { $0.id == original.id })
            #expect(saved.amount == original.amount && saved.kind == original.kind)
            #expect(saved.categoryID == nil && saved.categoryEvidence == nil && !saved.categoryLocked)
            #expect(UncategorizedReview.isPending(saved) && saved.canLinkAutomatically)

            // Повторно открываем пустую категорию и на этот раз явно оставляем её пустой.
            var next = TransactionDetailView.Draft(saved, account: account)
            next.title = "Луна"
            next.setExpense(credit, categories: categories)
            next.selectCategory(nil)
            next.setExpense(!credit, categories: categories)
            #expect(next.title == "Луна")
            let cleared = try #require(next.applied())
            #expect(try await model.save(cleared, original: next.original, account: next.account) == nil)
            let after = try await transactions.transactions(TransactionQuery())
            let protected = try #require(after.first { $0.id == saved.id })
            #expect(protected.merchantNormalized == "Луна" && protected.merchantRaw == "LUNA")
            #expect(protected.categoryID == nil && protected.categoryLocked)
            #expect(!UncategorizedReview.isPending(protected) && !protected.canLinkAutomatically)
        }
        #expect(try await rules.rules().isEmpty)
    }

    @Test("До получения типа категории карточка не относит зачисление к доходам или расходам",
          arguments: [false, true])
    func creditBeforeCatalog(refund: Bool) async throws {
        let account = try await cardAccount()
        let id = refund ? groceries : FinanceCategory.systemID(for: "salary")
        var item = imported(refund ? "LUNA" : "Возврат LUNA", account: account, minor: 500,
                            categoryID: id, locked: true)
        item.merchantNormalized = "Магазин Луна"
        try await transactions.save([item])
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        var draft = TransactionDetailView.Draft(saved, account: account)
        let editor = TransactionDetailView(model: model, transactionID: saved.id)
        let pending = TransactionDetailView.CategoryChoice(draft.applied(), model: model, draft: draft)
        let loading = editor.categoryPicker(for: .init(get: { draft }, set: { draft = $0 }), choice: pending)
        #expect(loading.selection == id && loading.selected == nil && loading.unavailableID == nil)
        #expect(pending.isCredit && pending.categoryKindPending)
        #expect(!pending.isRefund && !pending.countsAsIncome)
        #expect(pending.expenseReduction == nil)

        draft.setExpense(true, categories: model.categories)
        var debit = draft
        #expect(draft.title == "Магазин Луна")
        draft.setExpense(false, categories: model.categories)
        let edited = try #require(draft.applied())
        #expect(draft.title == "Магазин Луна" && edited == saved)
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil { !model.categories.isEmpty }
        // Если каталог пришёл на стороне списания, доход теперь несовместим,
        // но это не удалённая категория. Возврат сохраняет выбранное имя.
        let debitPicker = editor.categoryPicker(
            for: .init(get: { debit }, set: { debit = $0 }),
            choice: .init(debit.applied(), model: model, draft: debit)
        )
        #expect(debitPicker.selection == (refund ? groceries : nil))
        #expect(debitPicker.selected?.id == (refund ? groceries : nil))
        #expect(debitPicker.unavailableID == nil)
        debit.setExpense(false, categories: model.categories)
        #expect(debit.applied() == saved)
        let ready = TransactionDetailView.CategoryChoice(edited, model: model, draft: draft)
        let picker = editor.categoryPicker(for: .init(get: { draft }, set: { draft = $0 }), choice: ready)
        #expect(picker.selected?.id == id && picker.unavailableID == nil)
        #expect(!ready.categoryKindPending && ready.isRefund == refund)
        #expect(ready.countsAsIncome == !refund)
        #expect(ready.expenseReduction == (refund ? saved.amount : nil))
    }

    @Test("Явный доход вместо возврата не спорит с покупками, MCC по-прежнему проверяется",
          arguments: [nil, 5411, 5812, 9999] as [Int?], [false, true])
    func manualIncomeOverridesRefund(code: Int?, fromHold: Bool) async throws {
        let account = try await cardAccount()
        let other = try await cardAccount()
        let salary = FinanceCategory.systemID(for: "salary")
        let purchase = imported("LUNA", account: account, categoryID: groceries, locked: true)
        var marked = imported("Возврат LUNA", account: account, minor: 500)
        if fromHold {
            // Банк провёл разобранный холд без MCC. Затем пользователь исправил категорию.
            marked.categoryID = groceries
            marked.categoryLocked = true
            marked.retainHoldMCC(code)
        } else {
            marked.mcc = code
        }
        try await transactions.save([purchase, marked])
        var draft = TransactionDetailView.Draft(try await stored(marked), account: account)
        draft.selectCategory(salary)
        let edited = try #require(draft.applied())
        #expect(try await model.save(edited, original: draft.original, account: draft.account) == nil)
        #expect(try await rules.rules().isEmpty)
        let history = try await rules.merchantHistory(for: ["luna"])
        #expect(history.categories(for: "luna", side: .expense) == [groceries])
        #expect(history.categories(for: "luna", side: .income) == [salary])
        let codes: Set<Int> = code.map { [$0] } ?? []
        #expect(history.codes(for: "luna", side: .expense, onlyConfirmed: true) == codes)
        #expect(history.codes(for: "luna", side: .income, onlyConfirmed: false).isEmpty)

        let next = imported("LUNA", account: other)
        let income = imported("LUNA", account: other, minor: 700)
        let rows = try await transactions.transactions(TransactionQuery()) + [next, income]
        let saved = try #require(rows.first { $0.id == marked.id })
        #expect(saved.historyMCC == code && saved.mcc == (fromHold ? nil : code))
        let index = QuickReview.SuggestionIndex(rows, categoryKinds: try await rules.categoryKinds())
        let groups = UncategorizedReview.groups(rows, index: index)
        let expenses = try #require(groups.first { $0.isExpense })
        let receipts = try #require(groups.first { !$0.isExpense })
        #expect(receipts.conflict == nil && receipts.transactions == [income])
        let incompatible = code == 5812 || code == 9999
        #expect((expenses.conflict != nil) == incompatible)
        #expect(expenses.conflict?.categories.contains(salary) != true)
        if code == 5812 {
            #expect(Set(expenses.conflict?.categories ?? []) == [groceries, FinanceCategory.systemID(for: "cafes")])
        }

        let rule = try #require(AlwaysRule.make(for: purchase, categoryID: groceries, existing: []))
        try await rules.save(rule)
        let categorizer = RuleBasedTransactionCategorizer(repository: rules)
        let question = try #require(UncategorizedReview.groups(rows, rules: [rule], index: index).first { $0.isExpense })
        #expect(question.conflict?.reason == (incompatible ? .mcc : nil))
        #expect(question.conflict?.conflictingMCC == (incompatible ? code : nil))
        let expected = incompatible ? nil : groceries
        #expect(try await categorizer.categorize([next]).first?.categoryID == expected)
        let backfill = try await categorizer.categorizeHistory(rows)
        #expect(backfill.first { $0.id == next.id }?.categoryID == expected)
        #expect(backfill.first { $0.id == marked.id }?.categoryID == salary)
    }

    @Test("После правки возврата без ключа MCC холда ограничивает только перенос в другой банк",
          arguments: [5411, 5812, 9999])
    func postedRefundWithoutKey(code: Int) async throws {
        let account = try await cardAccount()
        let other = try await cardAccount()
        let salary = FinanceCategory.systemID(for: "salary")
        var posted = imported("REFUND ATM LUNA", account: account, minor: 500, categoryID: groceries, locked: true)
        posted.retainHoldMCC(code)
        // Без MCC проведения описание похоже на снятие. Учить по нему нельзя.
        #expect(AlwaysRule.merchantKey(for: posted) == nil)
        try await transactions.save([posted])
        var draft = TransactionDetailView.Draft(try await stored(posted), account: account)
        draft.selectCategory(salary)
        let edited = try #require(draft.applied())
        #expect(try await model.save(edited, original: draft.original, account: draft.account) == nil)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.categoryID == salary && saved.categoryLocked && saved.amount == posted.amount)
        #expect(saved.mcc == nil && saved.historyMCC == code)
        let history = try await rules.merchantHistory(for: ["luna"])
        #expect(history.categories(for: "luna", side: .income) == [salary])
        #expect(history.categories(for: "luna", side: .expense).isEmpty)
        #expect(history.codes(for: "luna", side: .expense, onlyConfirmed: true) == [code])

        let local = imported("LUNA", account: account)
        let next = imported("LUNA", account: other)
        let rule = try #require(AlwaysRule.make(for: local, categoryID: groceries, existing: []))
        try await rules.save(rule)
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        let expected = code == 5411 ? groceries : nil
        let results = try await engine.categorize([local, next])
        #expect(results.map(\.categoryID) == [groceries, expected])
        let rows = [saved, next]
        let index = QuickReview.SuggestionIndex(rows, categoryKinds: try await rules.categoryKinds())
        let group = try #require(UncategorizedReview.groups(rows, rules: [rule], index: index).first)
        #expect(group.conflict?.reason == (code == 5411 ? nil : .mcc))
        #expect(group.conflict?.conflictingMCC == (code == 5411 ? nil : code))
        let backfill = try await engine.categorizeHistory(rows)
        #expect(backfill.map(\.categoryID) == [salary, expected])
    }

    @Test("После ручного выбора дохода только MCC из выписки даёт подсказку для покупки без конфликта",
          arguments: [false, true])
    func refundCodeSuggestion(fromHold: Bool) async throws {
        let account = try await cardAccount()
        let salary = FinanceCategory.systemID(for: "salary")
        var credit = imported("Возврат LUNA", account: account, minor: 500, categoryID: salary, locked: true)
        if fromHold { credit.retainHoldMCC(5812) } else { credit.mcc = 5812 }
        let rows = [credit, imported("ORBIT", account: account, categoryID: gifts, locked: true),
                    imported("LUNA", account: account)]
        let index = QuickReview.SuggestionIndex(rows, categoryKinds: try await rules.categoryKinds())
        let group = try #require(UncategorizedReview.groups(rows, index: index).first)
        #expect(group.isExpense && group.conflict == nil)
        let catalog = try await GRDBCategoryRepository(database: database).categories()
        let ids = QuickReview.suggestions(for: group, index: index, categories: catalog)
        #expect(ids.first == (fromHold ? gifts : FinanceCategory.systemID(for: "cafes")))
    }

    @Test("После уточнения описания прямой ответ важнее пометки банка, срабатывание правила такого права не даёт",
          arguments: [false, true])
    func userChoiceInMerchantHistory(confirmed: Bool) async throws {
        let account = try await cardAccount()
        let salary = FinanceCategory.systemID(for: "salary")
        let receipt = imported("LUNA", account: account, minor: 500)
        let rule = try #require(AlwaysRule.make(for: receipt, categoryID: salary, existing: []))
        var posted = receipt.applying(rule.evidence(userConfirmed: confirmed))
        posted.merchantRaw = "REFUND LUNA"
        posted.mcc = 5812
        try await transactions.save([posted])
        let history = try await rules.merchantHistory(for: ["luna"])
        #expect(history.categories(for: "luna", side: .income).contains(salary) == confirmed)
        #expect(history.codes(for: "luna", side: .expense, onlyConfirmed: false) == [5812])
        #expect(history.codes(for: "luna", side: .expense, onlyConfirmed: true).contains(5812) == confirmed)
    }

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
        let byID = Set(history.compactMap(\.categoryID)).sorted { $0.rawValue < $1.rawValue }
        #expect(ids.last == byID.first)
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

        var draft = TransactionDetailView.Draft(original, account: account)
        draft.selectCategory(gifts)
        let edited = try #require(draft.applied())
        let preview = TransactionDetailView.CategoryChoice(edited, model: model)
        #expect(preview.isRefund && preview.expenseReduction == credit.amount)
        #expect(try await transactions.transactions(TransactionQuery()) == [original])
        #expect(try await model.save(edited, original: draft.original, account: draft.account) == nil)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.amount == credit.amount && saved.kind == .income)
        #expect(saved.categoryID == gifts && saved.categoryLocked && saved.categoryEvidence == nil)
        #expect(try await rules.rules().isEmpty)

        let interval = DateInterval(start: saved.bookedAt.addingTimeInterval(-60), duration: 120)
        let analytics = GRDBAnalyticsRepository(database: database)
        var summaries = analytics.observeSummaries([interval], convertingTo: nil).makeAsyncIterator()
        let summary = try #require(try await summaries.next()?.first)
        try #require(!summary.isIncomplete)
        let total = try #require(summary.incomeExpense(in: .byn))
        let expenses = try #require(summary.expenses(in: .byn))
        #expect(total.income.isZero && total.expense == saved.amount.negated && total.balance == saved.amount)
        #expect(expenses.first { $0.categoryID == gifts }?.amount == credit.amount.negated)

        // Можно вернуться к доходу или снять категорию без смены знака.
        for id in [salary, nil] {
            var reopened = TransactionDetailView.Draft(saved, account: account)
            reopened.selectCategory(id)
            let receipt = try #require(reopened.applied())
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
        #expect(!hint.categoryKindPending && hint.countsAsIncome)
        let purchase = TransactionDetailView.CategoryChoice(imported("LUNA", account: account), model: model)
        #expect(!purchase.isCredit && !purchase.isRefund && purchase.expenseReduction == nil)
        #expect(!purchase.countsAsIncome)
        #expect(!purchase.options.isEmpty && purchase.options.allSatisfy { $0.category.kind == .expense })
        var transfer = marked
        transfer.kind = .transfer
        let excluded = TransactionDetailView.CategoryChoice(transfer, model: model)
        #expect(!excluded.isCredit && !excluded.isRefund && excluded.expenseReduction == nil && excluded.options.isEmpty)
        #expect(!excluded.countsAsIncome)
    }

    @Test("Правка возврата без покупки до загрузки каталога не предлагает правило на все поступления")
    func refundBeforeObservation() async throws {
        let account = try await cardAccount()
        let credit = imported("LUNA", account: account, minor: 500)
        try await transactions.save([credit])
        var draft = TransactionDetailView.Draft(try await stored(credit), account: account)
        draft.selectCategory(gifts)
        let edited = try #require(draft.applied())
        #expect(try await model.save(edited, original: draft.original, account: draft.account) == nil)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.amount == credit.amount && saved.categoryLocked && saved.categoryID == gifts)
        #expect(try await rules.rules().isEmpty)
    }
}
