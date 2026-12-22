import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    /// При повторной загрузке после отката строка получит прежний ID, но другую партию.
    private func importCredit() async throws -> FinanceTransaction {
        let credit = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: 10_000, currency: .byn),
                               description: "Перевод P2P")
        let first = makeModel(FakeParser(bank: BankInfo(id: "test.a", name: "Банк А", country: "BY"), rows: [credit]))
        await first.open(try file("credit.csv", "P2P;100.00"))
        await first.confirm()
        try #require(first.phase == .done(imported: 1))
        return try #require(try await transactions.transactions(TransactionQuery()).first)
    }

    /// Два разных файла и банка. История второго файла ничего не знает о правке первого.
    private func transferPreview() async throws -> (ImportModel, URL, FinanceTransaction) {
        let original = try await importCredit()
        let debit = ParsedRow(bookedAt: Self.day, amount: original.amount.negated, description: "Перевод P2P")
        let model = makeModel(FakeParser(bank: BankInfo(id: "test.b", name: "Банк Б", country: "BY"), rows: [debit]))
        let url = try file("debit.csv", "P2P;-100.00")
        await model.open(url)
        let plan = try #require(model.plan)
        try #require(model.canConfirm && plan.isNewAccount && plan.links.count == 1)
        try #require(plan.links.first?.incoming == original && plan.transferLinks.first?.transactionID == original.id)
        return (model, url, original)
    }

    /// Проверяем итог экрана аналитики из сохранённых строк, включая исключение переводов.
    /// Для синтетической истории в BYN обязательно наличие рассчитанного итога.
    private func transferExpenses() async throws -> Int64 {
        let period = DateInterval(start: Self.day, duration: 86_400)
        let analytics = GRDBAnalyticsRepository(database: database)
        var summaries = analytics.observeSummaries([period], convertingTo: nil).makeAsyncIterator()
        let summary = try #require(try await summaries.next()?.first)
        return try #require(summary.incomeExpense(in: .byn)).expense.minorUnits
    }

    @Test("Зачисление изменили на расход без категории. После нового превью учитываем оба списания ровно один раз")
    func staleTransferExpenses() async throws {
        let (model, url, original) = try await transferPreview()
        let plan = try #require(model.plan)
        let imports = GRDBImportRepository(database: database)
        let hash = ImportModel.fileHash(try Data(contentsOf: url))
        var cards = accounts.observeAccounts().makeAsyncIterator()
        let card = try #require(try await cards.next()?.first)
        var edited = original
        edited.amount = Money(minorUnits: -7_000, currency: .byn)
        edited.kind = .expense
        try await transactions.saveFromForm(edited, replacing: original, in: card)
        let before = try await transactions.transactions(TransactionQuery())
        try #require(before.count == 1 && !before[0].categoryLocked && before[0].amount == edited.amount)

        await model.checkAccountSelection(for: plan.batchID)
        try #require(model.canConfirm)
        await model.confirm()
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(model.plan == nil && !model.canConfirm)
        #expect(try await imports.batches(fileHash: hash).isEmpty)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        var balances = accounts.observeBalances().makeAsyncIterator()
        #expect(try await balances.next() == [card.id: edited.amount])
        #expect(try await transferExpenses() == 7_000)

        await model.open(url)
        try #require(model.canConfirm && model.plan?.links.isEmpty == true)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let batch = try #require(try await imports.batch(fileHash: hash))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.map(\.amount.minorUnits).sorted() == [-10_000, -7_000])
        #expect(saved.allSatisfy { $0.kind == .expense && $0.transferPairID == nil })
        #expect(try await transferExpenses() == 17_000)

        await model.open(url)
        #expect(!model.canConfirm && model.plan?.duplicates == 1)
        await model.rollback(batch)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        #expect(try await transferExpenses() == 7_000)
        await model.open(url)
        try #require(model.canConfirm && model.plan?.links.isEmpty == true)
        await model.confirm()
        #expect(model.phase == .done(imported: 1))
        #expect(try await transferExpenses() == 17_000)
    }

    /// Изменения, которые не затрагивают историю файла второго банка.
    enum TransferChange: CaseIterable {
        case amount, time, account, description, mcc, pending, category, declined, confirmed, note, deletion, rollback, reload
    }

    @Test("Правка, удаление и откат второй стороны не позволяют записать прежнюю пару",
          arguments: TransferChange.allCases)
    func staleTransferHistory(change: TransferChange) async throws {
        let (model, url, original) = try await transferPreview()
        let imports = GRDBImportRepository(database: database)
        let hash = ImportModel.fileHash(try Data(contentsOf: url))
        let target = try #require(model.plan?.account.id)
        var edited = original
        switch change {
        case .amount: edited.amount.minorUnits += 1
        case .time: edited.bookedAt.addTimeInterval(1)
        case .account:
            let other = Account(name: "Другой счёт", kind: .card, currency: .byn)
            try await accounts.save(other)
            edited.accountID = other.id
        case .description: edited.merchantRaw = "Зарплата"
        case .mcc: edited.mcc = 5411
        case .pending: edited.isPending = true
        case .category:
            edited.categoryID = FinanceCategory.systemID(for: "salary")
            edited.categoryLocked = true
        case .declined: edited.transferDeclined = true
        case .confirmed: edited.confirmOwnTransfer()
        case .note: edited.note = "Возврат долга"
        case .deletion: try await transactions.delete(original.id)
        case .rollback, .reload:
            try await imports.rollback(#require(original.importBatchID))
            if change == .reload {
                let reloaded = try await importCredit()
                try #require(reloaded.id == original.id && reloaded.importBatchID != original.importBatchID)
            }
        }
        if edited != original { try await transactions.save([edited]) }
        let before = try await transactions.transactions(TransactionQuery())
        await model.confirm()
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(model.plan == nil && !model.canConfirm)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        #expect(try await imports.batches(fileHash: hash).isEmpty)
        var balances = accounts.observeBalances().makeAsyncIterator()
        #expect(try await balances.next()?[target] == nil)
    }

    @Test("Третий счёт конкурирует с каждой из сторон до границы в минуту",
          arguments: [false, true], [59, 60])
    func staleTransferCompetitor(extraDebit: Bool, seconds: Int) async throws {
        let (model, url, original) = try await transferPreview()
        let pairID = try #require(model.plan?.links.first?.id)
        let other = Account(name: "Третий счёт", kind: .card, currency: .byn)
        try await accounts.save(other)
        let extra = FinanceTransaction(
            accountID: other.id, bookedAt: Self.day.addingTimeInterval(TimeInterval(seconds)),
            amount: extraDebit ? original.amount.negated : original.amount, merchantRaw: "Перевод P2P", source: .manual
        )
        try await transactions.save([extra])
        await model.confirm()
        let saved = try await transactions.transactions(TransactionQuery())
        if seconds == 59 {
            #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
            #expect(saved.count == 2 && saved.allSatisfy { $0.transferPairID == nil })
            await model.open(url)
            try #require(model.canConfirm && model.plan?.links.isEmpty == true)
            await model.confirm()
            #expect(try await transferExpenses() == (extraDebit ? 20_000 : 10_000))
        } else {
            #expect(saved.filter { $0.transferPairID == pairID }.count == 2)
            #expect(saved.first { $0.id == extra.id }?.transferPairID == nil)
            #expect(try await transferExpenses() == (extraDebit ? 10_000 : 0))
        }
        #expect(model.phase == .done(imported: 1))
    }

    @Test("Откат снимает правильную пару, повторная загрузка восстанавливает её без дубля")
    func staleTransferRollbackAndReimport() async throws {
        let (model, url, original) = try await transferPreview()
        let plan = try #require(model.plan)
        let pairID = try #require(plan.links.first?.id)
        let imports = GRDBImportRepository(database: database)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let batch = try #require(try await imports.batch(fileHash: ImportModel.fileHash(Data(contentsOf: url))))
        await model.rollback(batch)
        let remaining = try await transactions.transactions(TransactionQuery())
        try #require(remaining.count == 1 && remaining[0].id == original.id)
        #expect(remaining[0].kind == .income && remaining[0].transferPairID == nil)

        await model.open(url)
        try #require(model.canConfirm && model.plan?.links.first?.id == pairID)
        await model.confirm()
        #expect(model.phase == .done(imported: 1))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 2 && saved.allSatisfy { $0.kind == .transfer && $0.transferPairID == pairID })
        #expect(try await transferExpenses() == 0)
    }

    @Test("Подмена новой стороны или удаление точечной связи после расчёта отменяет всю запись",
          arguments: [false, true])
    func staleTransferWriteSet(changeNewSide: Bool) async throws {
        let (model, _, original) = try await transferPreview()
        let plan = try #require(model.plan)
        let batch = ImportBatch(id: plan.batchID, accountID: plan.account.id, bankName: plan.bank.name,
                                fileName: "debit.csv", transactionCount: 1, createdAccount: true)
        var rows = plan.transactionsToSave
        if changeNewSide { rows[0].amount.minorUnits += 1 }
        let links = changeNewSide ? plan.transferLinks : []
        let imports = GRDBImportRepository(database: database)
        await #expect(throws: ImportCommitError.stalePreview) {
            try await imports.commitImport(batch: batch, accounts: plan.accountsToSave, transactions: rows,
                                           links: links, supersededHolds: [], snapshot: plan.snapshot)
        }
        #expect(try await transactions.transactions(TransactionQuery()) == [original])
        var cards = accounts.observeAccounts().makeAsyncIterator()
        #expect(try await cards.next()?.map(\.id) == [original.accountID])
    }

    @Test("Обе стороны в одной выписке. Третий счёт может сделать пару по номеру документа неоднозначной",
          arguments: [false, true])
    func staleTransferInOneStatement(conflict: Bool) async throws {
        let money = Money(minorUnits: 500, currency: .byn)
        let nextDay = Self.day.addingTimeInterval(86_400)
        let model = makeModel(FakeParser(rows: [
            ParsedRow(bookedAt: Self.day, amount: money.negated, description: "Перевод 123456"),
            ParsedRow(bookedAt: nextDay, amount: money, description: "Пополнение 123456"),
        ]))
        await model.open(try file())
        let plan = try #require(model.plan)
        try #require(plan.links.count == 1 && plan.transferLinks.isEmpty)
        let other = Account(name: "Другой банк", kind: .card, currency: .byn)
        try await accounts.save(other)
        let extra = FinanceTransaction(accountID: other.id, bookedAt: nextDay, amount: money,
                                       merchantRaw: conflict ? "Перевод" : "Проценты", source: .manual)
        try await transactions.save([extra])
        await model.confirm()
        let rows = try await transactions.transactions(TransactionQuery())
        if conflict {
            #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
            #expect(rows.count == 1 && rows.first?.id == extra.id)
        } else {
            #expect(model.phase == .done(imported: 2))
            #expect(rows.filter { $0.transferPairID == plan.links[0].id }.count == 2)
        }
    }

    @Test("Обмен на границе трёх суток подтверждает исходная сумма в USD с округлением до цента",
          arguments: [false, true])
    func staleTransferExchange(edit: Bool) async throws {
        let rubles = Account(name: "Рубли", kind: .card, currency: .byn)
        try await accounts.save(rubles)
        var debit = FinanceTransaction(
            accountID: rubles.id, bookedAt: Self.day.addingTimeInterval(TransferMatcher.defaultWindow),
            amount: Money(minorUnits: -29_500, currency: .byn), originalAmount: Money(-99.995, currency: .usd),
            merchantRaw: "Payment From Client Contract", source: .imported
        )
        debit = OwnTransfers.marked(debit)
        try await transactions.save([debit])
        let credit = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: 10_000, currency: .usd),
                               description: "Поступление на контракт клиента")
        let model = makeModel(FakeParser(rows: [credit], hint: AccountHint(currency: .usd)))
        await model.open(try file())
        let link = try #require(model.plan?.transferLinks.first)
        try #require(link.transactionID == debit.id)
        if edit {
            debit.originalAmount = Money(minorUnits: -9_999, currency: .usd)
            try await transactions.save([debit])
        }
        await model.confirm()
        let saved = try await transactions.transactions(TransactionQuery())
        if edit {
            #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
            #expect(saved.count == 1 && saved[0].originalAmount == debit.originalAmount)
            #expect(saved.first?.kind == .transfer && saved.first?.transferPairID == nil)
        } else {
            #expect(model.phase == .done(imported: 1))
            #expect(saved.count == 2 && saved.allSatisfy { $0.transferPairID == link.pairID })
        }
    }

    @Test("Пересчёт справочника не подменяет показанную сторону и не включает снятую связь с другим счётом",
          arguments: [false, true])
    func staleTransferReplan(excluded: Bool) async throws {
        let (model, _, original) = try await transferPreview()
        let link = try #require(model.plan?.links.first)
        if excluded {
            await model.setIncluded(false, link: link)
            model.setCategory(FinanceCategory.systemID(for: "gifts"), for: link.outgoing.id)
            try #require(model.plan?.newTransactions.first?.categoryLocked == true)
            try await transactions.delete(original.id)
            let other = Account(name: "Другой банк", kind: .card, currency: .byn)
            try await accounts.save(other)
            let replacement = FinanceTransaction(accountID: other.id, bookedAt: Self.day, amount: original.amount,
                                                 merchantRaw: "Перевод P2P", source: .manual)
            try await transactions.save([replacement])
        } else {
            var edited = original
            edited.bookedAt.addTimeInterval(30)
            try await transactions.save([edited])
        }
        try await refreshTransferCategories(model)
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(!model.canConfirm)
        await model.confirm()
        let rows = try await transactions.transactions(TransactionQuery())
        #expect(rows.count == 1 && rows.first?.transferPairID == nil)
    }

    @Test("Изменение принятой стороны отменяет обе пары. Снятая связь не мешает сохранить другую",
          arguments: [false, true])
    func staleTransferMixedBatch(excluded: Bool) async throws {
        let card = Account(name: "Получатель", kind: .card, currency: .byn)
        let target = Account(name: "Карта", kind: .card, currency: .byn, bankID: "test.bank", maskedNumber: "1234")
        try await accounts.save(card)
        try await accounts.save(target)
        let credits = [Int64(700), 800].map {
            FinanceTransaction(accountID: card.id, bookedAt: Self.day, amount: Money(minorUnits: $0, currency: .byn),
                               merchantRaw: "Перевод P2P", source: .manual)
        }
        try await transactions.save(credits)
        let debits = credits.map { ParsedRow(bookedAt: Self.day, amount: $0.amount.negated, description: "Перевод P2P") }
        let model = makeModel(FakeParser(openingBalance: Money(50, currency: .byn), rows: debits))
        await model.open(try file())
        let plan = try #require(model.plan)
        try #require(plan.account.id == target.id && plan.updatesOpeningBalance && plan.transferLinks.count == 2)
        let link = try #require(plan.links.first { $0.incoming.id == credits[0].id })
        let gifts = FinanceCategory.systemID(for: "gifts")
        if excluded {
            await model.setIncluded(false, link: link)
            model.setCategory(gifts, for: link.outgoing.id)
            try #require(model.plan?.transferLinks.count == 1)
        }
        var declined = credits[0]
        declined.transferDeclined = true
        try await transactions.save([declined])
        let before = try await transactions.transactions(TransactionQuery())
        await model.confirm()
        let saved = try await transactions.transactions(TransactionQuery())
        if excluded {
            #expect(model.phase == .done(imported: 2))
            #expect(saved.count == 4 && saved.filter { $0.transferPairID != nil }.count == 2)
            #expect(saved.first { $0.id == declined.id }?.transferDeclined == true)
            let expense = try #require(saved.first { $0.id == link.outgoing.id })
            #expect(expense.categoryLocked && expense.categoryID == gifts && expense.transferPairID == nil)
            #expect(try await transferExpenses() == 700)
        } else {
            #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
            #expect(Set(saved) == Set(before))
            var cards = accounts.observeAccounts().makeAsyncIterator()
            let unchanged = try #require(try await cards.next()?.first { $0.id == target.id })
            #expect(unchanged == plan.snapshot.account)
        }
    }

    /// Изменение посторонней категории вызывает обычный пересчёт уже показанного плана.
    private func refreshTransferCategories(_ model: ImportModel) async throws {
        var hidden = try #require(model.categories.all.first { $0.systemKey == "taxi" })
        hidden.isHidden = true
        try await GRDBCategoryRepository(database: database).save(hidden)
        let observer = Task { await model.observePreviewCategories() }
        defer { observer.cancel() }
        try await waitUntil { model.phase != .preview || model.categories.all.contains { $0.id == hidden.id && $0.isHidden } }
    }

    @Test("Встречная операция имеет своего конкурента за пределами трёх суток от выписки",
          arguments: [-3, -2, 2, 3], [false, true])
    func counterpartWindow(days: Int, incoming: Bool) async throws {
        let amount = Money(minorUnits: incoming ? 10_000 : -10_000, currency: .byn)
        let offset = TimeInterval(days * 86_400)
        let second = Account(name: "Банк Б", kind: .card, currency: .byn)
        let third = Account(name: "Банк В", kind: .card, currency: .byn)
        try await accounts.save(second)
        try await accounts.save(third)
        let partner = FinanceTransaction(accountID: second.id, bookedAt: Self.day.addingTimeInterval(offset),
                                         amount: amount.negated, merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([partner])
        let row = ParsedRow(bookedAt: Self.day, amount: amount, description: "Перевод P2P")
        let model = makeModel(FakeParser(rows: [row]))
        let url = try file()
        await model.open(url)
        try #require(model.canConfirm && model.plan?.transferLinks.first?.transactionID == partner.id)

        let rival = FinanceTransaction(accountID: third.id, bookedAt: partner.bookedAt.addingTimeInterval(offset),
                                       amount: amount, merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([rival])
        let before = try await transactions.transactions(TransactionQuery())
        await model.confirm()
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        await model.open(url)
        try #require(model.canConfirm && model.plan?.links.isEmpty == true)
        await model.confirm()
        #expect(model.phase == .done(imported: 1))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 3 && saved.allSatisfy { $0.transferPairID == nil })
        #expect(try await transferExpenses() == (incoming ? 0 : 10_000))
    }

    @Test("Правка в превью приоритетнее новой встречной операции, соседняя строка остаётся кандидатом",
          arguments: [false, true], [false, true])
    func manualCategoryBeforeTransfer(uncategorized: Bool, duplicate: Bool) async throws {
        let row = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: -10_000, currency: .byn),
                            description: "Перевод P2P")
        let model = makeModel(FakeParser(rows: duplicate ? [row, row] : [row]))
        await model.open(try file())
        let plan = try #require(model.plan)
        try #require(plan.links.isEmpty)
        let id = try #require(plan.newTransactions.first?.id)
        let category = uncategorized ? nil : FinanceCategory.systemID(for: "gifts")
        model.setCategory(category, for: id)
        try #require(model.plan?.newTransactions.first?.categoryLocked == true)
        let card = Account(name: "Банк Б", kind: .card, currency: .byn)
        try await accounts.save(card)
        let partner = FinanceTransaction(accountID: card.id, bookedAt: Self.day, amount: row.amount.negated,
                                         merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([partner])

        try await refreshTransferCategories(model)
        let refreshed = try #require(model.plan)
        let edited = try #require(refreshed.newTransactions.first { $0.id == id })
        #expect(edited.kind == .expense && edited.categoryLocked && edited.categoryID == category)
        #expect(refreshed.links.count == (duplicate ? 1 : 0))
        if duplicate { #expect(refreshed.links.first?.outgoing.id == plan.newTransactions[1].id) }
        await model.confirm()
        try #require(model.phase == .done(imported: duplicate ? 2 : 1))
        let saved = try await transactions.transactions(TransactionQuery())
        let expense = try #require(saved.first { $0.id == id })
        #expect(expense.kind == .expense && expense.transferPairID == nil)
        #expect(expense.categoryLocked && expense.categoryID == category)
        #expect(saved.filter { $0.transferPairID != nil }.count == (duplicate ? 2 : 0))
        #expect(try await transferExpenses() == 10_000)
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        let remaining = try await transactions.transactions(TransactionQuery())
        #expect(remaining.count == 1 && remaining.first?.id == partner.id)
        #expect(remaining.first?.kind == .income && remaining.first?.transferPairID == nil)
    }

    /// Все строки попадают в расширенную выборку. Ни одна не лишает исходную пару однозначности.
    enum Neighbor: CaseIterable {
        case amount, currency, fee, pending, category, declined, later, outsideWindow
    }

    @Test("Соседняя операция в окне встречного счёта не отменяет однозначный перевод",
          arguments: Neighbor.allCases)
    func counterpartWindowNonCompetitor(neighbor: Neighbor) async throws {
        let row = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: -10_000, currency: .byn),
                            description: "Перевод P2P")
        let card = Account(name: "Получатель", kind: .card, currency: .byn)
        let other = Account(name: "Соседний счёт", kind: .card, currency: neighbor == .currency ? .usd : .byn)
        try await accounts.save(card)
        try await accounts.save(other)
        let partner = FinanceTransaction(accountID: card.id, bookedAt: Self.day.addingTimeInterval(2 * 86_400),
                                         amount: row.amount.negated, merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([partner])
        let model = makeModel(FakeParser(rows: [row]))
        await model.open(try file())
        let link = try #require(model.plan?.transferLinks.first)
        var extra = FinanceTransaction(accountID: other.id, bookedAt: Self.day.addingTimeInterval(4 * 86_400),
                                       amount: row.amount, merchantRaw: "Перевод P2P", source: .manual)
        switch neighbor {
        case .amount: extra.amount.minorUnits -= 1
        case .currency: extra.amount.currency = other.currency
        case .fee: extra.merchantRaw = "Комиссия за перевод P2P"
        case .pending: extra.isPending = true
        case .category: extra.categoryLocked = true
        case .declined: extra.transferDeclined = true
        case .later: extra.bookedAt.addTimeInterval(60)
        case .outsideWindow: extra.bookedAt = partner.bookedAt.addingTimeInterval(TransferMatcher.defaultWindow + 1)
        }
        try await transactions.save([extra])
        await model.confirm()
        #expect(model.phase == .done(imported: 1))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 3 && saved.filter { $0.transferPairID == link.pairID }.count == 2)
        #expect(saved.first { $0.id == extra.id }?.transferPairID == nil)
    }

    @Test("После обновления справочника снятая связь доступна для явного возврата и повторного снятия")
    func manualCategoryBeforeTransferToggle() async throws {
        let (model, _, original) = try await transferPreview()
        let link = try #require(model.plan?.links.first)
        await model.setIncluded(false, link: link)
        let category = FinanceCategory.systemID(for: "gifts")
        model.setCategory(category, for: link.outgoing.id)
        try await refreshTransferCategories(model)
        try #require(model.plan?.links.first?.isExcluded == true)
        #expect(model.plan?.newTransactions.first?.categoryID == category)
        await model.setIncluded(true, link: link)
        #expect(model.plan?.transferLinks.first?.transactionID == original.id)
        #expect(model.plan?.newTransactions.first?.categoryLocked == false)
        await model.setIncluded(false, link: link)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let saved = try await transactions.transactions(TransactionQuery())
        let edited = try #require(saved.first { $0.id == link.outgoing.id })
        #expect(edited.categoryLocked && edited.categoryID == category && edited.kind == .expense)
        #expect(saved.first { $0.id == original.id } == original)
        #expect(try await transferExpenses() == 10_000)
    }

    @Test("Закреплённая строка не может занять конкурента другой пары при повторной проверке",
          arguments: [false, true], [false, true])
    func manualCategoryBeforeTransferValidation(manual: Bool, refresh: Bool) async throws {
        let amount = Money(minorUnits: 10_000, currency: .byn)
        let second = Account(name: "Банк Б", kind: .card, currency: .byn)
        let third = Account(name: "Банк В", kind: .card, currency: .byn)
        try await accounts.save(second)
        try await accounts.save(third)
        let partner = FinanceTransaction(accountID: second.id, bookedAt: Self.day.addingTimeInterval(2 * 86_400),
                                         amount: amount, merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([partner])
        let debit = ParsedRow(bookedAt: Self.day, amount: amount.negated, description: "Перевод P2P")
        let credit = ParsedRow(bookedAt: Self.day.addingTimeInterval(3 * 86_400), amount: amount, description: "Перевод P2P")
        let model = makeModel(FakeParser(rows: [debit, credit]))
        await model.open(try file())
        let plan = try #require(model.plan)
        try #require(plan.transferLinks.first?.transactionID == partner.id && plan.links.count == 1)
        let incoming = try #require(plan.newTransactions.first { $0.amount == amount })
        if manual { model.setCategory(FinanceCategory.systemID(for: "salary"), for: incoming.id) }

        // Свободное зачисление четвёртого числа ближе к новому списанию, чем третьего.
        // Если оно занято ручным решением, на третье число претендуют оба списания.
        let rival = FinanceTransaction(accountID: third.id, bookedAt: Self.day.addingTimeInterval(4 * 86_400),
                                       amount: amount.negated, merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([rival])
        let before = try await transactions.transactions(TransactionQuery())
        if refresh { try await refreshTransferCategories(model) }
        await model.confirm()
        if manual {
            #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
            #expect(try await transactions.transactions(TransactionQuery()) == before)
        } else {
            #expect(model.phase == .done(imported: 2))
            let saved = try await transactions.transactions(TransactionQuery())
            #expect(saved.filter { $0.transferPairID == plan.links[0].id }.count == 2)
        }
    }
}
