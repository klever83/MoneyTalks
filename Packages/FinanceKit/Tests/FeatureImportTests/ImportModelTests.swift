import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Observation
import Persistence
import StatementImport
import Synchronization
import Testing

/// Парсер-заглушка: содержимое файла не читает и отдаёт заданные строки.
struct FakeParser: StatementParser {
    var id: ParserID = "test.bank"
    var bank = BankInfo(id: "test.bank", name: "Тестбанк", country: "BY")
    var formats: Set<StatementFormat> = [.csv]
    var score = 1.0
    var openingBalance: Money?
    /// Конечный остаток задаётся независимо для проверки расхождений в синтетической выписке.
    var closingBalance: Money?
    var rows: [ParsedRow]
    var period: DateInterval? = nil
    /// Заданные тестом предупреждения, в том числе для выписки без распознанных операций.
    var warnings: [ParseWarning] = []
    /// Позволяет менять формат, валюту и окончание независимо от операций.
    var hint = AccountHint(maskedNumber: "1234", currency: .byn)

    func confidence(for document: StatementDocument) -> Double { score }

    func parse(_ document: StatementDocument) throws(ParseError) -> ParsedStatement {
        ParsedStatement(
            accountHint: hint, period: period,
            openingBalance: openingBalance, closingBalance: closingBalance, rows: rows, warnings: warnings
        )
    }
}

@MainActor
@Suite("Импорт: view model")
final class ImportModelTests {
    let database: AppDatabase
    let accounts: GRDBAccountRepository
    let transactions: GRDBTransactionRepository
    let folder: URL
    static let day = Date(timeIntervalSince1970: 1_790_000_000)
    static let rows = [
        ParsedRow(bookedAt: day, amount: Money(minorUnits: -1_250, currency: .byn), description: "EVROOPT MINSK"),
        ParsedRow(bookedAt: day.addingTimeInterval(3_600), amount: Money(minorUnits: -300, currency: .byn), description: "KOFEYNYA"),
    ]

    init() throws {
        database = try AppDatabase.inMemory()
        accounts = GRDBAccountRepository(database: database)
        transactions = GRDBTransactionRepository(database: database)
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ImportModelTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    /// В тестах чередования задач можно задержать категоризацию или запись партии.
    func makeModel(
        _ parser: FakeParser = FakeParser(rows: rows), categorizer: (any TransactionCategorizer)? = nil,
        imports: (any ImportRepository)? = nil
    ) -> ImportModel {
        ImportModel(
            registry: ParserRegistry(parsers: [parser]),
            accounts: accounts,
            transactions: transactions,
            imports: imports ?? GRDBImportRepository(database: database),
            categories: GRDBCategoryRepository(database: database),
            categorizer: categorizer ?? RuleBasedTransactionCategorizer(repository: GRDBCategoryRuleRepository(database: database))
        )
    }

    func file(_ name: String = "statement.csv", _ text: String = "Дата;Сумма\n01.10.2026;-12,50\n") throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    /// Ждёт, пока поток `observe*` доставит нужное состояние.
    func waitUntil(_ condition: () -> Bool) async throws {
        var attempts = 0
        while !condition(), attempts < 500 {
            try await Task.sleep(for: .milliseconds(10))
            attempts += 1
        }
        #expect(condition())
    }

    @Test("Файл → превью → сохранение; тот же файл повторно: предупреждение и только дубли")
    func importAndReimport() async throws {
        let model = makeModel()
        let observing = Task { await model.observeAccounts() }
        let observingBatches = Task { await model.observeBatches() }
        defer { observing.cancel(); observingBatches.cancel() }
        let url = try file()

        await model.open(url)
        #expect(model.phase == .preview)
        #expect(model.target == .new)
        #expect(model.alreadyImported == nil)
        #expect(model.plan?.newTransactions.count == 2)

        await model.confirm()
        #expect(model.phase == .done(imported: 2))
        try await waitUntil { model.batches.count == 1 && model.accounts.count == 1 }
        #expect(try await transactions.transactions(TransactionQuery()).count == 2)

        await model.open(url)
        #expect(model.phase == .preview)
        #expect(model.alreadyImported?.id == model.batches.first?.id)
        #expect(model.target == .existing(try #require(model.accounts.first).id))
        #expect(model.plan?.newTransactions.isEmpty == true)
        #expect(model.plan?.duplicates == 2)
    }

    @Test("Начатое восстановление исключает подтверждение открытой выписки и ложный успех")
    func restoreDuringPreview() async throws {
        let backup = folder.appendingPathComponent("empty.sqlite")
        try await GRDBBackupService(database: AppDatabase.inMemory()).exportBackup(to: backup)
        let model = makeModel()
        let service = GRDBBackupService(database: database)
        let url = try file()
        await model.open(url)
        try #require(model.canConfirm && model.target == .new)
        // Нажатие уже поставлено в очередь, обработчик ещё не запущен.
        let confirmation = Task { await model.confirm() }
        try #require(service.session.beginRestore())
        #expect(!model.canConfirm)
        await confirmation.value
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
        try await service.restoreBackup(from: backup)
        service.session.endRestore(replaced: true)
        #expect(model.phase != .done(imported: 2))
        #expect(!model.canConfirm)
        await model.confirm()
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }

    @Test("Отмена проверки возвращает право подтвердить ту же партию без повторного открытия")
    func resumePreviewAfterCancellation() async throws {
        let model = makeModel()
        await model.open(try file())
        let batch = try #require(model.plan?.batchID)
        let service = GRDBBackupService(database: database)
        try #require(service.session.beginRestore())
        await model.confirm()
        #expect(!model.canConfirm && model.phase == .preview)
        service.session.endRestore(replaced: false)
        try #require(model.canConfirm && model.plan?.batchID == batch)
        await model.confirm()
        #expect(model.phase == .done(imported: 2))
        #expect(try await transactions.transactions(TransactionQuery()).count == 2)
    }

    /// Позволяет запросить восстановление, пока подтверждение ожидает ответа репозитория.
    private struct PausedImport: ImportRepository {
        let base: GRDBImportRepository
        let release: AsyncStream<Void>
        var session: DatabaseSession { base.session }

        func commitImport(
            batch: ImportBatch?, accounts: [Account], transactions: [FinanceTransaction],
            links: [TransferLink], supersededHolds: [FinanceTransaction.ID], snapshot: ImportSnapshot?
        ) async throws {
            for await _ in release { break }
            try await base.commitImport(
                batch: batch, accounts: accounts, transactions: transactions, links: links,
                supersededHolds: supersededHolds, snapshot: snapshot
            )
        }

        func observeBatches() -> AsyncThrowingStream<[ImportBatch], any Error> { base.observeBatches() }
        func fileSnapshot(fileHash: String) async throws -> ImportFileSnapshot {
            try await base.fileSnapshot(fileHash: fileHash)
        }
        func accountSelection(for key: ImportAccountKey) async throws -> ImportAccountSelection {
            try await base.accountSelection(for: key)
        }
        func forgetAccountHint(_ selection: ImportAccountSelection) async throws {
            try await base.forgetAccountHint(selection)
        }
        func rollback(_ id: UUID) async throws -> [FinanceTransaction] { try await base.rollback(id) }
    }

    @Test("Пока подтверждение ожидает репозиторий, замена базы не начинается")
    func restoreDuringConfirmation() async throws {
        let (release, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        let imports = PausedImport(base: GRDBImportRepository(database: database), release: release)
        let model = makeModel(imports: imports)
        await model.open(try file())
        try #require(model.canConfirm)
        let confirmation = Task { await model.confirm() }
        try await waitUntil { model.phase == .working }
        let service = GRDBBackupService(database: database)
        #expect(!service.session.beginRestore())
        resume.finish()
        await confirmation.value
        #expect(model.phase == .done(imported: 2) && service.session.canRestore)
        #expect(try await transactions.transactions(TransactionQuery()).count == 2)
    }

    @Test("После отмены восстановления проведение сохраняет снимок холда, повтор со стыком листов видит снятый холд")
    func pageBreakAfterCancelledRestore() async throws {
        var credit = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: 1234, currency: .byn), description: "EAST")
        var payment = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: -3510, currency: .byn),
                                description: "SHOP SOUTH", mcc: 5411, isPending: true)
        let old = makeModel(FakeParser(rows: [credit, payment]))
        await old.open(try file("old.csv", "A"))
        await old.confirm()
        try #require(old.phase == .done(imported: 2))
        let hold = try #require(try await transactions.transactions(TransactionQuery()).first(where: \.isPending))

        // В новом разборе слово SHOP относится к соседней строке, время проведения сдвинуто.
        credit.previousPageBreaks = [1]
        credit.previousPageDescription = credit.description
        credit.description = "EAST SHOP"
        payment.previousPageBreaks = [1]
        payment.previousPageDescription = payment.description
        payment.previousPageDate = payment.bookedAt
        payment.description = "SOUTH"
        payment.bookedAt.addTimeInterval(60)
        payment.isPending = false
        let post = makeModel(FakeParser(rows: [credit, payment]))
        let observing = Task { await post.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { post.accounts.count == 1 }
        await post.open(try file("posted.csv", "B"))
        try #require(post.plan?.snapshot.supersededHolds == [hold])
        try #require(database.session.beginRestore())
        await post.confirm()
        #expect(post.phase == .preview && !post.canConfirm)
        database.session.endRestore(replaced: false)
        await post.confirm()
        try #require(post.phase == .done(imported: 1))
        let visible = try await transactions.transactions(TransactionQuery())
        #expect(visible.count == 2 && !visible.contains(where: \.isPending))

        // Без прежней даты совпадение подтверждает только связь снятого холда с партией.
        payment.previousPageDate = nil
        let repeated = makeModel(FakeParser(rows: [credit, payment]))
        let observingAgain = Task { await repeated.observeAccounts() }
        defer { observingAgain.cancel() }
        try await waitUntil { repeated.accounts.count == 1 }
        await repeated.open(try file("repeat.csv", "C"))
        let plan = try #require(repeated.plan)
        #expect(plan.duplicates == 2 && !plan.hasChanges && plan.statement.warnings.isEmpty)
        #expect(plan.snapshot.supersededHolds.isEmpty && !repeated.canConfirm)
    }

    @Test("Удаление, смена валюты и изменение остатка после превью отменяют весь импорт",
          arguments: ["delete", "currency", "balance", "restore"])
    func changedTarget(change: String) async throws {
        let model = makeModel()
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        var card = Account(name: "Карта", kind: .card, currency: .byn, bankID: "test.bank", maskedNumber: "1234")
        try await accounts.save(card)
        try await waitUntil { model.accounts.count == 1 }
        await model.open(try file())
        #expect(model.target == .existing(card.id))
        switch change {
        case "delete":
            try await accounts.delete(card.id)
        case "currency":
            card.currency = .usd
            card.openingBalance = .zero(.usd)
            try await accounts.save(card)
        case "restore":
            let backup = folder.appendingPathComponent("empty.sqlite")
            try await GRDBBackupService(database: AppDatabase.inMemory()).exportBackup(to: backup)
            try await GRDBBackupService(database: database).restoreBackup(from: backup)
        default:
            card.openingBalance = Money(minorUnits: 777, currency: .byn)
            try await accounts.save(card)
        }
        await model.confirm()
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(model.plan == nil)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
        let batches = GRDBImportRepository(database: database).observeBatches()
        for try await items in batches {
            #expect(items.isEmpty)
            break
        }
        if change == "delete" {
            #expect(try await accounts.deletedAccountIDs().contains(card.id))
        }
    }

    @Test("Пересчёт ранней выписки защищает исправленный остаток и разрешает выбор другого счёта", arguments: [false, true])
    func replanAfterBalanceCorrection(switchAccount: Bool) async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn, bankID: "test.bank", maskedNumber: "1234")
        let other = Account(name: "Другая карта", kind: .card, currency: .byn, bankID: "test.bank", maskedNumber: "5678")
        try await accounts.save(card)
        try await accounts.save(other)
        let later = FinanceTransaction(
            accountID: card.id, bookedAt: Self.day.addingTimeInterval(86_400), amount: Self.rows[1].amount,
            merchantRaw: Self.rows[1].description, source: .manual
        )
        try await transactions.save([later])
        let opening = Money(minorUnits: 10_000, currency: .byn)
        let model = makeModel(FakeParser(openingBalance: opening, rows: [Self.rows[0]]))
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { model.accounts.count == 2 }
        await model.open(try file())
        try #require(model.target == .existing(card.id))
        try #require(model.plan?.updatesOpeningBalance == true)

        let corrected = try card.withCurrentBalance(Money(minorUnits: 7_777, currency: .byn), current: later.amount)
        try await accounts.save(corrected)
        try await waitUntil {
            model.accounts.contains { $0.id == card.id && $0.openingBalance == corrected.openingBalance }
        }
        if switchAccount {
            await model.setTarget(.existing(other.id))
            try #require(model.plan?.snapshot.account?.id == other.id)
        }

        let categories = Task { await model.observePreviewCategories() }
        defer { categories.cancel() }
        var hidden = try #require(model.categories.all.first { $0.systemKey == "taxi" })
        hidden.isHidden = true
        try await GRDBCategoryRepository(database: database).save(hidden)
        try await waitUntil {
            model.phase != .preview || model.categories.all.contains { $0.id == hidden.id && $0.isHidden }
        }
        if !switchAccount {
            #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
            #expect(model.plan == nil && !model.isPlanning)
        }
        await model.confirm()
        if switchAccount {
            #expect(model.phase == .done(imported: 1))
        }
        for try await saved in accounts.observeAccounts() {
            #expect(saved.first { $0.id == card.id }?.openingBalance == corrected.openingBalance)
            #expect(saved.first { $0.id == other.id }?.openingBalance == (switchAccount ? opening : other.openingBalance))
            break
        }
        let saved = try await transactions.transactions(TransactionQuery(accountID: card.id))
        #expect(saved.map(\.id) == [later.id])
    }

    @Test("Два превью одной выписки не создают дубли или вторую партию", arguments: [true, false])
    func overlappingPreviews(existing: Bool) async throws {
        let first = makeModel()
        let second = makeModel()
        let a = Task { await first.observeAccounts() }
        let b = Task { await second.observeAccounts() }
        defer { a.cancel(); b.cancel() }
        if existing {
            let card = Account(name: "Карта", kind: .card, currency: .byn, bankID: "test.bank", maskedNumber: "1234")
            try await accounts.save(card)
            try await waitUntil { first.accounts.count == 1 && second.accounts.count == 1 }
        }
        let url = try file()
        await first.open(url)
        await second.open(url)
        await first.confirm()
        #expect(first.phase == .done(imported: 2))
        await second.confirm()
        #expect(second.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(second.plan == nil)
        #expect(try await transactions.transactions(TransactionQuery()).count == 2)
        for try await items in GRDBImportRepository(database: database).observeBatches() {
            #expect(items.count == 1)
            break
        }
    }

    @Test("Изменение связи не отменяет проверку валюты и появления второго счёта", arguments: [true, false])
    func toggleAfterAccountChange(existing: Bool) async throws {
        var card = Account(name: "Карта", kind: .card, currency: .byn, bankID: "test.bank", maskedNumber: "1234")
        let cash = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: -500, currency: .byn), description: "ATM BLR MINSK 1")
        let model = makeModel(FakeParser(rows: [cash]))
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        if existing {
            try await accounts.save(card)
            try await waitUntil { model.accounts.count == 1 }
        }
        await model.open(try file())
        let link = try #require(model.plan?.links.first)
        if existing {
            card.currency = .usd
            card.openingBalance = .zero(.usd)
        }
        try await accounts.save(card)
        let currency = card.currency
        try await waitUntil { model.accounts.first?.currency == currency }
        await model.setIncluded(false, link: link)
        await model.confirm()
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(model.plan == nil)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }

    @Test("Изменение заметки холда после превью не теряется")
    func holdEditedAfterPreview() async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn, bankID: "test.bank", maskedNumber: "1234")
        try await accounts.save(card)
        let model = makeModel()
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { model.accounts.count == 1 }
        var hold = FinanceTransaction(accountID: card.id, bookedAt: Self.day, amount: Self.rows[0].amount,
                                      merchantRaw: Self.rows[0].description, source: .imported, isPending: true)
        try await transactions.save([hold])
        await model.open(try file())
        #expect(model.plan?.supersededHolds == [hold.id])
        hold.note = "Дополнение"
        try await transactions.save([hold])
        await model.confirm()
        #expect(model.plan == nil)
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(try await transactions.transactions(TransactionQuery()).map(\.note) == ["Дополнение"])
    }

    @Test("Счёт, ставший наличным, не выбирается автоматически по маске карты")
    func cashDoesNotMatchCard() async throws {
        let cash = Account(name: "Наличные", kind: .cash, currency: .byn, bankID: "test.bank", maskedNumber: "1234")
        try await accounts.save(cash)
        let model = makeModel()
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { model.accounts.count == 1 }
        await model.open(try file())
        #expect(model.phase == .preview)
        #expect(model.target == .new)
        await model.confirm()
        #expect(model.phase == .done(imported: 2))
    }

    @Test("Откат: счёт удаляется вместе с импортом, только если в нём нет других операций")
    func rollback() async throws {
        let model = makeModel()
        let observing = Task { await model.observeAccounts() }
        let observingBatches = Task { await model.observeBatches() }
        defer { observing.cancel(); observingBatches.cancel() }

        await model.open(try file())
        await model.confirm()
        try await waitUntil { model.batches.count == 1 && model.accounts.count == 1 }
        let batch = try #require(model.batches.first)
        #expect(batch.createdAccount)
        #expect(await model.canDeleteAccount(with: batch))

        // Операция, добавленная вручную, удалилась бы вместе со счётом.
        try await transactions.save([
            FinanceTransaction(
                accountID: batch.accountID, bookedAt: Self.day,
                amount: Money(minorUnits: -100, currency: .byn), merchantRaw: "Вручную", source: .manual
            ),
        ])
        #expect(await !model.canDeleteAccount(with: batch))

        await model.rollback(batch)
        #expect(model.errorMessage == nil)
        try await waitUntil { model.batches.isEmpty }
        let left = try await transactions.transactions(TransactionQuery())
        #expect(left.map(\.merchantRaw) == ["Вручную"])
        #expect(model.accounts.count == 1)
    }

    @Test("Откат с удалением счёта, созданного импортом")
    func rollbackDeletingAccount() async throws {
        let model = makeModel()
        let observing = Task { await model.observeAccounts() }
        let observingBatches = Task { await model.observeBatches() }
        defer { observing.cancel(); observingBatches.cancel() }

        await model.open(try file())
        await model.confirm()
        try await waitUntil { model.batches.count == 1 && model.accounts.count == 1 }
        let batch = try #require(model.batches.first)

        await model.rollback(batch, deleteAccount: true)
        #expect(model.errorMessage == nil)
        try await waitUntil { model.batches.isEmpty && model.accounts.isEmpty }
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }

    @Test("Банк не узнан: выбор вручную, затем превью")
    func chooseBank() async throws {
        let model = makeModel(FakeParser(score: 0.1, rows: Self.rows))
        await model.open(try file())
        #expect(model.phase == .choosingBank)
        let option = try #require(model.bankOptions.first)
        #expect(option.name == "Тестбанк")

        await model.choose(option)
        #expect(model.phase == .preview)
        #expect(model.plan?.newTransactions.count == 2)
    }

    /// Имитируем выдачу копий iOS в каталоге конкретного теста.
    func makeInbox() throws -> StatementInbox {
        let docs = folder.appendingPathComponent("Documents")
        try FileManager.default.createDirectory(at: docs.appendingPathComponent("Inbox"), withIntermediateDirectories: true)
        return StatementInbox(documents: docs, temporary: folder, pendingRoot: folder.appendingPathComponent("Pending"))
    }

    @Test("A → B → A по одному пути Inbox показывает каждый запрос один раз, с отменой и записью B",
          arguments: [false, true])
    func replacedInboxFile(confirm: Bool) async throws {
        let inbox = try makeInbox()
        let model = makeModel()
        let path = "Documents/Inbox/bank.csv"
        let first = inbox.reserve(try file(path, "A"))
        await model.open(first, source: .openIn, inbox: inbox)
        try #require(model.phase == .preview)
        let firstResult = try #require(model.resultID)
        model.didPresent(firstResult, visible: true)
        #expect(inbox.pending().isEmpty)
        let batch = try #require(model.plan?.batchID)
        let second = inbox.reserve(try file(path, "B"))
        let third = inbox.reserve(try file(path, "A"))
        await model.open(second, source: .openIn, inbox: inbox) {
            Issue.record("Пока видно первое превью, снимать следующий запрос нельзя")
            return false
        }
        #expect(model.plan?.batchID == batch)
        #expect(inbox.pending() == [second, third])
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(path).path))

        model.reset()
        await model.open(second, source: .openIn, inbox: inbox)
        try #require(model.phase == .preview && model.fileName == "bank.csv")
        model.didPresent(firstResult, visible: true)
        #expect(inbox.pending() == [second, third])
        model.didPresent(try #require(model.resultID), visible: true)
        #expect(inbox.pending() == [third])
        if confirm { await model.confirm() }
        let imports = GRDBImportRepository(database: database)
        let saved = try await imports.batch(fileHash: ImportModel.fileHash(Data("B".utf8)))
        #expect((saved != nil) == confirm)
        #expect(try await imports.batch(fileHash: ImportModel.fileHash(Data("A".utf8))) == nil)

        model.reset()
        await model.open(third, source: .openIn, inbox: inbox)
        #expect(model.phase == .preview && model.alreadyImported == nil)
        model.reset()
        #expect(inbox.pending().isEmpty)
        guard confirm else {
            #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
            return
        }
        let repeated = inbox.reserve(try file(path, "B"))
        await model.open(repeated, source: .openIn, inbox: inbox)
        #expect(model.phase == .preview && model.alreadyImported?.id == saved?.id)
        model.didPresent(try #require(model.resultID), visible: true)
        #expect(inbox.pending().isEmpty)
    }

    @Test("Блокировка или отмена перед чтением оставляет файл в очереди. Ошибка не мешает новой выписке")
    func blockedOrFailedRead() async throws {
        let model = makeModel()
        let inbox = try makeInbox()
        let path = folder.appendingPathComponent("statement.csv")
        let copy = inbox.reserve(try file("Documents/Inbox/bank.csv"))
        await model.open(path, source: .picker) { false }
        #expect(model.phase == .idle)
        await model.open(copy, source: .openIn, inbox: inbox) { false }
        #expect(model.phase == .idle && inbox.pending() == [copy])
        let cancelled = Task {
            await model.open(copy, source: .openIn, inbox: inbox) {
                Issue.record("Отменённая задача не должна забирать запрос")
                return true
            }
        }
        cancelled.cancel()
        await cancelled.value
        #expect(model.phase == .idle && inbox.pending() == [copy])
        await model.open(copy, source: .openIn, inbox: inbox)
        #expect(model.phase == .preview && inbox.pending() == [copy])
        model.reset()
        #expect(inbox.pending().isEmpty)
        await model.open(path, source: .openIn)
        guard case .failed = model.phase else {
            Issue.record("Ожидалась ошибка чтения отсутствующего файла")
            return
        }
        let replacement = try file()
        try #require(replacement == path)
        await model.open(replacement, source: .openIn) {
            Issue.record("Ошибка предыдущего чтения должна оставаться видимой")
            return false
        }
        model.reset()
        await model.open(replacement, source: .openIn)
        #expect(model.phase == .preview && model.canConfirm)
        model.reset()
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }

    @Test("Уход во время расчёта сохраняет запрос до показа, включая отмену фоновой задачи",
          arguments: [false, true])
    func unseenIncomingResult(cancelTask: Bool) async throws {
        let gate = PausedCategorizer()
        gate.pause = true
        let model = makeModel(categorizer: gate)
        let inbox = try makeInbox()
        let copy = inbox.reserve(try file("Documents/Inbox/bank.csv"))
        var visible = true
        var consumed = 0
        let opening = Task {
            await model.open(copy, source: .openIn, inbox: inbox, canRead: { visible }) { consumed += 1 }
        }
        defer { gate.resume() }
        try await waitUntil { !gate.waiting.isEmpty }
        #expect(model.resultID == nil)
        model.filePickerSucceeded()
        #expect(model.isPlanning && consumed == 0)
        visible = false
        if cancelTask { opening.cancel() }
        gate.resume()
        await opening.value
        if cancelTask {
            try #require(model.phase == .idle && consumed == 0 && inbox.pending() == [copy])
            gate.pause = false
            visible = true
            await model.open(copy, source: .openIn, inbox: inbox, canRead: { visible }) { consumed += 1 }
            visible = false
        }
        let result = try #require(model.resultID)
        model.filePickerSucceeded()
        model.didPresent(result, visible: visible)
        #expect(model.phase == .preview && consumed == 0)
        #expect(try makeInbox().pending() == [copy])
        visible = true
        model.didPresent(result, visible: visible)
        model.didPresent(result, visible: visible)
        #expect(consumed == 1 && inbox.pending().isEmpty)
    }

    @Test("После отказа основного каталога удаляется только своя копия, новое имя в Inbox не затрагивается",
          arguments: [false, true])
    func failedReservation(cancel: Bool) async throws {
        let model = makeModel()
        var inbox = try makeInbox()
        let move = inbox.moveItem
        inbox.moveItem = { from, to in !to.contains("/Pending/") && move(from, to) }
        let path = "Documents/Inbox/bank.csv"
        let original = try file(path, "A")
        let copy = inbox.reserve(original)
        try #require(copy != original && inbox.pending() == [copy])
        #expect(copy.path.contains("/MoneyTalks-Incoming/"))
        let replacement = try file(path, "B")
        await model.open(copy, source: .openIn, inbox: inbox)
        try #require(model.phase == .preview)
        if cancel { model.reset() } else { model.didPresent(try #require(model.resultID), visible: true) }
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        #expect(try Data(contentsOf: replacement) == Data("B".utf8))
    }

    @MainActor @Observable final class ReadAccess {
        var unlocked = true
    }

    @Test("Отзыв доступа на главном потоке не ждёт медленную порцию и отбрасывает её результат",
          arguments: [false, true])
    func revokeDuringRead(fails: Bool) async throws {
        let model = makeModel()
        var inbox = try makeInbox()
        let copy = inbox.reserve(try file("Documents/Inbox/bank.csv"))
        let access = ReadAccess()
        let calls = Mutex(0)
        let timedOut = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        inbox.readChunk = { _ in
            let count = calls.withLock { $0 += 1; return $0 }
            guard count == 1 else { return nil }

            // Чтение само сообщает о входе в первую порцию. Главный поток
            // должен отозвать доступ ДО того, как чтение сможет вернуться.
            // Проверяем этот порядок без опроса и требований к скорости CI.
            DispatchQueue.main.async {
                access.unlocked = false
                release.signal()
            }
            // Защита от зависания теста, если отзыв снова начнёт ждать чтения.
            if release.wait(timeout: .now() + 60) == .timedOut {
                timedOut.withLock { $0 = true }
            }
            if fails { throw CocoaError(.fileReadUnknown) }
            return Data("A".utf8)
        }
        await model.open(copy, source: .openIn, inbox: inbox, canRead: { access.unlocked }) {
            Issue.record("Непоказанная выписка должна остаться в очереди")
        }
        #expect(!timedOut.withLock { $0 }, "Блокировка ждала окончания файлового ввода-вывода")
        #expect(!access.unlocked)
        #expect(calls.withLock { $0 } == 1)
        #expect(model.phase == .idle && model.plan == nil)
        #expect(inbox.pending() == [copy])
    }

    @Test("Блокировка после допуска к чтению сохраняет запрос до следующей разблокировки")
    func lockAtReadStart() async throws {
        let model = makeModel()
        let inbox = try makeInbox()
        let copy = inbox.reserve(try file("Documents/Inbox/bank.csv"))
        let access = ReadAccess()
        let initial = try #require(model.idleID)
        var attempts = 0
        var consumed = 0
        await model.open(copy, source: .openIn, inbox: inbox, canRead: {
            let allowed = access.unlocked
            attempts += 1
            // Последняя проверка вернула true, но до фонового чтения сцена уже заперта.
            if attempts == 2 { access.unlocked = false }
            return allowed
        }) { consumed += 1 }
        #expect(!access.unlocked && model.phase == .idle && model.idleID != initial)
        #expect(consumed == 0 && inbox.pending() == [copy])
        access.unlocked = true
        await model.open(copy, source: .openIn, inbox: inbox, canRead: { access.unlocked }) { consumed += 1 }
        model.didPresent(try #require(model.resultID), visible: access.unlocked)
        #expect(consumed == 1 && model.phase == .preview && inbox.pending().isEmpty)
    }

    @Test("Отказ unlink не возвращает отменённую выписку в очередь, очистка повторяется при запуске")
    func failedUnlink() async throws {
        var inbox = try makeInbox()
        let copy = inbox.reserve(try file("Documents/Inbox/bank.csv"))
        let next = inbox.reserve(try file("Documents/Inbox/bank.csv", "B"))
        let model = makeModel()
        inbox.removeFile = { _, _ in false }
        await model.open(copy, source: .openIn, inbox: inbox)
        model.reset()
        #expect(inbox.pending() == [next])
        let root = copy.deletingLastPathComponent().deletingLastPathComponent()
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 2)
        #expect(try makeInbox().pending() == [next])
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).count == 1)
        #expect(try Data(contentsOf: next) == Data("B".utf8))
    }

    @Test("Подмена ожидающей копии до чтения или удаления не даёт прав на новый файл",
          arguments: [false, true])
    func replacedReservation(beforeRead: Bool) async throws {
        let inbox = try makeInbox()
        let copy = inbox.reserve(try file("Documents/Inbox/bank.csv", "A"))
        let model = makeModel()
        if !beforeRead { await model.open(copy, source: .openIn, inbox: inbox) }
        try Data("B".utf8).write(to: copy, options: .atomic)
        #expect(inbox.pending().isEmpty)
        if beforeRead {
            await model.open(copy, source: .openIn, inbox: inbox)
            guard case .failed = model.phase else {
                Issue.record("Подменённая копия попала в предпросмотр")
                return
            }
        }
        model.reset()
        #expect(try Data(contentsOf: copy) == Data("B".utf8))
    }

    @Test("Подмена папки запроса ссылкой даже на тот же файл не позволяет открыть или удалить его")
    func linkedReservation() async throws {
        let inbox = try makeInbox()
        let copy = inbox.reserve(try file("Documents/Inbox/bank.csv", "A"))
        let parent = copy.deletingLastPathComponent()
        let outside = folder.appendingPathComponent("outside")
        let manager = FileManager.default
        try manager.moveItem(at: parent, to: outside)
        try manager.createSymbolicLink(at: parent, withDestinationURL: outside)
        #expect(inbox.pending().isEmpty)
        let model = makeModel()
        await model.open(copy, source: .openIn, inbox: inbox)
        guard case .failed = model.phase else {
            Issue.record("Чтение через подменённый каталог должно быть запрещено")
            return
        }
        model.reset()
        #expect(try Data(contentsOf: outside.appendingPathComponent("bank.csv")) == Data("A".utf8))
        #expect(try manager.destinationOfSymbolicLink(atPath: parent.path) == outside.path)
    }

    @Test("При отказе обоих каталогов нельзя прочитать или удалить другое поступление под тем же именем")
    func unavailableInboxDirectories() async throws {
        let inbox = try makeInbox()
        _ = try file("Pending")
        _ = try file("MoneyTalks-Incoming")
        let path = "Documents/Inbox/bank.csv"
        let original = try file(path, "A")
        let request = inbox.reserve(original)
        try #require(request == original)
        let replacement = try file(path, "B")
        let model = makeModel()
        await model.open(request, source: .openIn, inbox: inbox)
        guard case .failed = model.phase else {
            Issue.record("Нельзя доверять содержимому по общему имени Inbox")
            return
        }
        model.reset()
        #expect(try Data(contentsOf: replacement) == Data("B".utf8))
    }

    @Test("При ошибке чтения можно закрыть запрос, не удалив следующую одноимённую копию")
    func dismissFailedIncoming() async throws {
        let model = makeModel()
        let inbox = try makeInbox()
        let path = "Documents/Inbox/bank.xlsx"
        let first = inbox.reserve(try file(path, "A"))
        await model.open(first, source: .openIn, inbox: inbox)
        try #require(model.phase == .failed("Формат файла не поддерживается."))
        let second = inbox.reserve(try file(path, "B"))
        model.filePickerSucceeded()
        #expect(model.hasIncomingRequest && inbox.pending() == [first, second])
        model.reset()
        #expect(!model.hasIncomingRequest && inbox.pending() == [second])
        #expect(try Data(contentsOf: second) == Data("B".utf8))
    }

    @Test("После отмены расчёта тот же URL открывается заново, поздний результат не заменяет новое превью")
    func reopenIncomingFileDuringCancellation() async throws {
        let gate = PausedCategorizer()
        let model = makeModel(categorizer: gate)
        let inbox = try makeInbox()
        let path = "Documents/Inbox/bank.csv"
        let url = inbox.reserve(try file(path, "A"))
        gate.pause = true
        let first = Task { await model.open(url, source: .openIn, inbox: inbox) }
        defer { gate.resume() }
        try await waitUntil { gate.waiting.count == 1 }
        #expect(model.isPlanning && !model.canConfirm)
        let replacement = inbox.reserve(try file(path, "B"))
        #expect(inbox.pending() == [url, replacement])
        model.reset()
        #expect(model.phase == .idle && inbox.pending() == [replacement])

        gate.pause = false
        await model.open(replacement, source: .openIn, inbox: inbox)
        model.didPresent(try #require(model.resultID), visible: true)
        #expect(inbox.pending().isEmpty)
        let batch = try #require(model.plan?.batchID)
        gate.resume()
        await first.value
        #expect(gate.cancellations == [true])
        #expect(model.canConfirm && model.plan?.batchID == batch)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
        await model.confirm()
        #expect(model.phase == .done(imported: 2))
    }

    @Test("Только «Открыть в MoneyTalks» удаляет прочитанные копии в собственных Inbox")
    func inboxCopy() async throws {
        let model = makeModel()
        let inbox = StatementInbox(documents: folder.appendingPathComponent("Documents"),
                                   temporary: folder.appendingPathComponent("tmp"), bundleID: "test.app",
                                   pendingRoot: folder.appendingPathComponent("Pending"))
        for path in ["Documents/Inbox", "tmp/test.app-Inbox"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(path), withIntermediateDirectories: true)
            let url = try file(path + "/statement.csv")
            await model.open(url, source: .picker, inbox: inbox)
            #expect(model.phase == .preview)
            model.reset()
            #expect(FileManager.default.fileExists(atPath: url.path))
            let copy = inbox.reserve(url)
            await model.open(copy, source: .openIn, inbox: inbox)
            #expect(model.phase == .preview && inbox.pending() == [copy])
            model.didPresent(try #require(model.resultID), visible: true)
            #expect(!FileManager.default.fileExists(atPath: url.path) && inbox.pending().isEmpty)

            model.reset()
            let unsupported = try file(path + "/statement.xlsx")
            await model.open(inbox.reserve(unsupported), source: .openIn, inbox: inbox)
            model.reset()
            #expect(!FileManager.default.fileExists(atPath: unsupported.path) && inbox.pending().isEmpty)
        }
    }

    @Test("Если чтение не удалось, собственная копия остаётся для повторной попытки")
    func unreadableCopy() async throws {
        let manager = FileManager.default
        let inbox = try makeInbox()
        let url = inbox.reserve(try file("Documents/Inbox/statement.csv"))
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        // При запуске от root ограничение чтения может игнорироваться.
        guard !manager.isReadableFile(atPath: url.path) else { return }
        let model = makeModel()
        await model.open(url, source: .openIn, inbox: inbox)
        guard case .failed = model.phase else {
            Issue.record("Ожидалась ошибка чтения")
            return
        }
        #expect(manager.fileExists(atPath: url.path))
    }

    @Test("Внешние оригиналы сохраняются при выборе, отмене, Open In и ошибке")
    func externalFiles() async throws {
        let model = makeModel()
        let inbox = StatementInbox(documents: folder.appendingPathComponent("Documents"),
                                   temporary: folder.appendingPathComponent("tmp"), bundleID: "test.app",
                                   pendingRoot: folder.appendingPathComponent("Pending"))
        for path in ["other/Documents/Inbox", "Documents/Inbox/nested", "tmp/other-Inbox", "other/test.app-Inbox"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(path), withIntermediateDirectories: true)
            let url = try file(path + "/statement.csv")
            let original = try Data(contentsOf: url)
            #expect(inbox.reserve(url) == url && inbox.pending().isEmpty)
            await model.open(url)
            model.reset()
            await model.open(url, source: .openIn, inbox: inbox)
            #expect(model.phase == .preview)
            model.reset()
            #expect(try Data(contentsOf: url) == original)
            let unsupported = try file(path + "/statement.xlsx")
            await model.open(unsupported, source: .openIn, inbox: inbox)
            #expect(FileManager.default.fileExists(atPath: unsupported.path))
        }
    }

    @Test("Символические ссылки не позволяют удалить файл за пределами Inbox")
    func inboxLinks() async throws {
        let model = makeModel()
        let docs = folder.appendingPathComponent("Documents")
        let inbox = StatementInbox(documents: docs, temporary: folder, bundleID: "test.app",
                                   pendingRoot: folder.appendingPathComponent("Pending"))
        let manager = FileManager.default
        try manager.createDirectory(at: docs, withIntermediateDirectories: true)
        let outside = folder.appendingPathComponent("outside")
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        let original = try file("outside/statement.csv")
        let linkedFolder = docs.appendingPathComponent("Inbox")
        try manager.createSymbolicLink(at: linkedFolder, withDestinationURL: outside)
        let linkedPath = linkedFolder.appendingPathComponent("statement.csv")
        #expect(inbox.reserve(linkedPath) == linkedPath)
        await model.open(linkedPath, source: .openIn, inbox: inbox)
        #expect(manager.fileExists(atPath: original.path))
        let tmp = folder.appendingPathComponent("test.app-Inbox")
        try manager.createDirectory(at: tmp, withIntermediateDirectories: true)
        let linkedFile = tmp.appendingPathComponent("linked.csv")
        try manager.createSymbolicLink(at: linkedFile, withDestinationURL: original)
        #expect(inbox.reserve(linkedFile) == linkedFile && inbox.pending().isEmpty)
        model.reset()
        await model.open(linkedFile, source: .openIn, inbox: inbox)
        #expect(manager.fileExists(atPath: linkedFile.path))
        #expect(manager.fileExists(atPath: original.path))
    }

    @Test("Отмена без новых строк меняет остаток, откатывается и допускает повторный импорт")
    func cancelOnlyBatch() async throws {
        let payment = Self.rows[0]
        var pending = Self.rows[1]
        pending.isPending = true
        let first = makeModel(FakeParser(rows: [payment, pending]))
        await first.open(try file("first.csv"))
        let card = try #require(first.plan?.account.id)
        await first.confirm()
        func balance() async throws -> Int64? {
            for try await values in accounts.observeBalances() { return values[card]?.minorUnits }
            return nil
        }
        #expect(try await balance() == -1550)
        let period = DateInterval(start: Self.day, duration: 40 * 86_400)
        let model = makeModel(FakeParser(rows: [payment], period: period))
        let observer = Task { await model.observeAccounts() }
        defer { observer.cancel() }
        try await waitUntil { model.accounts.count == 1 }
        let url = try file("second.csv", "Следующая выписка")
        for attempt in 0...1 {
            await model.open(url)
            let plan = try #require(model.plan)
            #expect(plan.hasChanges && plan.newTransactions.isEmpty && plan.cancelledHolds.count == 1)
            await model.confirm()
            #expect(model.phase == .done(imported: 0))
            #expect(try await balance() == -1250)
            if attempt == 0 {
                let imports = GRDBImportRepository(database: database)
                try await imports.rollback(plan.batchID)
                #expect(try await balance() == -1550)
            }
        }
        await model.open(url)
        #expect(model.plan?.hasChanges == false)
    }

    @Test("Ошибки: неподдерживаемый файл и выписка без операций")
    func failures() async throws {
        let model = makeModel(FakeParser(rows: []))
        await model.open(try file("statement.xlsx"))
        #expect(model.phase == .failed("Формат файла не поддерживается."))

        await model.open(try file())
        #expect(model.phase == .failed("В выписке нет операций."))
    }
}
