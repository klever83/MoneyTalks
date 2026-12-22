import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    private var prior: BankInfo {
        BankInfo(id: "test.bank", name: "Тестбанк", country: "BY", hasOverlappingFormats: true)
    }

    /// Дата проведения остаётся общей и при изменении времени покупки в тесте.
    func payment(_ title: String, _ amount: Int64 = -500) -> ParsedRow {
        ParsedRow(bookedAt: Self.day, postedAt: Self.day, amount: Money(minorUnits: amount, currency: .byn),
                  description: title)
    }

    /// Уже проведённые платежи с настоящей нумерацией одинаковых отпечатков.
    func history(_ rows: [ParsedRow], accountID: Account.ID? = nil) async throws -> ImportBatch {
        let account = Account(name: "Карта", kind: .card, currency: .byn, bankID: prior.id, maskedNumber: "1234",
                              openingBalance: Money(minorUnits: 10_000, currency: .byn))
        let id = accountID ?? account.id
        let batch = ImportBatch(id: UUID(), accountID: id, bankName: prior.name, fileName: "Карта.csv",
                                period: DateInterval(start: Self.day, duration: 1), transactionCount: rows.count)
        let fingerprints = ImportDeduplicator.fingerprints(for: rows, accountID: id)
        let saved = zip(rows, fingerprints).map { row, fingerprint in
            FinanceTransaction(accountID: id, bookedAt: row.bookedAt, postedAt: row.postedAt, amount: row.amount,
                               merchantRaw: row.description, source: .imported, importBatchID: batch.id,
                               fingerprint: fingerprint)
        }
        try await GRDBImportRepository(database: database).commitImport(
            batch: batch, accounts: accountID == nil ? [account] : [], transactions: saved, links: []
        )
        return batch
    }

    /// При возврате на счёт нужно дождаться новой сверки, прежде чем давать согласие.
    func loadPostingMatches(in model: ImportModel) async throws {
        let task = Task { await model.observePostingMatches() }
        defer { task.cancel() }
        try await waitUntil { model.postingMatches != nil }
        task.cancel()
        await task.value
    }

    /// После получения превью останавливаем потоки. Изменения с этого момента
    /// может заметить только проверка внутри транзакции записи.
    func comparison(
        _ rows: [ParsedRow], batches: Int = 1, fileName: String = "Вторая.csv", opening: Int64 = 10_000
    ) async throws -> ImportModel {
        let model = makeModel(FakeParser(bank: prior, openingBalance: Money(minorUnits: opening, currency: .byn), rows: rows))
        let a = Task { await model.observeAccounts() }
        let b = Task { await model.observeBatches() }
        defer { a.cancel(); b.cancel() }
        try await waitUntil { !model.accounts.isEmpty && model.batches.count == batches }
        await model.open(try file(fileName, fileName))
        try #require(model.phase == .preview)
        if model.postingQuery != nil { try await loadPostingMatches(in: model) }
        a.cancel()
        b.cancel()
        await a.value
        await b.value
        return model
    }

    @Test("Повтор суммы не выбирается массово. Один старый платёж покрывает только одну из двух одинаковых покупок")
    func postingMultiplicity() async throws {
        let batch = try await history([payment("Покупка")])
        let coffee = payment("Кофе")
        let rows = [coffee, coffee]
        let model = try await comparison(rows)
        let review = try #require(model.postingMatches)
        let group = try #require(review.groups.first)
        let saved = try #require(group.saved.first)
        try #require(group.incoming.count == 2 && review.counts[batch.id] == 1)
        await model.setAllSinglePostings(true, reviewID: review.id)
        #expect(model.postingSelection.isEmpty)
        let first = group.incoming[0], second = group.incoming[1]
        await model.setPosting(first.id, matching: saved.id, reviewID: review.id)
        await model.setPosting(second.id, matching: saved.id, reviewID: review.id)
        #expect(model.postingSelection == [first.id: saved.id])
        #expect(model.plan?.newTransactions.map(\.id) == [second.id])
        await model.setPosting(first.id, matching: nil, reviewID: review.id)
        #expect(model.plan?.newTransactions.map(\.id) == [first.id, second.id])
        await model.setPosting(first.id, matching: saved.id, reviewID: review.id)
        model.overlapAccepted = true
        await model.confirm()
        #expect(model.phase == .done(imported: 1))
        let persisted = try await transactions.transactions(TransactionQuery())
        #expect(Set(persisted.map(\.id)) == [saved.id, second.id])
        #expect(try await transactions.fingerprints(accountID: batch.accountID).count == 3)
        let repeated = try await comparison(rows, batches: 2)
        #expect(repeated.plan?.hasChanges == false && repeated.plan?.duplicates == 2)
        let extended = try await comparison(rows + [coffee], batches: 2, fileName: "Длиннее.csv", opening: 90_000)
        #expect(extended.plan?.updatesOpeningBalance == false && extended.plan?.proposedOpeningBalance?.minorUnits == 90_000)
        #expect(extended.plan?.newTransactions.count == 1 && extended.plan?.duplicates == 2)
        #expect(extended.postingMatches?.groups.isEmpty == true)
    }

    @Test("Две партии одного счёта конкурируют за одну строку. Отмена и смена счёта не фиксируют выбор")
    func postingCancellation() async throws {
        let first = try await history([payment("А")])
        let second = try await history([payment("Б")], accountID: first.accountID)
        let model = try await comparison([payment("В")], batches: 2)
        let review = try #require(model.postingMatches)
        let group = try #require(review.groups.first)
        try #require(group.saved.count == 2 && group.incoming.count == 1)
        #expect(review.counts == [first.id: 1, second.id: 1])
        #expect(review.possibleCount == 1)
        await model.setAllSinglePostings(true, reviewID: review.id)
        #expect(model.postingSelection.isEmpty)
        await model.setPosting(group.incoming[0].id, matching: group.saved[1].id, reviewID: review.id)
        #expect(model.plan?.onlyPostingDecisions == true)
        model.overlapAccepted = true
        await model.setAllSinglePostings(false, reviewID: review.id)
        #expect(model.overlapBlocksImport && model.plan?.newTransactions.count == 1)
        await model.setPosting(group.incoming[0].id, matching: group.saved[0].id, reviewID: review.id)
        await model.setTarget(.new)
        #expect(model.postingSelection.isEmpty && model.overlapBlocksImport && model.postingMatches == nil)
        model.reset()
        let cancelled = try await comparison([payment("В")], batches: 2)
        let current = try #require(cancelled.postingMatches)
        await cancelled.setPosting(group.incoming[0].id, matching: group.saved[1].id, reviewID: current.id)
        try #require(cancelled.postingSelection.count == 1)
        cancelled.reset()
        #expect(cancelled.postingSelection.isEmpty && cancelled.plan == nil)
        #expect(try await transactions.fingerprints(accountID: first.accountID).count == 2)
        #expect(try await transactions.transactions(TransactionQuery()).count == 2)
    }

    @Test("Более ранняя ручная операция при пересчёте отменяет согласие на пересечение и замену остатка",
          arguments: [false, true])
    func postingEarlierManualTransaction(overlapOnly: Bool) async throws {
        let batch = try await history([payment("Магазин")])
        let model = try await comparison([payment("Покупка"), payment("Аптека", -150)],
                                         opening: overlapOnly ? 10_000 : 20_000)
        if !overlapOnly {
            let matches = try #require(model.postingMatches)
            await model.setAllSinglePostings(true, reviewID: matches.id)
            model.setOpeningBalanceFromStatement(true)
        }
        model.overlapAccepted = true
        try #require(model.postingSelection.isEmpty == overlapOnly && model.plan?.updatesOpeningBalance == !overlapOnly)
        try #require(model.overlapAccepted && !model.overlapBlocksImport)

        // У ручной операции нет отпечатка, но меняется граница допустимой
        // замены остатка. Обновление категорий не должно скрыть это изменение.
        let earlier = FinanceTransaction(
            accountID: batch.accountID, bookedAt: Self.day.addingTimeInterval(-86_400),
            amount: Money(minorUnits: -100, currency: .byn), merchantRaw: "Ручной расход", source: .manual
        )
        try await transactions.save([earlier])
        let observing = Task { await model.observePreviewCategories() }
        defer { observing.cancel() }
        var hidden = try #require(model.categories.all.first { $0.systemKey == "taxi" })
        hidden.isHidden = true
        try await GRDBCategoryRepository(database: database).save(hidden)
        try await waitUntil {
            model.phase != .preview || model.categories.all.contains { $0.id == hidden.id && $0.isHidden }
        }
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(model.plan == nil && !model.overlapAccepted)
        await model.confirm()
        let history = try await transactions.transactions(TransactionQuery(accountID: batch.accountID))
        #expect(history.count == 2)
        var saved = accounts.observeAccounts().makeAsyncIterator()
        let persisted = try await saved.next()
        #expect(persisted?.first?.openingBalance.minorUnits == 10_000)
    }

    @Test("Частичное пересечение не создаёт кошелёк или пару перевода. Замена остатка требует явного выбора",
          arguments: [false, true])
    func postingSideEffects(replaceBalance: Bool) async throws {
        let batch = try await history([payment("Банкомат"), payment("Списание", -700)])
        let other = Account(name: "Другая карта", kind: .card, currency: .byn)
        try await accounts.save(other)
        let partner = FinanceTransaction(accountID: other.id, bookedAt: Self.day, amount: Money(minorUnits: 700, currency: .byn),
                                         merchantRaw: "Перевод на свою карту", source: .imported)
        try await transactions.save([partner])
        let rows = [payment("ATM BLR MINSK 1"), payment("Перевод на свою карту", -700), payment("Аптека", -150)]
        let model = try await comparison(rows, opening: 20_000)
        let review = try #require(model.postingMatches)
        let before = try #require(model.plan)
        try #require(before.newWallets.count == 1 && before.transferLinks.count == 1)
        try #require(before.updatesOpeningBalance)
        let drugstore = try #require(before.newTransactions.last)
        let category = FinanceCategory.systemID(for: "health")
        model.setCategory(category, for: drugstore.id)
        await model.setAllSinglePostings(true, reviewID: review.id)
        let after = try #require(model.plan)
        #expect(after.newWallets.isEmpty && after.walletTransactions.isEmpty)
        #expect(after.links.isEmpty && after.transferLinks.isEmpty)
        #expect(after.newTransactions.map(\.id) == [drugstore.id])
        #expect(after.newTransactions.first?.categoryID == category)
        #expect(!after.updatesOpeningBalance && after.account.openingBalance.minorUnits == 10_000)
        #expect(after.proposedOpeningBalance?.minorUnits == 20_000)
        if replaceBalance { model.setOpeningBalanceFromStatement(true) }
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        var live = accounts.observeBalances().makeAsyncIterator()
        let balances = try await live.next()
        #expect(balances?.count == 2 && balances?[batch.accountID]?.minorUnits == (replaceBalance ? 18_650 : 8_650))
        let all = try await transactions.transactions(TransactionQuery())
        #expect(all.count == 4 && all.allSatisfy { $0.transferPairID == nil })
        #expect(all.first { $0.id == drugstore.id }?.categoryID == category)
        let repo = GRDBImportRepository(database: database)
        try await repo.rollback(after.batchID)
        var restored = accounts.observeBalances().makeAsyncIterator()
        #expect(try await restored.next()?[batch.accountID]?.minorUnits == 8_800)
        #expect(try await transactions.fingerprints(accountID: batch.accountID).count == 2)
    }

    @Test("Правка, удаление и новый конкурент после подтверждения отменяют запись целиком",
          arguments: ["edit", "delete", "insert", "rollback"])
    func postingStaleSnapshot(change: String) async throws {
        let batch = try await history([payment("Покупка"), payment("Соседняя", -111)])
        let model = try await comparison([payment("Кофе"), payment("Новая", -150)])
        let review = try #require(model.postingMatches)
        var saved = try #require(review.groups.first?.saved.first)
        await model.setAllSinglePostings(true, reviewID: review.id)
        model.overlapAccepted = true
        try #require(!model.overlapBlocksImport)
        let repo = GRDBImportRepository(database: database)
        switch change {
        case "edit":
            saved.merchantRaw = "Исправлено"
            try await transactions.save([saved])
        case "delete":
            try await transactions.delete(saved.id)
        case "insert":
            saved.id = FinanceTransaction.ID()
            saved.fingerprint = nil
            try await transactions.save([saved])
        default:
            try await repo.rollback(batch.id)
        }
        let before = try await transactions.transactions(TransactionQuery())
        let fingerprints = try await transactions.fingerprints(accountID: batch.accountID)
        await model.confirm()
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(model.plan == nil)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        #expect(try await transactions.fingerprints(accountID: batch.accountID) == fingerprints)
        var history = repo.observeBatches().makeAsyncIterator()
        #expect(try await history.next()?.count == (change == "rollback" ? 0 : 1))
    }

    @Test("Решение сохраняется в копии базы и освобождается при откате любой стороны",
          arguments: [false, true])
    func postingRollback(original: Bool) async throws {
        let batch = try await history([payment("Первая")])
        let rows = [payment("Вторая")]
        let model = try await comparison(rows, opening: 999_999)
        let review = try #require(model.postingMatches)
        await model.setAllSinglePostings(true, reviewID: review.id)
        let plan = try #require(model.plan)
        #expect(plan.onlyPostingDecisions && !plan.updatesOpeningBalance && plan.proposedOpeningBalance == nil)
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 0))
        var balances = accounts.observeBalances().makeAsyncIterator()
        #expect(try await balances.next()?[batch.accountID]?.minorUnits == 9_500)
        let backup = folder.appendingPathComponent("Выбор.sqlite")
        try await GRDBBackupService(database: database).exportBackup(to: backup)
        let restored = try AppDatabase.inMemory()
        try await GRDBBackupService(database: restored).restoreBackup(from: backup)
        let repo = GRDBImportRepository(database: restored)
        let payments = GRDBTransactionRepository(database: restored)
        let fingerprint = try #require(plan.excludedPostings.first?.fingerprint)
        #expect(try await payments.fingerprints(accountID: batch.accountID).contains(fingerprint))
        try await repo.rollback(original ? batch.id : plan.batchID)
        #expect(try await !payments.fingerprints(accountID: batch.accountID).contains(fingerprint))
        #expect(try await payments.transactions(TransactionQuery()).count == (original ? 0 : 1))
        try await GRDBImportRepository(database: database).rollback(original ? batch.id : plan.batchID)
        let retry = try await comparison(rows)
        #expect(retry.plan?.newTransactions.count == 1 && retry.plan?.duplicates == 0)
        if original {
            #expect(retry.overlaps.isEmpty && !retry.overlapBlocksImport)
        } else {
            #expect(retry.postingMatches?.groups.count == 1 && retry.overlapBlocksImport)
        }
    }

    @Test("После изменения описания исходная операция снова доступна для сверки и независимого отката",
          arguments: ["original", "first", "second"])
    func revisedStatement(rollback: String) async throws {
        let original = try await history([payment("Карта")])
        let first = try await comparison([payment("Кофе")])
        let initial = try #require(first.postingMatches)
        let saved = try #require(initial.groups.first?.saved.first)
        await first.setAllSinglePostings(true, reviewID: initial.id)
        first.overlapAccepted = true
        await first.confirm()
        try #require(first.phase == .done(imported: 0))
        let firstPlan = try #require(first.plan)
        let second = try await comparison([payment("Кофе на вокзале")], batches: 2, fileName: "Обновление.csv")
        let revised = try #require(second.postingMatches)
        try #require(revised.groups.first?.saved.map(\.id) == [saved.id])
        #expect(second.postingSelection.isEmpty && second.plan?.newTransactions.count == 1)
        await second.setAllSinglePostings(true, reviewID: revised.id)
        second.overlapAccepted = true
        await second.confirm()
        try #require(second.phase == .done(imported: 0))
        let secondPlan = try #require(second.plan)
        let firstFingerprint = try #require(firstPlan.excludedPostings.first?.fingerprint)
        let secondFingerprint = try #require(secondPlan.excludedPostings.first?.fingerprint)
        let originalFingerprint = try #require(saved.fingerprint)
        let all: Set<String> = [originalFingerprint, firstFingerprint, secondFingerprint]
        #expect(try await transactions.fingerprints(accountID: original.accountID) == all)
        #expect(try await transactions.transactions(TransactionQuery()) == [saved])
        for name in ["Кофе", "Кофе на вокзале"] {
            let again = try await comparison([payment(name)], batches: 3, fileName: "Повтор.csv")
            #expect(again.plan?.duplicates == 1 && again.plan?.hasChanges == false)
        }
        let repo = GRDBImportRepository(database: database)
        let chosen = rollback == "first" ? firstPlan : secondPlan
        try await repo.rollback(rollback == "original" ? original.id : chosen.batchID)
        if rollback == "original" {
            #expect(try await transactions.fingerprints(accountID: original.accountID).isEmpty)
            #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
        } else {
            let kept = rollback == "first" ? secondFingerprint : firstFingerprint
            #expect(try await transactions.fingerprints(accountID: original.accountID) == [originalFingerprint, kept])
            #expect(try await transactions.transactions(TransactionQuery()) == [saved])
            let retry = try await comparison(chosen.statement.rows, batches: 2, fileName: "Повтор.csv")
            #expect(retry.postingMatches?.possibleCount == 1)
        }
    }

    @Test("Два подтверждённых описания одного платежа не поглощают вторую покупку в одном файле",
          arguments: ["Карта", "Кофе", "Кафе"])
    func confirmedMultiplicity(second: String) async throws {
        let batch = try await history([payment("Карта")])
        for (index, title) in ["Кофе", "Кафе"].enumerated() {
            let model = try await comparison([payment(title)], batches: index + 1, fileName: "\(title).csv")
            let review = try #require(model.postingMatches)
            await model.setAllSinglePostings(true, reviewID: review.id)
            model.overlapAccepted = true
            await model.confirm()
            try #require(model.phase == .done(imported: 0))
        }
        let rows = [payment("Кофе"), payment(second)]
        let combined = try await comparison(rows, batches: 3, fileName: "Вместе.csv")
        let plan = try #require(combined.plan)
        #expect(plan.duplicates == 1 && plan.newTransactions.count == 1)
        #expect(combined.postingMatches?.possibleCount ?? 0 == 0)
        if second == "Карта" {
            // Прямое совпадение имеет приоритет даже в конце документа.
            #expect(plan.newTransactions.first?.merchantRaw == "Кофе")
        }
        combined.overlapAccepted = true
        await combined.confirm()
        try #require(combined.phase == .done(imported: 1))
        var balances = accounts.observeBalances().makeAsyncIterator()
        #expect(try await balances.next()?[batch.accountID]?.minorUnits == 9_000)
        let retry = try await comparison(rows, batches: 4, fileName: "Вместе.csv")
        #expect(retry.plan?.duplicates == 2 && retry.plan?.hasChanges == false)
    }

    @Test("Уже подтверждённое описание занимает платёж только в файле с этим описанием")
    func confirmationScope() async throws {
        let batch = try await history([payment("Карта")])
        let first = try await comparison([payment("Кофе")])
        let review = try #require(first.postingMatches)
        await first.setAllSinglePostings(true, reviewID: review.id)
        first.overlapAccepted = true
        await first.confirm()
        try #require(first.phase == .done(imported: 0))

        let mixed = try await comparison([payment("Кофе"), payment("Кофе с собой")],
                                         batches: 2, fileName: "Ещё.csv", opening: 20_000)
        #expect(mixed.plan?.duplicates == 1 && mixed.plan?.newTransactions.count == 1)
        #expect(mixed.postingMatches?.groups.isEmpty == true)
        #expect(mixed.plan?.proposedOpeningBalance?.minorUnits == 20_000 && mixed.plan?.updatesOpeningBalance == false)

        // У счёта есть решение для другого описания. В этом файле совпадает
        // только исходная строка, поэтому применяется обычный начальный остаток.
        var earlier = payment("Раньше", -2_000)
        earlier.bookedAt = Self.day.addingTimeInterval(-86_400)
        earlier.postedAt = earlier.bookedAt
        let full = try await comparison([earlier, payment("Карта")], batches: 2,
                                        fileName: "Расширенная.csv", opening: 12_000)
        #expect(full.plan?.proposedOpeningBalance == nil && full.plan?.updatesOpeningBalance == true)
        full.overlapAccepted = true
        await full.confirm()
        try #require(full.phase == .done(imported: 1))
        var balances = accounts.observeBalances().makeAsyncIterator()
        #expect(try await balances.next()?[batch.accountID]?.minorUnits == 9_500)
    }

    @Test("Быстрый возврат на исходный счёт не восстанавливает согласие на замену остатка")
    func returnToAccountDuringPlanning() async throws {
        let batch = try await history([payment("Карта")])
        let row = payment("Счёт")
        let priorReview = try await comparison([row])
        let matches = try #require(priorReview.postingMatches)
        await priorReview.setAllSinglePostings(true, reviewID: matches.id)
        priorReview.overlapAccepted = true
        await priorReview.confirm()
        try #require(priorReview.phase == .done(imported: 0))

        // Уже сохранённый повтор снова даёт выбор остатка без ручного выбора пар.
        let parser = FakeParser(bank: prior, openingBalance: Money(minorUnits: 20_000, currency: .byn),
                                rows: [row, payment("Аптека", -150)])
        let gate = PausedCategorizer()
        let model = ImportModel(
            registry: ParserRegistry(parsers: [parser]), accounts: accounts, transactions: transactions,
            imports: GRDBImportRepository(database: database), categories: GRDBCategoryRepository(database: database),
            categorizer: gate
        )
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { model.accounts.count == 1 }
        await model.open(try file())
        model.setOpeningBalanceFromStatement(true)
        try #require(model.plan?.proposedOpeningBalance != nil && model.plan?.updatesOpeningBalance == true)

        gate.pause = true
        let pending = Task { await model.setTarget(.new) }
        try await waitUntil { gate.waiting.count == 1 }
        gate.pause = false
        await model.setTarget(.existing(batch.accountID))
        gate.resume()
        await pending.value
        let plan = try #require(model.plan)
        #expect(gate.cancellations == [true] && model.phase == .preview && !model.isPlanning)
        #expect(plan.account.id == batch.accountID && plan.duplicates == 1)
        #expect(plan.proposedOpeningBalance?.minorUnits == 20_000)
        #expect(!plan.updatesOpeningBalance && plan.account.openingBalance.minorUnits == 10_000)
    }

    @Test("Смена счёта или периода во время пересчёта не переносит подтверждения разных партий",
          arguments: [false, true])
    func supersededPostingDecisions(newPeriod: Bool) async throws {
        let original = try await history([payment("Карта А"), payment("Карта В", -900)])
        _ = try await history([payment("Карта Б", -700)], accountID: original.accountID)
        let confirmed = [payment("Счёт А"), payment("Счёт Б", -700)]
        for (index, row) in confirmed.enumerated() {
            let previous = try await comparison([row], batches: 2 + index, fileName: "\(index).csv")
            let review = try #require(previous.postingMatches)
            await previous.setAllSinglePostings(true, reviewID: review.id)
            previous.overlapAccepted = true
            await previous.confirm()
            try #require(previous.phase == .done(imported: 0))
        }
        let saved = try await transactions.importFingerprints(accountID: original.accountID)
        try #require(Set(saved.confirmed.values.map(\.batchID)).count == 2)
        let other = Account(name: "Другой", kind: .card, currency: .byn, bankID: prior.id, maskedNumber: "5678")
        try await accounts.save(other)
        let rows = confirmed + [payment("Счёт В", -900), payment("ATM BLR", -1_200)]
        let parser = PeriodParser(bank: prior, rows: rows, day: Self.day)
        let gate = PausedCategorizer()
        let model = ImportModel(
            registry: ParserRegistry(parsers: [parser]), accounts: accounts, transactions: transactions,
            imports: GRDBImportRepository(database: database), categories: GRDBCategoryRepository(database: database),
            categorizer: gate
        )
        let a = Task { await model.observeAccounts() }
        let b = Task { await model.observeBatches() }
        defer { a.cancel(); b.cancel() }
        try await waitUntil { model.accounts.count == 2 && model.batches.count == 4 }
        await model.open(try file("Вместе.csv", "Вместе"))
        let before = try #require(model.plan)
        try #require(before.duplicates == 2 && before.snapshot.usedPostingIDs == Set(saved.confirmed.values.map(\.transactionID)))
        let link = try #require(before.links.first)
        let watch = Task { await model.observePostingMatches() }
        defer { watch.cancel() }
        try await waitUntil { model.postingMatches != nil }
        let review = try #require(model.postingMatches)
        await model.setAllSinglePostings(true, reviewID: review.id)
        model.overlapAccepted = true
        try #require(model.postingSelection.count == 1 && model.overlapAccepted)

        let later = try file("Позже.csv", "Позже")
        gate.pause = true
        let pending = Task { await model.setIncluded(false, link: link) }
        try await waitUntil { gate.waiting.count == 1 }
        gate.pause = false
        if newPeriod {
            await model.open(later)
        } else {
            await model.setTarget(.existing(other.id))
        }
        gate.resume()
        await pending.value
        await model.setAllSinglePostings(true, reviewID: review.id)
        let after = try #require(model.plan)
        #expect(gate.cancellations == [true] && !model.isPlanning && model.phase == .preview)
        #expect(after.account.id == (newPeriod ? original.accountID : other.id))
        #expect((after.statement.period != before.statement.period) == newPeriod)
        #expect(after.snapshot.confirmedPostings == (newPeriod ? saved.confirmed : [:]))
        #expect(after.snapshot.usedPostingIDs.isEmpty && after.duplicates == 0)
        #expect(after.newTransactions.count == rows.count && after.excludedPostings.isEmpty)
        #expect(model.postingSelection.isEmpty && !model.overlapAccepted && model.postingMatches == nil)
        #expect(model.overlapBlocksImport == !newPeriod)
        #expect(try await transactions.importFingerprints(accountID: original.accountID) == saved)

        // Для другого счёта нужен новый просмотр пересечений. Другой период
        // можно записать сразу, не меняя прежние подтверждения этого счёта.
        await model.confirm()
        #expect(model.phase == (newPeriod ? .done(imported: rows.count) : .preview))
        let result = try await transactions.importFingerprints(accountID: original.accountID)
        #expect(result.confirmed == saved.confirmed)
        #expect(result.exact.count == saved.exact.count + (newPeriod ? rows.count : 0))
        #expect(try await transactions.transactions(TransactionQuery(accountID: other.id)).isEmpty)
    }

    @Test("Обычная выписка с точным дублем расширяет историю и сохраняет итог 75 BYN в обоих порядках",
          arguments: [false, true])
    func ordinaryExtension(longFirst: Bool) async throws {
        let recent = payment("Кофе")
        var earlier = payment("Билеты", -2_000)
        earlier.bookedAt = Self.day.addingTimeInterval(-86_400)
        earlier.postedAt = earlier.bookedAt
        let full = [earlier, recent]
        let first = makeModel(FakeParser(bank: prior,
                                         openingBalance: Money(minorUnits: longFirst ? 10_000 : 8_000, currency: .byn),
                                         rows: longFirst ? full : [recent]))
        let a = Task { await first.observeAccounts() }
        let b = Task { await first.observeBatches() }
        defer { a.cancel(); b.cancel() }
        await first.open(try file("Первая.csv", "Первая"))
        try await waitUntil { !first.overlapBlocksImport }
        await first.confirm()
        let id = try #require(first.plan?.account.id)
        var before = accounts.observeBalances().makeAsyncIterator()
        #expect(try await before.next()?[id]?.minorUnits == 7_500)
        let second = try await comparison(longFirst ? [recent] : full, opening: longFirst ? 8_000 : 10_000)
        let plan = try #require(second.plan)
        #expect(plan.duplicates == 1 && plan.proposedOpeningBalance == nil)
        #expect(plan.updatesOpeningBalance == !longFirst)
        #expect(plan.account.openingBalance.minorUnits == 10_000)
        if !longFirst {
            second.overlapAccepted = true
            await second.confirm()
            try #require(second.phase == .done(imported: 1))
        } else {
            #expect(!plan.hasChanges)
        }
        var after = accounts.observeBalances().makeAsyncIterator()
        #expect(try await after.next()?[id]?.minorUnits == 7_500)
        #expect(try await transactions.transactions(TransactionQuery()).count == 2)
        if !longFirst {
            try await GRDBImportRepository(database: database).rollback(plan.batchID)
            var restored = accounts.observeBalances().makeAsyncIterator()
            #expect(try await restored.next()?[id]?.minorUnits == 7_500)
        }
    }

    @Test("Конкурирующее подтверждение отменяет устаревшее превью, новая сверка снова предлагает платёж")
    func postingRace() async throws {
        let batch = try await history([payment("Карта")])
        let first = try await comparison([payment("Кофе")])
        let second = try await comparison([payment("Такси")], fileName: "Ещё.csv")
        for model in [first, second] {
            let review = try #require(model.postingMatches)
            await model.setAllSinglePostings(true, reviewID: review.id)
            model.overlapAccepted = true
            try #require(!model.overlapBlocksImport && model.plan?.onlyPostingDecisions == true)
        }
        await first.confirm()
        #expect(first.phase == .done(imported: 0))
        await second.confirm()
        #expect(second.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(try await transactions.transactions(TransactionQuery()).count == 1)
        #expect(try await transactions.fingerprints(accountID: batch.accountID).count == 2)
        let retry = try await comparison([payment("Такси")], batches: 2, fileName: "Ещё.csv")
        #expect(retry.postingMatches?.possibleCount == 1 && retry.plan?.newTransactions.count == 1)
    }

    @Test("Параллельное сохранение выбора для того же файла не позволяет создать второй счёт")
    func postingDuplicateAccountRace() async throws {
        _ = try await history([payment("Карта")])
        let first = try await comparison([payment("Кофе")])
        let second = try await comparison([payment("Кофе")])
        await second.setTarget(.new)
        let observation = Task { await second.observePostingMatches() }
        try await waitUntil { second.postingMatches != nil }
        observation.cancel()
        await observation.value
        second.overlapAccepted = true
        try #require(!second.overlapBlocksImport)
        let review = try #require(first.postingMatches)
        await first.setAllSinglePostings(true, reviewID: review.id)
        first.overlapAccepted = true
        await first.confirm()
        try #require(first.phase == .done(imported: 0))
        // Состав операций не изменился. Второе превью ещё не видит новую партию.
        await second.confirm()
        #expect(second.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        var live = accounts.observeAccounts().makeAsyncIterator()
        #expect(try await live.next()?.count == 1)
        #expect(try await transactions.transactions(TransactionQuery()).count == 1)
    }

    @Test("Откат и повторное решение с тем же отпечатком не подменяют снимок открытого превью")
    func postingReassigned() async throws {
        let source = try await history([payment("Магазин А"), payment("Магазин Б")])
        func choose(_ index: Int) async throws -> UUID {
            let model = try await comparison([payment("Кофе")])
            let review = try #require(model.postingMatches)
            let group = try #require(review.groups.first)
            try #require(group.saved.count == 2 && group.incoming.count == 1)
            await model.setPosting(group.incoming[0].id, matching: group.saved[index].id, reviewID: review.id)
            model.overlapAccepted = true
            await model.confirm()
            try #require(model.phase == .done(imported: 0))
            return try #require(model.plan?.batchID)
        }
        let first = try await choose(0)
        let pending = try await comparison([payment("Кофе"), payment("Чай")], batches: 2, fileName: "Сводная.csv")
        let review = try #require(pending.postingMatches)
        try #require(review.possibleCount == 1)
        await pending.setAllSinglePostings(true, reviewID: review.id)
        pending.overlapAccepted = true
        let previous = try await transactions.fingerprints(accountID: source.accountID)
        try await GRDBImportRepository(database: database).rollback(first)
        _ = try await choose(1)
        #expect(try await transactions.fingerprints(accountID: source.accountID) == previous)
        await pending.confirm()
        #expect(pending.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(try await transactions.fingerprints(accountID: source.accountID) == previous)
    }

    @Test("Удаление второй стороны перевода не даёт записать ни отпечаток повтора, ни партию")
    func postingAtomicity() async throws {
        let batch = try await history([payment("Покупка")])
        let other = Account(name: "Другой банк", kind: .card, currency: .byn)
        try await accounts.save(other)
        let partner = FinanceTransaction(accountID: other.id, bookedAt: Self.day, amount: Money(minorUnits: 700, currency: .byn),
                                         merchantRaw: "Перевод на свою карту", source: .imported)
        try await transactions.save([partner])
        let rows = [payment("Кофе"), payment("Перевод на свою карту", -700)]
        let model = try await comparison(rows)
        let review = try #require(model.postingMatches)
        await model.setAllSinglePostings(true, reviewID: review.id)
        try #require(model.plan?.transferLinks.first?.transactionID == partner.id)
        model.overlapAccepted = true
        // Снимок пересечения не видит другой банк. Партнёра проверяет снимок переводов.
        try await transactions.delete(partner.id)
        await model.confirm()
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(model.plan == nil)
        #expect(try await transactions.transactions(TransactionQuery()).count == 1)
        #expect(try await transactions.fingerprints(accountID: batch.accountID).count == 1)
        let retry = try await comparison(rows)
        #expect(retry.postingMatches?.possibleCount == 1 && retry.plan?.newTransactions.count == 2)
    }

    @Test("Группа два на два требует ручных пар. Совпадения другого счёта остаются только подсказками")
    func postingTwoAccounts() async throws {
        let batch = try await history([payment("Магазин"), payment("Маркет")])
        let other = Account(name: "Другая карта", kind: .card, currency: .byn, bankID: prior.id, maskedNumber: "9988")
        try await accounts.save(other)
        let elsewhere = try await history([payment("Третий магазин")], accountID: other.id)
        let model = try await comparison([payment("Покупка 1"), payment("Покупка 2")], batches: 2)
        let review = try #require(model.postingMatches)
        let group = try #require(review.groups.first)
        try #require(group.saved.count == 2 && group.incoming.count == 2)
        #expect(review.counts == [batch.id: 2, elsewhere.id: 1] && review.possibleCount == 2)
        let foreign = try #require(review.reviewed.first { $0.accountID == other.id })
        await model.setPosting(group.incoming[0].id, matching: foreign.id, reviewID: review.id)
        await model.setAllSinglePostings(true, reviewID: review.id)
        #expect(model.postingSelection.isEmpty)
        for (incoming, saved) in zip(group.incoming, group.saved.reversed()) {
            await model.setPosting(incoming.id, matching: saved.id, reviewID: review.id)
        }
        try #require(model.plan?.onlyPostingDecisions == true)
        model.overlapAccepted = true
        await model.confirm()
        #expect(model.phase == .done(imported: 0))
        #expect(try await transactions.fingerprints(accountID: other.id).count == 1)
        #expect(try await transactions.fingerprints(accountID: batch.accountID).count == 4)
    }

    @Test("При работающем наблюдении смена описания отменяет выбранную пару до подтверждения")
    func postingLiveEdit() async throws {
        _ = try await history([payment("А")])
        let model = try await comparison([payment("Б")])
        let review = try #require(model.postingMatches)
        let watch = Task { await model.observePostingMatches() }
        defer { watch.cancel() }
        await model.setAllSinglePostings(true, reviewID: review.id)
        var saved = try #require(review.groups.first?.saved.first)
        saved.merchantRaw = "Новая версия"
        try await transactions.save([saved])
        try await waitUntil { model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)) }
        #expect(model.plan == nil && !model.isPlanning)
    }

    /// Две строки выписки и платёж другого банка равноудалены. Скрытие одной
    /// строки снимает неоднозначность, её возврат восстанавливает исходный выбор.
    func ambiguousPostingTransfers(
        incoming: Bool, fallback: Bool = false
    ) async throws -> (ImportModel, PostingMatches, FinanceTransaction) {
        _ = try await history([payment("Покупка", -10_000), payment("Зарплата", 10_000)])
        let other = Account(name: "Другой банк", kind: .card, currency: .byn)
        try await accounts.save(other)
        let partner = FinanceTransaction(
            accountID: other.id, bookedAt: Self.day, amount: Money(minorUnits: incoming ? -10_000 : 10_000, currency: .byn),
            merchantRaw: "Перевод P2P", source: .manual
        )
        var partners = [partner]
        if fallback {
            partners.append(FinanceTransaction(
                accountID: other.id, bookedAt: Self.day.addingTimeInterval(3_600), amount: partner.amount,
                merchantRaw: "Перевод P2P", source: .manual
            ))
        }
        try await transactions.save(partners)
        let model = try await comparison([payment("Перевод 123456", -10_000), payment("Перевод 123456", 10_000)])
        let review = try #require(model.postingMatches)
        try #require(review.groups.count == 2 && review.groups.allSatisfy(\.isSinglePair))
        try #require(model.plan?.transferLinks.map(\.transactionID) == (fallback ? [partners[1].id] : []))
        let saved = try await transactions.transactions(TransactionQuery(accountID: other.id))
        return (model, review, try #require(saved.first { $0.id == partner.id }))
    }

    enum PostingOrder: CaseIterable { case together, debitFirst, creditFirst }

    struct PostingSequence {
        let skip: PostingOrder
        let restore: PostingOrder
        static let all = PostingOrder.allCases.flatMap { skip in
            PostingOrder.allCases.map { PostingSequence(skip: skip, restore: $0) }
        }
    }

    /// Меняем только отметки повторов, проверяя также состав промежуточного плана.
    func cyclePostings(
        _ steps: PostingSequence, in model: ImportModel, review: PostingMatches,
        checkSingle: (FinanceTransaction) throws -> Void
    ) async throws {
        func apply(_ order: PostingOrder, skip: Bool) async throws {
            if order == .together {
                await model.setAllSinglePostings(skip, reviewID: review.id)
                return
            }
            let debitFirst = order == .debitFirst
            let first = try #require(review.groups.first { $0.incoming[0].amount.isNegative == debitFirst })
            let last = try #require(review.groups.first { $0.id != first.id })
            await model.setPosting(first.incoming[0].id, matching: skip ? first.saved[0].id : nil, reviewID: review.id)
            let visible = skip ? last.incoming[0] : first.incoming[0]
            try #require(model.plan?.newTransactions.map(\.id) == [visible.id])
            try checkSingle(visible)
            await model.setPosting(last.incoming[0].id, matching: skip ? last.saved[0].id : nil, reviewID: review.id)
        }

        try await apply(steps.skip, skip: true)
        try #require(model.plan?.onlyPostingDecisions == true && model.postingSelection.count == 2)
        try await apply(steps.restore, skip: false)
        try #require(model.phase == .preview && model.postingSelection.isEmpty)
    }

    @Test("Сброс отметок возвращает исходную неоднозначность при любом порядке зачёта и возврата строк",
          arguments: [false, true], PostingSequence.all)
    func postingTransferReset(incoming: Bool, steps: PostingSequence) async throws {
        try await checkPostingSequence(steps, incoming: incoming, fallback: false)
    }

    @Test("При возврате строк временная пара уступает исходной с другим платежом",
          arguments: [false, true], PostingSequence.all)
    func postingTransferReplacement(incoming: Bool, steps: PostingSequence) async throws {
        try await checkPostingSequence(steps, incoming: incoming, fallback: true)
    }

    private func checkPostingSequence(_ steps: PostingSequence, incoming: Bool, fallback: Bool) async throws {
        let (model, review, partner) = try await ambiguousPostingTransfers(incoming: incoming, fallback: fallback)
        let initial = try #require(model.plan)
        let before = try await transactions.transactions(TransactionQuery())

        try await cyclePostings(steps, in: model, review: review) { visible in
            let hasPartner = visible.amount == partner.amount.negated
            #expect(model.plan?.transferLinks.map(\.transactionID) == (hasPartner ? [partner.id] : []))
        }
        let plan = try #require(model.plan)
        #expect(plan.batchID == initial.batchID && plan.newTransactions.map(\.id) == initial.newTransactions.map(\.id))
        #expect(plan.links.map(\.id) == initial.links.map(\.id) && plan.transferLinks == initial.transferLinks)
        #expect(plan.newTransactions.map(\.transferPairID) == initial.newTransactions.map(\.transferPairID))
        #expect(!model.canConfirm && model.overlapBlocksImport)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == before.count + 2 && saved.first { $0.id == partner.id } == partner)
        #expect(saved.compactMap(\.transferPairID) == initial.links.flatMap { [$0.id, $0.id] })
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        let remaining = try await transactions.transactions(TransactionQuery())
        #expect(Set(remaining.map(\.id)) == Set(before.map(\.id)) && remaining.allSatisfy { $0.transferPairID == nil })
    }

    enum TemporaryTransferChoice: CaseIterable { case declined, reenabled, restoreAfterReset, rejectReplacement }

    @Test("Сброс отметок сохраняет явный отказ и категорию. Успешный возврат снова допускает автоматический подбор",
          arguments: [false, true], TemporaryTransferChoice.allCases)
    func postingTransferChoice(incoming: Bool, choice: TemporaryTransferChoice) async throws {
        let (model, review, partner) = try await ambiguousPostingTransfers(
            incoming: incoming, fallback: choice == .rejectReplacement
        )
        let other = try #require(review.groups.first { $0.incoming[0].amount == partner.amount })
        let paired = try #require(review.groups.first { $0.id != other.id })
        await model.setPosting(other.incoming[0].id, matching: other.saved[0].id, reviewID: review.id)
        let link = try #require(model.plan?.links.first)
        await model.setIncluded(false, link: link)
        let category = FinanceCategory.systemID(for: incoming ? "salary" : "gifts")
        model.setCategory(category, for: paired.incoming[0].id)
        if choice == .reenabled {
            await model.setIncluded(true, link: link)
            try #require(model.plan?.transferLinks.map(\.transactionID) == [partner.id])
        }
        await model.setPosting(paired.incoming[0].id, matching: paired.saved[0].id, reviewID: review.id)
        try #require(model.plan?.onlyPostingDecisions == true)
        await model.setAllSinglePostings(false, reviewID: review.id)
        if choice == .restoreAfterReset || choice == .rejectReplacement {
            // Ровно эту связь вернуть уже нельзя. Соседнюю пользователь не выбирал.
            let declined = try #require(model.plan?.links.first { $0.isExcluded })
            await model.setIncluded(true, link: declined)
            #expect(model.errorMessage == ImportModel.message(for: PreviewTransferDecisions.UnavailableLink(id: link.id)))
        }
        try #require(model.phase == .preview && model.postingSelection.isEmpty)
        let plan = try #require(model.plan)
        #expect(plan.links.filter(\.isExcluded).map(\.id) == (choice == .reenabled ? [] : [link.id]))
        #expect(plan.transferLinks.isEmpty && plan.newTransactions.allSatisfy { $0.transferPairID == nil })
        let edited = try #require(plan.newTransactions.first { $0.id == paired.incoming[0].id })
        #expect(edited.categoryLocked && edited.categoryID == category)
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.first { $0.id == partner.id } == partner)
        #expect(saved.first { $0.id == edited.id }?.categoryID == category)
    }

    enum SuspendedHistory: CaseIterable { case edited, competitor, unrelated, beforeCommit }

    @Test("Скрытие пары не обновляет снимок под изменённую историю и не мешает посторонним операциям",
          arguments: [false, true], SuspendedHistory.allCases)
    func postingTransferHistory(incoming: Bool, change: SuspendedHistory) async throws {
        let amount: Int64 = incoming ? 10_000 : -10_000
        _ = try await history([payment("Платёж по карте", amount)])
        let other = Account(name: "Другой банк", kind: .card, currency: .byn)
        try await accounts.save(other)
        let partner = FinanceTransaction(
            accountID: other.id, bookedAt: Self.day.addingTimeInterval(900), amount: Money(minorUnits: -amount, currency: .byn),
            merchantRaw: "Перевод P2P", source: .manual
        )
        try await transactions.save([partner])
        let model = try await comparison([payment("Перевод P2P", amount)])
        let review = try #require(model.postingMatches)
        try #require(model.plan?.transferLinks.map(\.transactionID) == [partner.id])
        await model.setAllSinglePostings(true, reviewID: review.id)
        try #require(model.plan?.onlyPostingDecisions == true)
        if change == .beforeCommit { await model.setAllSinglePostings(false, reviewID: review.id) }
        if change == .edited {
            var edited = partner
            edited.merchantRaw = "Перевод P2P исправлен"
            try await transactions.save([edited])
        } else {
            var extra = FinanceTransaction(accountID: other.id, bookedAt: Self.day, amount: partner.amount,
                                           merchantRaw: "Перевод P2P", source: .manual)
            if change == .unrelated { extra.amount.minorUnits += 1 }
            try await transactions.save([extra])
        }
        let before = try await transactions.transactions(TransactionQuery())
        if change != .beforeCommit { await model.setAllSinglePostings(false, reviewID: review.id) }
        model.overlapAccepted = true
        await model.confirm()
        if change == .unrelated {
            try #require(model.phase == .done(imported: 1))
            #expect(model.plan?.transferLinks.map(\.transactionID) == [partner.id])
        } else {
            #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
            #expect(try await transactions.transactions(TransactionQuery()) == before)
        }
    }

    @Test("При поочерёдном возврате двух пар каждая проверяется на своём шаге", arguments: [false, true])
    func postingTransferPartialReset(incoming: Bool) async throws {
        let amount: Int64 = incoming ? 10_000 : -10_000
        _ = try await history([payment("Покупка", amount), payment("Покупка", amount * 2)])
        let other = Account(name: "Другой банк", kind: .card, currency: .byn)
        try await accounts.save(other)
        let partners = [amount, amount * 2].map {
            FinanceTransaction(accountID: other.id, bookedAt: Self.day.addingTimeInterval(900),
                               amount: Money(minorUnits: -$0, currency: .byn), merchantRaw: "Перевод P2P", source: .manual)
        }
        try await transactions.save(partners)
        let model = try await comparison([payment("Перевод P2P", amount), payment("Перевод P2P", amount * 2)])
        let review = try #require(model.postingMatches)
        try #require(model.plan?.links.count == 2)
        await model.setAllSinglePostings(true, reviewID: review.id)
        try #require(model.plan?.onlyPostingDecisions == true)
        let rival = FinanceTransaction(accountID: other.id, bookedAt: Self.day, amount: partners[1].amount,
                                       merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([rival])
        let before = try await transactions.transactions(TransactionQuery())
        let first = try #require(review.groups.first { $0.incoming.first?.amount.minorUnits == amount })
        await model.setPosting(first.incoming[0].id, matching: nil, reviewID: review.id)
        try #require(model.phase == .preview && model.plan?.transferLinks.map(\.transactionID) == [partners[0].id])
        await model.setAllSinglePostings(false, reviewID: review.id)
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(!model.canConfirm && model.plan == nil)
        #expect(try await transactions.transactions(TransactionQuery()) == before)
    }

    enum HiddenPostingChoice: CaseIterable { case assigned, cleared, hidden, withoutToggle }

    @Test("Категория при скрытом переключателе не препятствует явному возврату исходной пары",
          arguments: [false, true], HiddenPostingChoice.allCases)
    func transferDecisionHiddenPosting(incoming: Bool, choice: HiddenPostingChoice) async throws {
        let amount: Int64 = incoming ? 10_000 : -10_000
        _ = try await history([payment("Платёж по карте", amount)])
        let model = try await comparison([payment("Перевод 123456", amount), payment("Перевод 123456", -amount)])
        let review = try #require(model.postingMatches)
        let link = try #require(model.plan?.links.first)
        let skipped = incoming ? link.incoming : link.outgoing
        let edited = incoming ? link.outgoing : link.incoming
        let original = try #require(review.groups.first?.saved.first)
        if choice != .withoutToggle { await model.setIncluded(false, link: link) }
        await model.setPosting(skipped.id, matching: original.id, reviewID: review.id)
        try #require(model.plan?.links.isEmpty == true && model.plan?.newTransactions.map(\.id) == [edited.id])
        let key = incoming ? "gifts" : "salary"
        let category = choice == .cleared ? nil : FinanceCategory.systemID(for: key)
        model.setCategory(category, for: edited.id)
        if choice == .hidden {
            model.overlapAccepted = true
            try await hideTransferCategory(key, in: model)
        }
        await model.setPosting(skipped.id, matching: nil, reviewID: review.id)
        try #require(model.plan?.links.first?.isExcluded == true)
        await model.setIncluded(true, link: link)
        try #require(model.phase == .preview)
        let active = try #require(model.plan)
        #expect(active.newTransactions.count == 2)
        #expect(active.newTransactions.allSatisfy { $0.transferPairID == link.id && !$0.categoryLocked })
        await model.setIncluded(false, link: link)
        let restored = try #require(model.plan?.newTransactions.first { $0.id == edited.id })
        if choice == .hidden {
            #expect(!restored.categoryLocked && restored.categoryID != category)
        } else {
            #expect(restored.categoryLocked && restored.categoryID == category)
        }
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 3 && saved.allSatisfy { $0.transferPairID == nil })
        let persisted = try #require(saved.first { $0.id == edited.id })
        #expect(persisted.categoryLocked == restored.categoryLocked && persisted.categoryID == restored.categoryID)
    }

    @Test("При зачёте повтора исходная пара не отдаёт платёж соседней строке",
          arguments: [false, true], [false, true])
    func transferDecisionSuspendedLink(incoming: Bool, restoreFirst: Bool) async throws {
        let amount: Int64 = incoming ? 10_000 : -10_000
        _ = try await history([payment("Платёж по карте", amount)])
        let other = Account(name: "Другой банк", kind: .card, currency: .byn)
        try await accounts.save(other)
        let partner = FinanceTransaction(
            accountID: other.id, bookedAt: Self.day, amount: Money(minorUnits: -amount, currency: .byn),
            merchantRaw: "Перевод P2P", source: .manual
        )
        try await transactions.save([partner])
        var later = payment("Перевод P2P", amount)
        later.bookedAt.addTimeInterval(3_600)
        let model = try await comparison([payment("Перевод P2P", amount), later])
        let review = try #require(model.postingMatches)
        let link = try #require(model.plan?.links.first)
        let first = incoming ? link.incoming : link.outgoing
        try #require(first.bookedAt == Self.day)
        let original = try #require(review.groups.first?.saved.first)
        if restoreFirst {
            await model.setIncluded(false, link: link)
            await model.setIncluded(true, link: link)
        }
        await model.setPosting(first.id, matching: original.id, reviewID: review.id)
        try #require(model.postingSelection[first.id] == original.id)
        #expect(model.plan?.links.isEmpty == true && model.plan?.transferLinks.isEmpty == true)
        #expect(model.plan?.newTransactions.first?.transferPairID == nil)
        await model.setPosting(first.id, matching: nil, reviewID: review.id)
        try #require(model.phase == .preview && model.plan?.links.first?.id == link.id)
        #expect(model.plan?.transferLinks.map(\.transactionID) == [partner.id])
    }
}

/// Одинаковые суммы и описания в двух файлах, отличаются только дни операций и период.
private struct PeriodParser: StatementParser {
    let bank: BankInfo
    let rows: [ParsedRow]
    let day: Date
    let id: ParserID = "test.period"
    let formats: Set<StatementFormat> = [.csv]

    func confidence(for document: StatementDocument) -> Double { 1 }

    func parse(_ document: StatementDocument) throws(ParseError) -> ParsedStatement {
        let date = document.fileName == "Позже.csv" ? day.addingTimeInterval(7 * 86_400) : day
        let payments = rows.map { row in
            ParsedRow(bookedAt: date, postedAt: date, amount: row.amount, description: row.description)
        }
        return try FakeParser(bank: bank, rows: payments, period: DateInterval(start: date, duration: 1)).parse(document)
    }
}
