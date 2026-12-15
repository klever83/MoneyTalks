import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    private func byn(_ minor: Int64) -> Money { Money(minorUnits: minor, currency: .byn) }

    /// Одинаковые покупки в последнюю секунду периода должны остаться двумя строками.
    /// У проведённых операций, как у Беларусбанка, отдельной даты проведения нет.
    private var completeStatement: FakeParser {
        let period = DateInterval(start: Self.day, duration: 3_600)
        let credit = ParsedRow(bookedAt: period.start, amount: byn(2_000), description: "Зачисление")
        let coffee = ParsedRow(bookedAt: period.end, amount: byn(-384), description: "Кофе")
        return FakeParser(openingBalance: byn(10_000), closingBalance: byn(11_232),
                          rows: [credit, coffee, coffee], period: period)
    }

    /// Открываем файл после загрузки счёта. Наблюдатель остановлен, чтобы
    /// конкурентные изменения проверяла сама транзакция сохранения.
    private func previewOnCard(_ parser: FakeParser, contents: String = "Синтетическая выписка") async throws -> ImportModel {
        let model = makeModel(parser)
        let observer = Task { await model.observeAccounts() }
        defer { observer.cancel() }
        try await waitUntil { model.accounts.count == 1 }
        observer.cancel()
        await observer.value
        await model.open(try file("Повтор.csv", contents))
        try #require(model.phase == .preview)
        return model
    }

    /// Старая версия прочитала из тех же байтов все операции, но пропустила оба остатка.
    private func repeatWithoutOldBalances() async throws -> ImportModel {
        var old = completeStatement
        old.openingBalance = nil
        old.closingBalance = nil
        let first = makeModel(old)
        await first.open(try file("Первая.csv", "Синтетическая выписка"))
        await first.confirm()
        try #require(first.phase == .done(imported: 3))
        let model = try await previewOnCard(completeStatement)
        try #require(model.alreadyImported?.id == first.plan?.batchID)
        try #require(model.plan?.onlyOpeningBalance == true)
        return model
    }

    private func history(in db: AppDatabase) async throws -> [ImportBatch] {
        var batches = GRDBImportRepository(database: db).observeBatches().makeAsyncIterator()
        return try #require(try await batches.next())
    }

    private func balance(in db: AppDatabase) async throws -> Money {
        var balances = GRDBAccountRepository(database: db).observeBalances().makeAsyncIterator()
        return try #require(try await balances.next()?.values.first)
    }

    @Test("Повтор файла исправляет 12,32 на 112,32 BYN только с отдельного согласия и без новых операций")
    func confirmedOpeningCorrection() async throws {
        let model = try await repeatWithoutOldBalances()
        let plan = try #require(model.plan)
        let initial = try await transactions.transactions(TransactionQuery())
        let source = try #require(model.alreadyImported)
        #expect(!source.isOpeningBalanceCorrection && plan.duplicates == 3)
        #expect(plan.snapshot.account?.openingBalance == byn(0) && plan.proposedOpeningBalance == byn(10_000))
        #expect(!plan.hasChanges && !plan.updatesOpeningBalance && !model.canConfirm)
        #expect(plan.accountsToSave.isEmpty && plan.transactionsToSave.isEmpty && plan.previousOpeningBalance == nil)
        model.overlapAccepted = true
        await model.confirm()
        #expect(model.phase == .preview)

        model.setOpeningBalanceFromStatement(true)
        #expect(model.canConfirm && model.plan?.previousOpeningBalance == byn(0))
        model.setOpeningBalanceFromStatement(false)
        #expect(!model.canConfirm && model.plan?.account.openingBalance == byn(0))
        await model.confirm()
        model.setOpeningBalanceFromStatement(true)
        await model.setTarget(.new)
        #expect(model.target == .new && model.plan?.onlyOpeningBalance == false)
        await model.setTarget(.existing(source.accountID))
        #expect(model.plan?.onlyOpeningBalance == true && !model.canConfirm)
        model.setOpeningBalanceFromStatement(true)
        model.reset()
        await model.open(try file("Повтор.csv", "Синтетическая выписка"))
        #expect(!model.canConfirm && model.plan?.updatesOpeningBalance == false)
        #expect(try await history(in: database) == [source])
        #expect(try await balance(in: database) == byn(1_232))

        model.setOpeningBalanceFromStatement(true)
        try #require(model.canConfirm)
        await model.confirm()
        #expect(model.phase == .done(imported: 0))
        #expect(try await balance(in: database) == byn(11_232))
        #expect(try await transactions.transactions(TransactionQuery()) == initial)
        let batches = try await history(in: database)
        let correction = try #require(batches.first { $0.id == model.plan?.batchID })
        #expect(batches.count == 2 && correction.isOpeningBalanceCorrection && !correction.createdAccount)
        #expect(correction.fileHash == source.fileHash && correction.duplicateCount == 3)
        #expect(correction.previousOpeningBalanceMinor == 0 && correction.appliedOpeningBalanceMinor == 10_000)

        let again = try await previewOnCard(completeStatement)
        #expect(again.plan?.proposedOpeningBalance == nil && !again.canConfirm)
        await again.confirm()
        #expect(try await history(in: database) == batches)
        await again.rollback(correction)
        await again.rollback(correction)
        #expect(try await balance(in: database) == byn(1_232))
        #expect(try await history(in: database) == [source])
        #expect(try await transactions.transactions(TransactionQuery()) == initial)
        let retry = try await previewOnCard(completeStatement)
        #expect(retry.plan?.onlyOpeningBalance == true && !retry.canConfirm)
    }

    @Test("При точном повторе подтверждение пересечения и замена остатка требуют разных решений")
    func overlapAndOpeningCorrection() async throws {
        _ = try await repeatWithoutOldBalances()
        var parser = completeStatement
        parser.bank = BankInfo(id: parser.bank.id, name: parser.bank.name, country: "BY", hasOverlappingFormats: true)
        let model = try await previewOnCard(parser)
        let observer = Task { await model.observeBatches() }
        defer { observer.cancel() }
        try await waitUntil { model.batches.count == 1 }
        model.overlapAccepted = true
        await model.confirm()
        #expect(!model.canConfirm && model.plan?.updatesOpeningBalance == false)
        model.setOpeningBalanceFromStatement(true)
        #expect(model.overlaps.count == 1 && model.overlapBlocksImport && !model.canConfirm)
        model.overlapAccepted = true
        try #require(model.canConfirm)
        await model.confirm()
        #expect(model.phase == .done(imported: 0))
        #expect(try await balance(in: database) == byn(11_232))
    }

    @Test("Пересчёт справочника сохраняет согласие только при неизменных операциях",
          arguments: [false, true])
    func refreshOpeningCorrection(changePayment: Bool) async throws {
        let model = try await repeatWithoutOldBalances()
        model.setOpeningBalanceFromStatement(true)
        if changePayment {
            var payment = try #require(try await transactions.transactions(TransactionQuery()).first)
            payment.note = "Изменено вручную"
            try await transactions.save([payment])
        }
        var category = try #require(model.categories.all.first { $0.systemKey == "taxi" })
        category.isHidden = true
        try await GRDBCategoryRepository(database: database).save(category)
        let observer = Task { await model.observePreviewCategories() }
        defer { observer.cancel() }
        try await waitUntil {
            model.phase != .preview || model.categories.all.contains { $0.id == category.id && $0.isHidden }
        }
        if changePayment {
            #expect(model.plan == nil && !model.canConfirm)
            #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        } else {
            #expect(model.canConfirm && model.plan?.updatesOpeningBalance == true)
        }
    }

    @Test("Правка после согласия отменяет исправление вместе с записью истории",
          arguments: ["balance", "delete", "amount", "insert", "rollback"])
    func staleOpeningCorrection(change: String) async throws {
        let model = try await repeatWithoutOldBalances()
        let card = try #require(model.plan?.snapshot.account)
        model.setOpeningBalanceFromStatement(true)
        try #require(model.canConfirm)
        // Изменяем последнюю покупку. Первая дата и набор отпечатков останутся прежними.
        var coffee = try #require(try await transactions.transactions(TransactionQuery()).first)
        switch change {
        case "balance":
            let edit = AccountEdit(original: card, name: card.name, kind: card.kind, balance: (byn(1_232), byn(777)))
            try await accounts.update(edit)
        case "delete":
            try await transactions.delete(coffee.id)
        case "amount":
            coffee.amount = byn(-385)
            try await transactions.save([coffee])
        case "insert":
            let rows = [-1, 1].map { minor in
                FinanceTransaction(accountID: card.id, bookedAt: coffee.bookedAt, amount: byn(Int64(minor)),
                                   merchantRaw: "Вручную", source: .manual)
            }
            try await transactions.save(rows)
        default:
            try await GRDBImportRepository(database: database).rollback(try #require(model.alreadyImported).id)
        }
        let before = try await balance(in: database)
        let payments = try await transactions.transactions(TransactionQuery())
        let batches = try await history(in: database)
        await model.confirm()
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(model.plan == nil && !model.canConfirm)
        #expect(try await balance(in: database) == before)
        #expect(try await history(in: database) == batches)
        #expect(try await transactions.transactions(TransactionQuery()) == payments)
        if change != "balance" {
            let again = try await previewOnCard(completeStatement)
            #expect(again.plan?.proposedOpeningBalance == nil)
        }
    }

    @Test("После ручной правки откат не возвращает старую сумму даже при совпадении нового остатка")
    func manualBalanceAfterCorrection() async throws {
        let model = try await repeatWithoutOldBalances()
        model.setOpeningBalanceFromStatement(true)
        await model.confirm()
        let correction = try #require(try await history(in: database).first { $0.isOpeningBalanceCorrection })
        for (from, to) in [(11_232, 777), (777, 11_232)] {
            var stream = accounts.observeAccounts().makeAsyncIterator()
            let card = try #require(try await stream.next()?.first)
            let edit = AccountEdit(original: card, name: card.name, kind: card.kind,
                                   balance: (byn(Int64(from)), byn(Int64(to))))
            try await accounts.update(edit)
        }
        await model.rollback(correction)
        #expect(try await balance(in: database) == byn(11_232))
        #expect(try await history(in: database).count == 1)
    }

    @Test("Копия сохраняет цепочку исправления и более раннего импорта при обоих порядках отката",
          arguments: [false, true])
    func restoredOpeningCorrection(correctionFirst: Bool) async throws {
        let model = try await repeatWithoutOldBalances()
        model.setOpeningBalanceFromStatement(true)
        await model.confirm()
        try #require(model.phase == .done(imported: 0))
        let correction = try #require(model.plan?.batchID)

        // Более ранняя выписка добавляет 10 BYN и переносит начальный остаток со 100 на 90 BYN.
        var full = completeStatement
        let date = Self.day.addingTimeInterval(-86_400)
        full.period = DateInterval(start: date, end: try #require(full.period).end)
        full.openingBalance = byn(9_000)
        full.rows.insert(ParsedRow(bookedAt: date, amount: byn(1_000), description: "Раньше"), at: 0)
        let extended = try await previewOnCard(full, contents: "Более ранняя выписка")
        await extended.confirm()
        try #require(extended.phase == .done(imported: 1))
        let earlier = try #require(extended.plan?.batchID)
        let backup = folder.appendingPathComponent("Остаток.sqlite")
        try await GRDBBackupService(database: database).exportBackup(to: backup)
        let restored = try AppDatabase.inMemory()
        try await GRDBBackupService(database: restored).restoreBackup(from: backup)
        let repo = GRDBImportRepository(database: restored)
        #expect(try await history(in: restored).first { $0.id == correction }?.isOpeningBalanceCorrection == true)
        #expect(try await balance(in: restored) == byn(11_232))
        try await repo.rollback(correctionFirst ? correction : earlier)
        #expect(try await balance(in: restored) == byn(11_232))
        try await repo.rollback(correctionFirst ? earlier : correction)
        #expect(try await balance(in: restored) == byn(1_232))
        let original = try #require(model.alreadyImported)
        #expect(try await history(in: restored) == [original])
        let saved = try await GRDBTransactionRepository(database: restored).transactions(TransactionQuery())
        #expect(saved.count == 3 && saved.allSatisfy { $0.importBatchID == original.id })
    }
}
