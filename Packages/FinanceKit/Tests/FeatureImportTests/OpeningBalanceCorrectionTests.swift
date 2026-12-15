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

    /// Импорт направляем на счёт, созданный в форме. У него нет ни банка, ни номера карты.
    private func importOnManualAccount() async throws -> Account {
        let card = Account(name: "Моя карта", kind: .card, currency: .byn)
        try await accounts.save(card)
        var old = completeStatement
        old.openingBalance = nil
        old.closingBalance = nil
        let first = try await previewOnCard(old)
        await first.setTarget(.existing(card.id))
        await first.confirm()
        try #require(first.phase == .done(imported: 3))
        return card
    }

    @Test("Счёт без банка допускает исправление по тому же файлу и конкретной партии своих операций")
    func manualAccountOpeningCorrection() async throws {
        let card = try await importOnManualAccount()
        let repeatFile = try await previewOnCard(completeStatement)
        await repeatFile.setTarget(.existing(card.id))
        let source = try #require(repeatFile.alreadyImported)
        let plan = try #require(repeatFile.plan)
        #expect(plan.duplicates == 3 && !repeatFile.canConfirm)
        #expect(plan.proposedOpeningBalance == byn(10_000))
        repeatFile.setOpeningBalanceFromStatement(true)
        await repeatFile.confirm()
        #expect(repeatFile.phase == .done(imported: 0))
        #expect(try await balance(in: database) == byn(11_232))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 3 && saved.allSatisfy { $0.importBatchID == source.id })
        var stream = accounts.observeAccounts().makeAsyncIterator()
        let current = try await stream.next()
        #expect(current?.first?.id == card.id && current?.first?.bankID == nil)
    }

    @Test("У ручного счёта совпадения строк без исходной партии того же банка недостаточно",
          arguments: ["bank", "file", "missing", "mixed"])
    func unverifiedManualAccount(change: String) async throws {
        let card = try await importOnManualAccount()
        var parser = completeStatement
        if change == "bank" {
            parser.bank = BankInfo(id: "other.bank", name: "Другой банк", country: "BY")
        } else if change == "mixed" || change == "missing" {
            var payment = try #require(try await transactions.transactions(TransactionQuery()).first)
            payment.importBatchID = change == "mixed" ? UUID() : nil
            try await transactions.save([payment])
        }
        let contents = change == "file" ? "Другой файл" : "Синтетическая выписка"
        let model = try await previewOnCard(parser, contents: contents)
        await model.setTarget(.existing(card.id))
        #expect(model.plan?.duplicates == 3 && model.plan?.proposedOpeningBalance == nil)
        model.setOpeningBalanceFromStatement(true)
        await model.confirm()
        #expect(!model.canConfirm && model.phase == .preview)
        #expect(try await history(in: database).count == 1)
        #expect(try await balance(in: database) == byn(1_232))
    }

    @Test("Вторая партия того же файла на другом счёте отменяет согласие даже при неизменных строках")
    func ambiguousManualSource() async throws {
        let card = try await importOnManualAccount()
        let model = try await previewOnCard(completeStatement)
        await model.setTarget(.existing(card.id))
        let source = try #require(model.alreadyImported)
        model.setOpeningBalanceFromStatement(true)
        try #require(model.canConfirm)

        // Последняя партия по хешу остаётся той же. Меняется только однозначность источника.
        let other = Account(name: "Другой счёт", kind: .card, currency: .byn)
        let batch = ImportBatch(id: UUID(), accountID: other.id, bankName: source.bankName, fileName: "Ещё.csv",
                                fileHash: source.fileHash, period: source.period,
                                importedAt: source.importedAt.addingTimeInterval(-60), transactionCount: 1)
        let row = FinanceTransaction(accountID: other.id, bookedAt: Self.day, amount: byn(2_000),
                                     merchantRaw: "Зачисление", source: .imported, importBatchID: batch.id)
        let imports = GRDBImportRepository(database: database)
        try await imports.commitImport(batch: batch, accounts: [other], transactions: [row], links: [])
        await model.confirm()
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(try await history(in: database).count == 2)

        let url = try file("Повтор.csv", "Синтетическая выписка")
        await model.open(url)
        await model.setTarget(.existing(card.id))
        #expect(model.alreadyImported == source && model.plan?.proposedOpeningBalance == nil)
        try await imports.rollback(batch.id)
        await model.open(url)
        await model.setTarget(.existing(card.id))
        #expect(model.plan?.onlyOpeningBalance == true && !model.canConfirm)
    }

    @Test("Границы остатков проверяются до подтверждения и при восстановлении копии",
          arguments: [(.min, 1), (.min + 1, -1), (.min + 1, 1), (.max - 1, 1)] as [(Int64, Int64)])
    func minimumOpeningCorrection(opening: Int64, amount: Int64) async throws {
        let row = ParsedRow(bookedAt: Self.day, amount: byn(amount), description: "Операция")
        var parser = FakeParser(rows: [row], period: DateInterval(start: Self.day, duration: 1))
        let first = makeModel(parser)
        await first.open(try file("Повтор.csv", "Синтетическая выписка"))
        await first.confirm()
        try #require(first.phase == .done(imported: 1))
        let closing = opening + amount
        parser.openingBalance = byn(opening)
        parser.closingBalance = byn(closing)
        let model = try await previewOnCard(parser)
        let allowed = opening != .min && closing != .min
        #expect(model.plan?.duplicates == 1)
        #expect(model.plan?.proposedOpeningBalance == (allowed ? byn(opening) : nil))
        model.setOpeningBalanceFromStatement(true)
        #expect(model.canConfirm == allowed)
        await model.confirm()
        #expect(try await balance(in: database) == byn(allowed ? closing : amount))
        #expect(try await history(in: database).count == (allowed ? 2 : 1))
        let file = folder.appendingPathComponent("Остаток.sqlite")
        try await GRDBBackupService(database: database).exportBackup(to: file)
        let restored = try AppDatabase.inMemory()
        try await GRDBBackupService(database: restored).restoreBackup(from: file)
        #expect(try await balance(in: restored) == byn(allowed ? closing : amount))
    }

    @Test("При повторе точность более поздней операции определяет допустимость нового остатка",
          arguments: [(3, Int64(10)), (0, 1)])
    func repeatWithMixedPrecision(digits: Int, units: Int64) async throws {
        let row = ParsedRow(bookedAt: Self.day, amount: byn(1), description: "В выписке")
        var parser = FakeParser(rows: [row], period: DateInterval(start: Self.day, duration: 1))
        let first = makeModel(parser)
        await first.open(try file("Повтор.csv", "Синтетическая выписка"))
        await first.confirm()
        try #require(first.phase == .done(imported: 1))
        let card = try #require(first.plan?.account)
        let later = FinanceTransaction(
            accountID: card.id, bookedAt: Self.day.addingTimeInterval(86_400),
            amount: Money(minorUnits: units, currency: Currency(code: "BYN", minorUnitDigits: digits)),
            merchantRaw: "Позже", source: .manual
        )
        try await transactions.save([later])
        parser.openingBalance = byn(Int64.max - 2)
        parser.closingBalance = byn(Int64.max - 1)
        let model = try await previewOnCard(parser)
        model.setOpeningBalanceFromStatement(true)
        try #require(model.canConfirm)
        let before = try await history(in: database)
        await model.confirm()
        // В остатке есть место для одной копейки, но не для целого рубля.
        if digits == 3 {
            #expect(model.phase == .done(imported: 0))
            #expect(try await balance(in: database) == byn(.max))
            let correction = try #require(model.plan?.batchID)
            try await GRDBImportRepository(database: database).rollback(correction)
            #expect(try await balance(in: database) == byn(2))
        } else {
            #expect(model.phase == .failed(ImportModel.message(for: MoneyError.outOfRange, during: .commit)))
            #expect(try await balance(in: database) == byn(101))
        }
        #expect(try await history(in: database) == before)
        #expect(try await transactions.transactions(TransactionQuery()).count == 2)
    }

    @Test("Исправление учитывает операции после выписки и отклоняет недопустимый текущий остаток",
          arguments: [1, -1, -2] as [Int64])
    func correctionBeyondStatement(later: Int64) async throws {
        let amount: Int64 = later > 0 ? 1 : -1
        let closing = later > 0 ? Int64.max : -Int64.max
        let row = ParsedRow(bookedAt: Self.day, amount: byn(amount), description: "В выписке")
        var parser = FakeParser(rows: [row], period: DateInterval(start: Self.day, duration: 1))
        let first = makeModel(parser)
        await first.open(try file("Повтор.csv", "Синтетическая выписка"))
        await first.confirm()
        try #require(first.phase == .done(imported: 1))
        let card = try #require(first.plan?.account)
        let outside = FinanceTransaction(accountID: card.id, bookedAt: Self.day.addingTimeInterval(90 * 86_400),
                                         amount: byn(later), merchantRaw: "Позже", source: .manual)
        if later != -2 { try await transactions.save([outside]) }
        parser.openingBalance = byn(closing - amount)
        parser.closingBalance = byn(closing)
        let model = try await previewOnCard(parser)
        model.setOpeningBalanceFromStatement(true)
        try #require(model.canConfirm)
        // Проверка в транзакции должна заметить и операцию, внесённую уже после согласия.
        if later == -2 { try await transactions.save([outside]) }
        let before = try await transactions.transactions(TransactionQuery())
        let batches = try await history(in: database)
        await model.confirm()
        #expect(try await transactions.transactions(TransactionQuery()) == before)
        #expect(try await history(in: database) == batches)
        try #require(model.phase == .failed(ImportModel.message(for: MoneyError.outOfRange, during: .commit)))
        #expect(try await balance(in: database) == byn(amount + later))
    }

    @Test("Архивный холд при сверке страниц не мешает точному повтору и не заменяет живую операцию")
    func openingWithArchivedHold() async throws {
        var file = completeStatement
        var hold = file.rows[0]
        hold.isPending = true
        let pending = makeModel(FakeParser(rows: [hold]))
        await pending.open(try self.file("Холд.csv", "Старая выписка с холдом"))
        await pending.confirm()
        try #require(pending.phase == .done(imported: 1))

        var old = file
        old.openingBalance = nil
        old.closingBalance = nil
        let original = try await previewOnCard(old)
        try #require(original.plan?.replacedHolds.count == 1)
        await original.confirm()
        try #require(original.phase == .done(imported: 3))
        var query = TransactionQuery()
        query.includeSupersededHolds = true
        let history = try await transactions.transactions(query)
        let archived = try #require(history.first { $0.deletedAt != nil })
        #expect(archived.isPending && archived.supersededByBatchID == original.plan?.batchID)
        let active = try await transactions.transactions(TransactionQuery())
        try #require(active.count == 3)

        // При переносе из предыдущей разметки модель запрашивает также архив.
        file.rows[0].previousPageDescription = "Зачисление TEST"
        file.rows[1].previousPageDescription = "TEST Кофе"
        file.rows[0].previousPageBreaks = [1]
        file.rows[1].previousPageBreaks = [1]
        let model = try await previewOnCard(file)
        try #require(model.plan?.snapshot.openingBalanceRows == Set(active))
        #expect(!model.canConfirm && model.plan?.supersededHolds.isEmpty == true)
        model.setOpeningBalanceFromStatement(true)
        await model.confirm()
        try #require(model.phase == .done(imported: 0))
        #expect(try await balance(in: database) == byn(11_232))
        #expect(try await transactions.transactions(query) == history)

        let correction = try #require(model.plan?.batchID)
        try await GRDBImportRepository(database: database).rollback(correction)
        let posted = try #require(active.first { $0.amount == hold.amount })
        try await transactions.delete(posted.id)
        let missing = try await previewOnCard(file)
        #expect(missing.plan?.duplicates == 3 && missing.plan?.proposedOpeningBalance == nil)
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
