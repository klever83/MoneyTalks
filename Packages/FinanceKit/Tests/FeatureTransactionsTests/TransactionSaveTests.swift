import Categorization
import Domain
@testable import FeatureTransactions
import Foundation
@testable import Persistence
import Testing

extension TransactionsViewModelTests {
    @Test("±13,77 BYN: отказ на границе, исправление и ровно одна операция", arguments: [false, true])
    func retryManualBalance(isExpense: Bool) async throws {
        let sign: Int64 = isExpense ? -1 : 1
        let account = try await cardAccount(opening: sign * 1_377)
        var draft = ManualTransactionDraft(
            account: account, isExpense: isExpense, amount: Decimal(Int64.max) / 100, title: "Тест",
            categoryID: isExpense ? gifts : FinanceCategory.systemID(for: "salary"),
            date: Date(timeIntervalSince1970: 1_700_000_000), note: "Оставить"
        )
        var save = TransactionSaveState()
        #expect(save.begin() == true)
        #expect(save.begin() == false)
        do {
            try await model.addManual(draft)
            Issue.record("Остаток вышел за пределы")
        } catch {
            #expect(error as? MoneyError == .outOfRange)
            save.fail(error)
        }
        #expect(!save.isSaving)
        #expect(save.errorMessage == String(localized: "После операции остаток на счёте выйдет за допустимые пределы. Исправьте сумму и повторите попытку."))
        #expect(model.errorMessage == nil)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)

        save.errorMessage = nil
        draft.amount = Decimal(Int64.max - 1_377) / 100
        #expect(save.begin() == true)
        try await model.addManual(draft)
        #expect(save.begin() == false)
        // Даже повторная доставка за пределами формы не должна перезаписать платёж.
        draft.note = "Запоздалый ввод"
        await #expect(throws: TransactionReviewError.changed) { try await model.addManual(draft) }
        let rows = try await transactions.transactions(TransactionQuery())
        #expect(rows.count == 1)
        let saved = try #require(rows.first)
        #expect(saved.accountID == account.id && saved.amount.minorUnits == sign * (Int64.max - 1_377))
        #expect(saved.kind == (isExpense ? .expense : .income))
        #expect(saved.categoryID == draft.categoryID && saved.categoryLocked)
        #expect(saved.id == draft.id && saved.merchantRaw == draft.title)
        #expect(saved.note == "Оставить" && saved.bookedAt == draft.date)
        var balances = accounts.observeBalances().makeAsyncIterator()
        #expect(try await balances.next()?[account.id]?.minorUnits == sign * Int64.max)
    }

    @Test("Правка на обеих границах: отказ не меняет исходную строку, повтор сохраняет поля и предлагает правило",
          arguments: [false, true])
    func retryEditedBalance(isExpense: Bool) async throws {
        let sign: Int64 = isExpense ? -1 : 1
        let account = try await cardAccount(opening: sign)
        let item = imported("LUNA", account: account, minor: -sign)
        try await transactions.save([item])
        let original = try await stored(item)
        var draft = TransactionDetailView.Draft(original, account: account)
        draft.setExpense(isExpense, categories: model.categories)
        draft.amountText = "92233720368547758,07"
        draft.selectCategory(isExpense ? gifts : FinanceCategory.systemID(for: "salary"))
        draft.title = "Новое название"
        draft.date = Date(timeIntervalSince1970: 1_700_000_000)
        draft.note = "Заметка"
        let edited = try #require(draft.applied())
        await #expect(throws: MoneyError.outOfRange) {
            try await model.save(edited, original: draft.original, account: draft.account)
        }
        #expect(try await stored(item) == original)
        #expect(try await rules.rules().isEmpty)

        draft.amountText = "92233720368547758,06"
        let corrected = try #require(draft.applied())
        let offer = try #require(try await model.save(corrected, original: draft.original, account: draft.account))
        #expect(offer.side == (isExpense ? .expense : .income))
        let rows = try await transactions.transactions(TransactionQuery())
        #expect(rows.count == 1)
        let saved = try #require(rows.first)
        #expect(saved.id == original.id && saved.amount.minorUnits == sign * (Int64.max - 1))
        #expect(saved.kind == (isExpense ? .expense : .income))
        #expect(saved.categoryID == draft.categoryID && saved.categoryLocked)
        #expect(saved.merchantNormalized == draft.title && saved.note == draft.note && saved.bookedAt == draft.date)
    }

    @Test("Отсутствующую категорию и сбой SQLite различаем при повторе того же черновика", arguments: [false, true])
    func retryStorageError(edit: Bool) async throws {
        let account = try await cardAccount()
        let category = FinanceCategory(name: "Тест", systemImage: "cart", colorHex: "123456", kind: .expense)
        let draft = ManualTransactionDraft(
            account: account, isExpense: true, amount: 10, title: "LUNA", categoryID: category.id, date: .now, note: "Тест"
        )
        if edit { try await transactions.save([imported("LUNA", account: account)]) }
        let before = try await transactions.transactions(TransactionQuery())
        func submit() async throws {
            if let original = before.first {
                var edited = original
                edited.note = draft.note
                edited.categoryID = draft.categoryID
                _ = try await model.save(edited, original: original, account: account)
            } else {
                try await model.addManual(draft)
            }
        }

        await #expect(throws: CategoryError.unavailable) { try await submit() }
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        try await GRDBCategoryRepository(database: database).save(category)

        // Временный триггер прерывает запись уже после всех проверок.
        let action = edit ? "UPDATE" : "INSERT"
        try await database.write { db in
            try db.execute(sql: """
                CREATE TEMP TRIGGER reject_draft BEFORE \(action) ON transactions
                BEGIN SELECT RAISE(ABORT, 'Отказ записи'); END
                """)
        }
        var save = TransactionSaveState()
        #expect(save.begin() == true)
        do {
            try await submit()
            Issue.record("SQLite не отклонила запись")
        } catch {
            save.fail(error)
        }
        #expect(save.errorMessage == String(localized: "Не удалось сохранить операцию. Проверьте данные и повторите попытку."))
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        try await database.write { try $0.execute(sql: "DROP TRIGGER reject_draft") }
        save.errorMessage = nil
        #expect(save.begin() == true)
        try await submit()
        let rows = try await transactions.transactions(TransactionQuery())
        #expect(rows.count == 1)
        let saved = try #require(rows.first)
        #expect(!edit || saved.id == before.first?.id)
        #expect(saved.categoryID == category.id && saved.categoryLocked && saved.note == draft.note)
    }

    @Test("Удаление категории между отказом по остатку и повтором не меняет базу до нового выбора",
          arguments: [false, true], [false, true])
    func deletedCategoryOnRetry(edit: Bool, clear: Bool) async throws {
        let categories = GRDBCategoryRepository(database: database)
        let selected = FinanceCategory(name: "Выбор", systemImage: "cart", colorHex: "123456", kind: .expense)
        try await categories.save(selected)
        let account = try await cardAccount(opening: -1_377)
        if edit { try await transactions.save([imported("LUNA", account: account)]) }
        let before = try await transactions.transactions(TransactionQuery())
        try #require(before.count == (edit ? 1 : 0))
        if let original = before.first { try #require(UncategorizedReview.isPending(original)) }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        var draft = ManualTransactionDraft(
            account: account, isExpense: true, amount: Decimal(Int64.max) / 100, title: "LUNA",
            categoryID: selected.id, date: date, note: "Сохранить заметку"
        )
        var fields = before.first.map { TransactionDetailView.Draft($0, account: account) }
        fields?.amountText = "92233720368547758,07"
        fields?.selectCategory(selected.id)
        fields?.note = draft.note
        fields?.date = date
        func submit() async throws -> AlwaysOffer? {
            if let fields {
                let edited = try #require(fields.applied())
                return try await model.save(edited, original: fields.original, account: fields.account)
            }
            try await model.addManual(draft)
            return nil
        }

        await #expect(throws: MoneyError.outOfRange) { try await submit() }
        try await categories.delete(selected.id)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        draft.amount = 7
        fields?.amountText = "7"
        var state = TransactionSaveState()
        #expect(state.begin() == true)
        do {
            _ = try await submit()
            Issue.record("Повтор привязал операцию к мягко удалённой категории")
        } catch {
            #expect(error as? CategoryError == .unavailable)
            state.fail(error)
        }
        let after = try await transactions.transactions(TransactionQuery())
        try #require(after == before)
        #expect(!state.isSaving)
        #expect(state.errorMessage == String(
            localized: "Эта категория больше недоступна. Выберите другую или «Без категории» и повторите попытку."
        ))
        #expect(draft.categoryID == selected.id && draft.note == "Сохранить заметку")
        if let fields { #expect(fields.categoryID == selected.id && fields.amountText == "7") }
        #expect(try await rules.rules().isEmpty)

        state.errorMessage = nil
        draft.categoryID = clear ? nil : gifts
        fields?.selectCategory(draft.categoryID)
        #expect(state.begin() == true)
        let offer = try await submit()
        #expect((offer != nil) == (edit && !clear))
        let rows = try await transactions.transactions(TransactionQuery())
        #expect(rows.count == 1)
        let saved = try #require(rows.first)
        #expect(saved.id == (before.first?.id ?? draft.id))
        #expect(saved.amount.minorUnits == -700 && saved.bookedAt == date && saved.note == draft.note)
        // В карточке «Без категории» — явное снятие, а при добавлении без
        // категории операция по-прежнему ждёт разбора.
        let pending = clear && !edit
        #expect(saved.categoryID == draft.categoryID && saved.categoryLocked == !pending)
        #expect(UncategorizedReview.isPending(saved) == pending)
    }

    @Test("При смене стороны виден выбор черновика, а удалённая категория требует исправления")
    func draftCategoryAfterSideChange() async throws {
        let categories = GRDBCategoryRepository(database: database)
        let bonus = FinanceCategory(name: "Премия", systemImage: "star", colorHex: "123456", kind: .income)
        try await categories.save(bonus)
        let account = try await cardAccount()
        let item = imported("LUNA", account: account)
        try await transactions.save([item])
        let original = try await stored(item)
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil { model.categories.contains { $0.id == bonus.id } }

        let editor = TransactionDetailView(model: model, transactionID: original.id)
        var draft = TransactionDetailView.Draft(original, account: account)
        func picker() throws -> TransactionCategoryPicker {
            let edited = try #require(draft.applied())
            return editor.categoryPicker(
                for: .init(get: { draft }, set: { draft = $0 }),
                choice: .init(edited, model: model, draft: draft)
            )
        }

        let expense = try picker()
        try #require(expense.selection == nil && expense.items.contains { $0.category.id == gifts })
        expense.selection = gifts
        let selected = try #require(expense.selected)
        draft.setExpense(false, categories: model.categories)
        let income = try picker()
        #expect(income.selection == gifts && income.unavailableID == nil)
        #expect(income.selected == selected)
        #expect(income.items.contains { $0.category.id == groceries })
        var hidden = selected
        hidden.isHidden = true
        try await categories.save(hidden)
        try await waitUntil { model.categories.contains { $0.id == gifts && $0.isHidden } }
        let refund = try picker()
        #expect(refund.selected?.id == gifts && refund.unavailableID == nil)
        let corrected = try #require(draft.applied())
        #expect(corrected.categoryLocked && corrected.categoryID == gifts)
        #expect(TransactionDetailView.CategoryChoice(corrected, model: model).expenseReduction == corrected.amount)
        try #require(income.items.contains { $0.category.id == bonus.id })

        refund.selection = bonus.id
        try await categories.delete(bonus.id)
        try await waitUntil { !model.categories.contains { $0.id == bonus.id } }
        let unavailable = try picker()
        #expect(unavailable.unavailableID == bonus.id)
        #expect(!unavailable.items.contains { $0.category.id == gifts })
        draft.setExpense(true, categories: model.categories)
        #expect(try picker().unavailableID == bonus.id)
        let edited = try #require(draft.applied())
        await #expect(throws: CategoryError.unavailable) {
            try await model.save(edited, original: original, account: account)
        }
        #expect(try await stored(item) == original)
        draft.setExpense(false, categories: model.categories)
        unavailable.selection = nil
        #expect(draft.categoryID == nil && unavailable.unavailableID == nil)
        let cleared = try #require(draft.applied())
        #expect(try await model.save(cleared, original: original, account: account) == nil)
        let saved = try await stored(item)
        #expect(saved.amount == original.amount.negated && saved.categoryLocked && saved.categoryID == nil)
        #expect(!saved.canLinkAutomatically && !UncategorizedReview.isPending(saved))
    }

    @Test("После отказа по остатку исправление знака сохраняет только явный выбор возврата",
          arguments: [false, true])
    func retryRefundAfterSideChange(explicit: Bool) async throws {
        let account = try await cardAccount(opening: 1)
        let item = imported("LUNA", account: account, minor: -500)
        let rule = try #require(AlwaysRule.make(for: item, categoryID: groceries, existing: []))
        try await transactions.save([item.applying(rule.evidence(userConfirmed: false))])
        let original = try await stored(item)
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil { model.categories.contains { $0.id == groceries } }

        let editor = TransactionDetailView(model: model, transactionID: original.id)
        var draft = TransactionDetailView.Draft(original, account: account)
        func picker() -> TransactionCategoryPicker {
            editor.categoryPicker(
                for: .init(get: { draft }, set: { draft = $0 }),
                choice: .init(draft.applied(), model: model, draft: draft)
            )
        }
        let category = try #require(picker().selected)
        if explicit { picker().selection = category.id }
        draft.title = "Луна"
        draft.setExpense(false, categories: model.categories)
        draft.amountText = "92233720368547758,07"
        let invalid = try #require(draft.applied())
        await #expect(throws: MoneyError.outOfRange) {
            try await model.save(invalid, original: draft.original, account: draft.account)
        }
        #expect(try await stored(item) == original)
        #expect(picker().selected == (explicit ? category : nil))
        #expect(picker().unavailableID == nil && draft.title == "Луна")

        draft.amountText = "5"
        let edited = try #require(draft.applied())
        #expect(try await model.save(edited, original: draft.original, account: draft.account) == nil)
        let saved = try await stored(item)
        #expect(saved.amount == item.amount.negated && saved.merchantNormalized == draft.title)
        #expect(saved.categoryID == (explicit ? groceries : nil) && saved.categoryLocked == explicit)
        #expect(saved.categoryEvidence == nil && saved.canLinkAutomatically == !explicit)
        #expect(UncategorizedReview.isPending(saved) == !explicit)
        #expect(try await rules.rules().isEmpty)
    }

    @Test("Старую привязку к удалённой категории можно убрать или заменить только явно",
          arguments: [false, true], [false, true])
    func repairOrphanedCategory(clear: Bool, switchBeforeCatalog: Bool) async throws {
        let categories = GRDBCategoryRepository(database: database)
        let removed = FinanceCategory(name: "Старая", systemImage: "cart", colorHex: "123456", kind: .expense)
        try await categories.save(removed)
        try await categories.delete(removed.id)

        // Воспроизводим строку старой версии напрямую. Репозиторий больше
        // не разрешает создавать такую ссылку даже за пределами формы.
        let account = try await cardAccount()
        let item = imported("LUNA", account: account, categoryID: removed.id, locked: true)
        try await database.write { db in try TransactionRecord(item).insert(db) }
        let original = try await stored(item)
        try #require(original.categoryID == removed.id && original.categoryLocked)

        var draft = TransactionDetailView.Draft(original, account: account)
        let editor = TransactionDetailView(model: model, transactionID: original.id)
        if switchBeforeCatalog {
            try #require(model.categories.isEmpty)
            draft.setExpense(false, categories: model.categories)
            let pending = try #require(draft.applied())
            #expect(pending.categoryID == removed.id && pending.categoryLocked)
            let choice = TransactionDetailView.CategoryChoice(pending, model: model, draft: draft)
            #expect(choice.categoryKindPending && !choice.countsAsIncome && !choice.isRefund)
            let loading = editor.categoryPicker(for: .init(get: { draft }, set: { draft = $0 }), choice: choice)
            #expect(loading.selection == removed.id && loading.unavailableID == nil)
            await #expect(throws: CategoryError.unavailable) { try await model.save(draft) }
            try #require(try await stored(item) == original)
            draft.setExpense(true, categories: model.categories)
            #expect(draft.applied() == original)
            draft.setExpense(false, categories: model.categories)
        }
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil { model.categories.contains { $0.id == gifts } }
        let picker = editor.categoryPicker(
            for: .init(get: { draft }, set: { draft = $0 }),
            choice: .init(draft.applied(), model: model, draft: draft)
        )
        #expect(picker.unavailableID == removed.id)
        draft.note = "Исправлено"
        await #expect(throws: CategoryError.unavailable) { try await model.save(draft) }
        #expect(try await stored(item) == original)

        picker.selection = clear ? nil : gifts
        #expect(picker.unavailableID == nil)
        #expect(draft.categoryID == (clear ? nil : gifts))
        let offer = try await model.save(draft)
        #expect((offer == nil) == (clear || switchBeforeCatalog))
        let saved = try await stored(item)
        #expect(saved.amount == (switchBeforeCatalog ? original.amount.negated : original.amount))
        #expect(saved.note == draft.note && saved.categoryID == draft.categoryID)
        #expect(saved.categoryLocked && !UncategorizedReview.isPending(saved))
    }

    @Test("Смена знака до загрузки каталога сохраняет возврат только при явном выборе",
          arguments: [false, true], [false, true])
    func purchaseBeforeCatalog(waitForCatalog: Bool, explicit: Bool) async throws {
        let account = try await cardAccount()
        let item = imported("LUNA", account: account, minor: -500, categoryID: groceries, locked: true)
        try await transactions.save([item])
        let original = try await stored(item)
        var draft = TransactionDetailView.Draft(original, account: account)
        try #require(model.categories.isEmpty)
        if explicit { draft.selectCategory(groceries) }
        draft.setExpense(false, categories: model.categories)
        let pending = try #require(draft.applied())
        #expect(pending.categoryID == groceries && pending.categoryLocked)
        let editor = TransactionDetailView(model: model, transactionID: original.id)
        let observing = Task { if waitForCatalog { await model.observe() } }
        defer { observing.cancel() }
        if waitForCatalog {
            try await waitUntil { model.categories.contains { $0.id == groceries } }
            let choice = TransactionDetailView.CategoryChoice(pending, model: model, draft: draft)
            let picker = editor.categoryPicker(for: .init(get: { draft }, set: { draft = $0 }), choice: choice)
            #expect(picker.selection == (explicit ? groceries : nil) && picker.unavailableID == nil)
            #expect(choice.isRefund == explicit && choice.countsAsIncome == !explicit)
            #expect(choice.expenseReduction == (explicit ? pending.amount : nil))
        }
        #expect(try await model.save(draft) == nil)
        let saved = try await stored(item)
        #expect(saved.amount == item.amount.negated && saved.kind == .income)
        #expect(saved.categoryID == (explicit ? groceries : nil) && saved.categoryLocked == explicit)
        #expect(UncategorizedReview.isPending(saved) == !explicit && saved.canLinkAutomatically == !explicit)
        #expect(try await rules.rules().isEmpty)
    }

    @Test("Скрытую, но действующую категорию можно оставить при правке заметки")
    func keepHiddenCategory() async throws {
        let categories = GRDBCategoryRepository(database: database)
        let category = FinanceCategory(name: "Скрытая", systemImage: "cart", colorHex: "123456",
                                       kind: .expense, isHidden: true)
        try await categories.save(category)
        let account = try await cardAccount()
        let item = imported("LUNA", account: account, categoryID: category.id, locked: true)
        try await transactions.save([item])
        let original = try await stored(item)
        var edited = original
        edited.note = "Заметка"
        #expect(try await model.save(edited, original: original, account: account) == nil)
        let saved = try await stored(item)
        #expect(saved.note == edited.note && saved.categoryID == category.id && saved.categoryLocked)
    }

    @Test("Счёт изменён или удалён: старый выбор не годится для добавления и правки", arguments: [false, true])
    func staleTargetAccount(delete: Bool) async throws {
        let account = try await cardAccount()
        let item = imported("LUNA", account: account)
        try await transactions.save([item])
        let original = try await stored(item)
        var edited = original
        edited.note = "Правка"
        let draft = ManualTransactionDraft(
            account: account, isExpense: true, amount: 5, title: "Тест", categoryID: nil, date: .now, note: ""
        )
        if delete {
            try await accounts.delete(account.id)
        } else {
            var renamed = account
            renamed.name = "Другая карта"
            try await accounts.save(renamed)
        }
        let before = try await transactions.transactions(TransactionQuery())
        await #expect(throws: AccountEditError.changed) { try await model.addManual(draft) }
        await #expect(throws: AccountEditError.changed) {
            try await model.save(edited, original: original, account: account)
        }
        #expect(try await transactions.transactions(TransactionQuery()) == before)
    }

    @Test("Обновление ленты не подменяет исходную операцию в черновике", arguments: [false, true])
    func staleTransactionDraft(delete: Bool) async throws {
        let account = try await cardAccount()
        let item = imported("LUNA", account: account)
        try await transactions.save([item])
        let observing = Task { await model.observe() }
        defer { observing.cancel() }
        try await waitUntil { model.transactions.count == 1 }
        let original = try #require(model.transaction(id: item.id))
        var draft = TransactionDetailView.Draft(original, account: account)
        draft.note = "Моя заметка"
        draft.selectCategory(gifts)
        if delete {
            try await transactions.delete(item.id)
        } else {
            var external = original
            external.note = "Внешняя правка"
            try await transactions.save([external])
        }
        try await waitUntil { model.transaction(id: item.id) != original }
        let before = try await transactions.transactions(TransactionQuery())
        let edited = try #require(draft.applied())
        await #expect(throws: TransactionReviewError.changed) {
            try await model.save(edited, original: draft.original, account: draft.account)
        }
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        #expect(try await rules.rules().isEmpty)
    }

    @Test("Команда из очереди не пишет во время проверки копии. После отмены тот же черновик доступен")
    func queuedDraftDuringRestore() async throws {
        let account = try await cardAccount()
        let draft = ManualTransactionDraft(
            account: account, isExpense: true, amount: 5, title: "Тест", categoryID: gifts, date: .now, note: ""
        )
        // Нажатие уже обработано, но задача на главном акторе ещё не начала сохранение.
        let queued = Task { try await model.addManual(draft) }
        try #require(database.session.beginRestore())
        await #expect(throws: CancellationError.self) { try await queued.value }
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)

        database.session.endRestore(replaced: false)
        try await model.addManual(draft)
        #expect(try await transactions.transactions(TransactionQuery()).map(\.id) == [draft.id])
        #expect(database.session.canRestore)
    }

    @Test("После восстановления даже идентичной копии старые формы не добавляют и не меняют операции")
    func staleDraftsAfterRestore() async throws {
        let account = try await cardAccount()
        let item = imported("LUNA", account: account)
        try await transactions.save([item])
        var edit = TransactionDetailView.Draft(try await stored(item), account: account)
        edit.note = "Старая правка"
        let edited = try #require(edit.applied())
        let draft = ManualTransactionDraft(
            account: account, isExpense: false, amount: 12, title: "Тест", categoryID: nil, date: .now, note: ""
        )

        let service = GRDBBackupService(database: database)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        try await service.exportBackup(to: url)
        try #require(service.session.beginRestore())
        try await service.restoreBackup(from: url)
        service.session.endRestore(replaced: true)
        let restored = database.afterRestore()
        let current = GRDBTransactionRepository(database: restored)

        await #expect(throws: CancellationError.self) { try await model.addManual(draft) }
        await #expect(throws: CancellationError.self) {
            try await model.save(edited, original: edit.original, account: edit.account)
        }
        #expect(try await current.transactions(TransactionQuery()) == [edit.original])

        // Строки действительно совпадают. Новый сеанс с теми же снимками может записать правку.
        var fresh = edit.original
        fresh.note = "Новая правка"
        try await current.saveFromForm(fresh, replacing: edit.original, in: account)
        #expect(try await current.transactions(TransactionQuery()).map(\.note) == [fresh.note])
        #expect(restored.session.canRestore && !service.session.canWrite)
    }

    @Test("Сбой подбора или записи «Всегда так» не требует повторно сохранять операцию", arguments: [false, true])
    func savedBeforeRuleFailure(failLookup: Bool) async throws {
        let account = try await cardAccount()
        let item = imported("Возврат LUNA", account: account, minor: 500)
        try await transactions.save([item])
        let original = try await stored(item)
        let failing = FailingRules(failLookup: failLookup)
        let editor = TransactionsViewModel(
            transactions: transactions, accounts: accounts, categories: GRDBCategoryRepository(database: database),
            categorizer: RuleBasedTransactionCategorizer(repository: failing), rules: failing
        )
        var edited = original
        edited.categoryID = gifts
        let offer = try await editor.save(edited, original: original, account: account)
        let saved = try await stored(item)
        #expect(saved.categoryID == gifts && saved.categoryLocked && saved.amount == original.amount)
        if failLookup {
            #expect(offer == nil)
            #expect(editor.errorMessage == String(localized: "Операция сохранена, но не удалось подобрать правило категории."))
        } else {
            let rule = try #require(offer)
            #expect(rule.side == .expense && editor.errorMessage == nil)
            await editor.acceptAlways(rule, applyToPast: false)
            #expect(editor.errorMessage == String(localized: "Операция сохранена, но не удалось применить правило категории."))
        }
        #expect(try await transactions.transactions(TransactionQuery()) == [saved])
        #expect(try await rules.rules().isEmpty)
    }
}

/// Отдельно воспроизводит отказ чтения правил и отказ записи уже принятого предложения.
private struct FailingRules: CategoryRuleRepository {
    let failLookup: Bool

    func rules() async throws -> [CategoryRule] {
        if failLookup { throw CocoaError(.fileReadUnknown) }
        return []
    }

    func save(_ rule: CategoryRule) async throws { throw CocoaError(.fileWriteUnknown) }
    func delete(_ id: CategoryRule.ID) async throws { Issue.record("Правила удалять не нужно") }
}
