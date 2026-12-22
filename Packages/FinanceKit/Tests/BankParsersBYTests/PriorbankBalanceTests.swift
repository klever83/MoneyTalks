import BankParsersBY
import Categorization
import Domain
@testable import FeatureImport
import Foundation
@testable import Persistence
import StatementImport
import Testing

@MainActor
@Suite("Приорбанк: начальный остаток по дате проведения")
final class PriorbankBalanceTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Prior-\(UUID())")
    private var contract: URL { folder.appendingPathComponent("Контракт.pdf") }
    private var account: URL { folder.appendingPathComponent("Счёт.pdf") }
    private var databaseURL: URL { folder.appendingPathComponent("База.sqlite") }

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Self.contractPDF().data().write(to: contract)
        try Self.accountPDF().data().write(to: account)
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Покупка до начала периода входит в обороты 10 октября. Время нужно для отпечатка.
    /// Итоги можно изменить независимо от строки, как при потере двух встречных проводок.
    private static func contractPDF(totals: String = "0.00 5.00 0.00 75.00") -> PDFFixture {
        var pdf = PDFFixture()
        pdf.text("Выписка по контракту Период выписки 10.10.2026 - 10.10.2026", x: 56, y: 76)
        pdf.text("Карта: ........4321", x: 56, y: 99)
        pdf.text("Валюта счета: BYN Начальный баланс: 80.00", x: 56, y: 157)
        pdf.text("Операции по ........4321", x: 56, y: 216)
        pdf.text("Дата транзакции", x: 64, y: 240)
        pdf.text("Обороты", x: 700, y: 240)
        pdf.text("08.10.2026 14:00:00", x: 56, y: 264)
        pdf.text("Retail BLR MINSK TEST SHOP", x: 154, y: 264)
        pdf.text("-5.00", x: 487, y: 264, .right)
        pdf.text("BYN", x: 515, y: 264)
        pdf.text("10.10.2026", x: 572, y: 264)
        pdf.text("0.00", x: 653, y: 264, .right)
        pdf.text("-5.00", x: 735, y: 264, .right)
        pdf.text("Всего в данной валюте Зачислено Списано Комиссия Конечный баланс", x: 56, y: 320)
        pdf.text(totals, x: 56, y: 332)
        pdf.text("prior.by", x: 56, y: 370)
        return pdf
    }

    /// Берём шапку и колонки синтетического счёта с другой маской. Банк сообщает
    /// только день проведения, а описание того же списания отличается от контракта.
    private static func accountPDF() -> PDFFixture {
        var pdf = PriorbankAccountStatementTests.statement()
        pdf.pages = [pdf.pages[0].filter { $0.y < 94 || (200...227).contains($0.y) }]
        pdf.text("Выписка по счету с 09.10.2026 по 10.10.2026", x: 47, y: 94)
        pdf.text("Входящий остаток 0.00 100.00", x: 47, y: 238)
        let kind = ["Списание по реестру", "карт-центра (-)"]
        let rows = [
            PriorbankAccountStatementTests.Row(date: "09.10.2026", kind: kind, details: ["АПТЕКА"],
                                                debit: "20.00", balance: "80.00"),
            PriorbankAccountStatementTests.Row(date: "10.10.2026", kind: kind, details: ["МАГАЗИН"],
                                                debit: "5.00", balance: "75.00"),
        ]
        for (index, row) in rows.enumerated() {
            PriorbankAccountStatementTests.draw(row, at: CGFloat(250 + index * 26), in: &pdf)
        }
        pdf.text("Итого оборотов 25.00 0.00", x: 47, y: 306)
        pdf.text("Исходящий остаток 0.00 75.00", x: 47, y: 320)
        return pdf
    }

    /// Для каждого открытия заново читаем файл и базу. После получения снимка
    /// останавливаем наблюдение, чтобы проверять также защиту внутри транзакции.
    /// При `history == nil` тест сам запускает наблюдение после выбора получателя.
    private func openPDF(_ url: URL, in db: AppDatabase, history: Int?) async throws -> ImportModel {
        let model = ImportModel(
            registry: ParserRegistry(parsers: [PriorbankParser()]), accounts: GRDBAccountRepository(database: db),
            transactions: GRDBTransactionRepository(database: db), imports: GRDBImportRepository(database: db),
            categories: GRDBCategoryRepository(database: db),
            categorizer: RuleBasedTransactionCategorizer(repository: GRDBCategoryRuleRepository(database: db))
        )
        let task = history.map { _ in Task { await model.observeBatches() } }
        defer { task?.cancel() }
        await model.open(url)
        try #require(model.phase == .preview)
        if let history {
            if history == 0 {
                try await waitForPreview("возможность первого импорта") { model.canConfirm }
            } else {
                try await waitForPreview("партии импорта в количестве \(history)") { model.batches.count == history }
            }
        }
        return model
    }

    /// Проверяем исходные суммы на обоих документах с общей покупкой.
    private func preview(_ url: URL, in db: AppDatabase, history: Int?) async throws -> ImportModel {
        let model = try await openPDF(url, in: db, history: history)
        let plan = try #require(model.plan)
        try #require(plan.statement.warnings.isEmpty && plan.statement.closingBalance?.minorUnits == 7_500)
        try #require(plan.statement.openingBalance?.minorUnits == (url == contract ? 8_000 : 10_000))
        return model
    }

    private func firstImport(_ url: URL, in db: AppDatabase) async throws -> ImportPlan {
        let model = try await preview(url, in: db, history: 0)
        let plan = try #require(model.plan)
        await model.confirm()
        try #require(model.phase == .done(imported: url == contract ? 1 : 2))
        return plan
    }

    /// Маски карты и договора различаются. Выбор счёта, исключение платежа
    /// и согласие на замену начальной суммы даются независимо друг от друга.
    private func compare(_ url: URL, in db: AppDatabase, id: Account.ID, history: Int = 1) async throws -> ImportModel {
        let model = try await preview(url, in: db, history: history)
        try #require(model.target == .new && model.accountSelection?.key.digits == (url == contract ? "4321" : "1234"))
        await model.setTarget(.existing(id))
        try #require(model.postingQuery != nil)
        let watch = Task { await model.observePostingMatches() }
        defer { watch.cancel() }
        try await waitForPreview("сверку платежей выбранного счёта") { model.postingMatches != nil }
        let review = try #require(model.postingMatches)
        try #require(review.groups.count == 1 && review.groups[0].isSinglePair)
        await model.setAllSinglePostings(true, reviewID: review.id)
        let plan = try #require(model.plan)
        try #require(plan.excludedPostings.map(\.amount.minorUnits) == [-500])
        #expect(plan.newTransactions.map(\.amount.minorUnits) == (url == account ? [-2_000] : []))
        #expect(!plan.updatesOpeningBalance && plan.accountsToSave.isEmpty && !model.rememberAccount)
        return model
    }

    private func balance(in db: AppDatabase, id: Account.ID) async throws -> Int64 {
        var stream = GRDBAccountRepository(database: db).observeBalances().makeAsyncIterator()
        let balances = try #require(try await stream.next())
        try #require(balances.count == 1)
        return try #require(balances[id]?.minorUnits)
    }

    @Test("Сверенная выписка с техническим овердрафтом даёт банковский остаток на существующем счёте",
          arguments: [true, false])
    func overdraftBalance(repaid: Bool) async throws {
        let db = try AppDatabase.open(at: databaseURL)
        let target = Account(name: "Текущий", kind: .current, currency: .byn, bankID: BankParsersBY.priorbank.id)
        try await GRDBAccountRepository(database: db).save(target)
        let url = folder.appendingPathComponent("Овердрафт.pdf")
        try PriorbankAccountStatementTests.statement(repaid: repaid).data().write(to: url)
        let model = try await openPDF(url, in: db, history: 0)
        await model.setTarget(.existing(target.id))
        let plan = try #require(model.plan)
        let closing: Int64 = repaid ? 2_065 : 4_500
        let reason: ParseWarning.Reason = repaid ? .settledOverdraft(count: 2) : .outstandingOverdraft(net: 24.35)
        try #require(plan.statement.warnings == [ParseWarning(reason: reason)])
        try #require(plan.statement.openingBalance?.minorUnits == 201_625)
        try #require(plan.statement.closingBalance?.minorUnits == closing)
        #expect(plan.updatesOpeningBalance && plan.previousOpeningBalance == .zero(.byn))
        await model.confirm()
        try #require(model.phase == .done(imported: repaid ? 9 : 10))
        let reopened = try AppDatabase.open(at: databaseURL)
        let actual = try await balance(in: reopened, id: target.id)
        #expect(actual == closing)
        let repeatFile = try await openPDF(url, in: reopened, history: 1)
        #expect(repeatFile.target == .existing(target.id) && !repeatFile.canConfirm)
        #expect(repeatFile.alreadyImported?.appliedOpeningBalanceMinor == 201_625)
        try await GRDBImportRepository(database: reopened).rollback(plan.batchID)
        #expect(try await balance(in: reopened, id: target.id) == 0)
    }

    @Test("Погашенный овердрафт не скрывает пропуск строки или расхождение оборотов",
          arguments: [false, true])
    func incompleteOverdraft(missingRow: Bool) async throws {
        let db = try AppDatabase.inMemory()
        let target = Account(name: "Текущий", kind: .current, currency: .byn, bankID: BankParsersBY.priorbank.id,
                             openingBalance: Money(minorUnits: 8_000, currency: .byn))
        try await GRDBAccountRepository(database: db).save(target)
        var pdf = PriorbankAccountStatementTests.statement(totals: missingRow ? nil : "3,600.00 1,627.85")
        if missingRow {
            let index = try #require(pdf.pages[1].firstIndex { $0.text == "06.12.2024" })
            pdf.pages[1][index].text = "31.11.2024"
        }
        let url = folder.appendingPathComponent("Неполная.pdf")
        try pdf.data().write(to: url)
        let model = try await openPDF(url, in: db, history: 0)
        await model.setTarget(.existing(target.id))
        let plan = try #require(model.plan)
        let reasons = plan.statement.warnings.map(\.reason)
        try #require(reasons.contains(.settledOverdraft(count: 2)))
        try #require(reasons.contains { if case .debitsMismatch = $0 { true } else { false } })
        #expect(reasons.contains { if case .unreadableTransaction = $0 { true } else { false } } == missingRow)
        #expect(plan.proposedOpeningBalance == nil && !plan.updatesOpeningBalance && plan.accountsToSave.isEmpty)
        model.setOpeningBalanceFromStatement(true)
        await model.confirm()
        try #require(model.phase == .done(imported: missingRow ? 8 : 9))
        // При пропуске строки отсутствует списание 5 BYN за 6 декабря.
        #expect(try await balance(in: db, id: target.id) == (missingRow ? -191_060 : -191_560))
    }

    @Test("В обоих порядках после согласия, повтора, отката и новой загрузки остаётся 75 BYN",
          arguments: [true, false])
    func overlappingPeriods(contractFirst: Bool) async throws {
        let first = try await firstImport(contractFirst ? contract : account, in: AppDatabase.open(at: databaseURL))
        let id = first.account.id
        let db = try AppDatabase.open(at: databaseURL)
        let transactions = GRDBTransactionRepository(database: db)
        #expect(try await balance(in: db, id: id) == 7_500)
        let second = contractFirst ? account : contract
        for attempt in 1...2 {
            let model = try await compare(second, in: db, id: id)
            let plan = try #require(model.plan)
            let card = try #require((contractFirst ? first : plan).statement.rows.first)
            let posted = try #require(card.postedAt)
            #expect(ExchangeRateKey.day(for: card.bookedAt) == "2026-10-08")
            #expect(ExchangeRateKey.day(for: posted) == "2026-10-10")
            #expect(plan.snapshot.earliest == (contractFirst ? posted : first.statement.period?.start))
            #expect(plan.proposedOpeningBalance?.minorUnits == (contractFirst ? 10_000 : nil))
            model.setOpeningBalanceFromStatement(true)
            #expect(!model.canConfirm)
            model.overlapAccepted = true
            await model.confirm()
            try #require(model.phase == .done(imported: contractFirst ? 1 : 0))
            #expect(try await balance(in: db, id: id) == 7_500)
            let saved = try await transactions.transactions(TransactionQuery(accountID: id))
            #expect(saved.map(\.amount.minorUnits).sorted() == [-2_000, -500])
            if contractFirst {
                let shop = try #require(saved.first { $0.amount.minorUnits == -500 })
                #expect(shop.bookedAt == card.bookedAt && shop.postedAt == posted)
                #expect(shop.fingerprint == ImportDeduplicator.fingerprint(for: card, accountID: id, occurrence: 0))
            }
            let repeated = try await preview(second, in: db, history: 2)
            let batch = try #require(repeated.alreadyImported)
            #expect(batch.previousOpeningBalanceMinor == (contractFirst ? 8_000 : nil))
            #expect(batch.appliedOpeningBalanceMinor == (contractFirst ? 10_000 : nil))
            #expect(repeated.target == .existing(id) && repeated.plan?.hasChanges == false)
            #expect(repeated.plan?.proposedOpeningBalance == nil && !repeated.canConfirm)
            if attempt == 1 {
                try await GRDBImportRepository(database: db).rollback(batch.id)
                #expect(try await balance(in: db, id: id) == 7_500)
            }
        }
        #expect(try await balance(in: AppDatabase.open(at: databaseURL), id: id) == 7_500)
    }

    @Test("Отказ сохраняет исходную сумму, повтор не подменяет согласие, откат не теряет ручную правку",
          arguments: [false, true])
    func manualBalanceAndBackup(replace: Bool) async throws {
        let db = try AppDatabase.inMemory()
        let first = try await firstImport(contract, in: db)
        let id = first.account.id
        let model = try await compare(account, in: db, id: id)
        try #require(model.plan?.proposedOpeningBalance?.minorUnits == 10_000)
        model.setOpeningBalanceFromStatement(true)
        model.overlapAccepted = true
        if !replace {
            model.setOpeningBalanceFromStatement(false)
            #expect(!model.canConfirm && model.plan?.previousOpeningBalance == nil)
            model.overlapAccepted = true
        }
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let batchID = try #require(model.plan?.batchID)
        let expected: Int64 = replace ? 7_500 : 5_500
        #expect(try await balance(in: db, id: id) == expected)
        let file = folder.appendingPathComponent("Копия.sqlite")
        try await GRDBBackupService(database: db).exportBackup(to: file)
        let restored = try AppDatabase.open(at: databaseURL)
        try await GRDBBackupService(database: restored).restoreBackup(from: file)
        #expect(try await balance(in: restored, id: id) == expected)
        let replay = try await preview(account, in: restored, history: 2)
        try #require(replay.plan?.duplicates == 2 && replay.plan?.hasChanges == false)
        #expect(replay.plan?.proposedOpeningBalance == nil)
        #expect(replay.alreadyImported?.previousOpeningBalanceMinor == (replace ? 8_000 : nil))
        #expect(replay.plan?.snapshot.account?.maskedNumber == "•• 4321")

        // Изменение остатка после импорта отделяет его от партии даже после восстановления.
        var edited = try #require(replay.plan?.snapshot.account)
        edited.openingBalance = Money(minorUnits: 9_000, currency: .byn)
        try await GRDBAccountRepository(database: restored).save(edited)
        let imports = GRDBImportRepository(database: restored)
        try await imports.rollback(batchID)
        #expect(try await balance(in: restored, id: id) == 8_500)
        let retry = try await compare(account, in: restored, id: id)
        #expect(retry.plan?.account.openingBalance.minorUnits == 9_000)
        retry.setOpeningBalanceFromStatement(true)
        retry.overlapAccepted = true
        await retry.confirm()
        try #require(retry.phase == .done(imported: 1))
        #expect(try await balance(in: restored, id: id) == 7_500)
        try await imports.rollback(try #require(retry.plan?.batchID))
        #expect(try await balance(in: restored, id: id) == 8_500)
    }

    @Test("Ручная операция между покупкой и проведением отменяет согласие, после удаления не ограничивает период")
    func staleApproval() async throws {
        let db = try AppDatabase.inMemory()
        let first = try await firstImport(contract, in: db)
        let id = first.account.id
        let transactions = GRDBTransactionRepository(database: db)
        let model = try await compare(account, in: db, id: id)
        model.setOpeningBalanceFromStatement(true)
        model.overlapAccepted = true
        try #require(model.canConfirm && model.plan?.updatesOpeningBalance == true)

        // Минимум по дате покупки и отпечатки не изменятся. Проверяем именно
        // начало учёта при записи, без помощи наблюдателя истории и сверки пар.
        let shop = try #require(first.newTransactions.first)
        let manual = FinanceTransaction(
            accountID: id, bookedAt: shop.bookedAt.addingTimeInterval(3_600), postedAt: shop.postedAt,
            amount: Money(minorUnits: -100, currency: .byn), merchantRaw: "Проезд", source: .manual
        )
        try await transactions.save([manual])
        #expect(try await transactions.earliestBookedAt(accountID: id) == shop.bookedAt)
        await model.confirm()
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(try await balance(in: db, id: id) == 7_400)
        let blocked = try await compare(account, in: db, id: id)
        #expect(blocked.plan?.snapshot.earliest == manual.bookedAt && blocked.plan?.proposedOpeningBalance == nil)
        try await transactions.delete(manual.id)
        let retry = try await compare(account, in: db, id: id)
        #expect(retry.plan?.snapshot.earliest == shop.postedAt)
        #expect(retry.plan?.proposedOpeningBalance?.minorUnits == 10_000)
    }

    /// Отдельная партия с единственной проведённой операцией. Её период не обязан
    /// пересекаться с превью, а дата покупки может быть далеко за его пределами.
    @discardableResult
    private func addPayment(
        in db: AppDatabase, id: Account.ID, bought: Date, posted: Date
    ) async throws -> FinanceTransaction {
        let batch = ImportBatch(
            id: UUID(), accountID: id, bankName: BankParsersBY.priorbank.name, fileName: "Ещё.pdf",
            period: DateInterval(start: posted, duration: 86_399), transactionCount: 1
        )
        let item = FinanceTransaction(
            accountID: id, bookedAt: bought, postedAt: posted, amount: Money(minorUnits: -100, currency: .byn),
            merchantRaw: "Тест", source: .imported, importBatchID: batch.id, fingerprint: batch.id.uuidString
        )
        try await GRDBImportRepository(database: db).commitImport(batch: batch, accounts: [], transactions: [item], links: [])
        return item
    }

    @Test("Среди трёх партий первая покупка проведена последней, а более раннее проведение блокирует замену")
    func earliestAcrossBatches() async throws {
        let db = try AppDatabase.inMemory()
        let first = try await firstImport(contract, in: db)
        let shop = try #require(first.newTransactions.first)
        let id = first.account.id
        let day = try #require(shop.postedAt)
        let old = day.addingTimeInterval(-90 * 86_400)
        try await addPayment(in: db, id: id, bought: old, posted: day.addingTimeInterval(86_400))
        let eligible = try await compare(account, in: db, id: id, history: 2)
        #expect(eligible.plan?.snapshot.earliest == day && eligible.plan?.proposedOpeningBalance?.minorUnits == 10_000)
        let early = try await addPayment(in: db, id: id, bought: shop.bookedAt.addingTimeInterval(3_600),
                                         posted: day.addingTimeInterval(-2 * 86_400))
        let blocked = try await compare(account, in: db, id: id, history: 3)
        #expect(blocked.overlaps.map(\.id) == [first.batchID])
        #expect(blocked.plan?.snapshot.earliest == early.postedAt && blocked.plan?.proposedOpeningBalance == nil)
        let transactions = GRDBTransactionRepository(database: db)
        try await transactions.delete(early.id)
        #expect(try await transactions.earliestBookedAt(accountID: id) == old)
        let retry = try await compare(account, in: db, id: id, history: 3)
        #expect(retry.plan?.snapshot.earliest == day && retry.plan?.proposedOpeningBalance?.minorUnits == 10_000)
    }

    @Test("Потеря встречных проводок запрещает замену остатка при импорте и полном повторе контракта")
    func incompleteContractTurnovers() async throws {
        try Self.contractPDF(totals: "10.00 15.00 0.00 75.00").data().write(to: contract)
        let db = try AppDatabase.open(at: databaseURL)
        var card = Account(name: "Карта", kind: .card, currency: .byn, bankID: BankParsersBY.priorbank.id)
        let accounts = GRDBAccountRepository(database: db)
        try await accounts.save(card)
        let model = try await openPDF(contract, in: db, history: 0)
        await model.setTarget(.existing(card.id))
        let plan = try #require(model.plan)
        let shop = try #require(plan.newTransactions.first)
        let day = try #require(shop.postedAt)
        let mismatch = ParseWarning(reason: .creditsMismatch(credited: 10, debited: 15, actualCredit: 0, actualDebit: 5))
        try #require(plan.statement.openingBalance?.minorUnits == 8_000 && plan.statement.closingBalance?.minorUnits == 7_500)
        #expect(plan.statement.warnings == [mismatch])
        #expect(!plan.updatesOpeningBalance && plan.proposedOpeningBalance == nil && plan.accountsToSave.isEmpty)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        #expect(try await balance(in: db, id: card.id) == -500)

        // В периоде осталась ровно одна покупка из этого файла. Даже после
        // ручной правки остатка полное совпадение строк не доказывает полноту PDF.
        card.openingBalance = Money(minorUnits: 6_000, currency: .byn)
        try await accounts.save(card)
        try await addPayment(in: db, id: card.id, bought: day, posted: day.addingTimeInterval(86_400))
        let reopened = try AppDatabase.open(at: databaseURL)
        let repeatFile = try await openPDF(contract, in: reopened, history: 2)
        let repeatPlan = try #require(repeatFile.plan)
        try #require(repeatFile.alreadyImported?.id == plan.batchID && repeatPlan.duplicates == 1)
        #expect(repeatPlan.statement.warnings == [mismatch])
        #expect(repeatPlan.proposedOpeningBalance == nil && !repeatPlan.onlyOpeningBalance)
        repeatFile.setOpeningBalanceFromStatement(true)
        repeatFile.overlapAccepted = true
        #expect(!repeatFile.canConfirm)
        await repeatFile.confirm()
        #expect(repeatFile.phase == .preview)
        #expect(try await balance(in: reopened, id: card.id) == 5_400)
    }

    @Test("Полный повтор проверяет проведение за 10-е, включая покупки до начала периода")
    func correctionByPostingPeriod() async throws {
        let db = try AppDatabase.inMemory()
        let first = try await firstImport(contract, in: db)
        let shop = try #require(first.newTransactions.first)
        let day = try #require(shop.postedAt)
        let id = first.account.id
        var edited = first.account
        edited.openingBalance = .zero(.byn)
        try await GRDBAccountRepository(database: db).save(edited)
        // Покупка за 10-е проведена 11-го и не должна мешать сверке контракта за 10-е.
        try await addPayment(in: db, id: id, bought: day, posted: day.addingTimeInterval(86_400))
        let model = try await preview(contract, in: db, history: 2)
        let plan = try #require(model.plan)
        try #require(plan.onlyOpeningBalance && plan.proposedOpeningBalance?.minorUnits == 8_000)
        #expect(plan.snapshot.openingBalanceRows?.map(\.id) == [shop.id] && !model.canConfirm)
        model.setOpeningBalanceFromStatement(true)
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 0))
        #expect(try await balance(in: db, id: id) == 7_400)
        try await GRDBImportRepository(database: db).rollback(plan.batchID)
        #expect(try await balance(in: db, id: id) == -600)

        // Отпечаток и обе границы периода по-прежнему подходят, но банк
        // указывает другую дату проведения. Полный повтор не доказан.
        let transactions = GRDBTransactionRepository(database: db)
        let saved = try await transactions.transactions(TransactionQuery(accountID: id))
        var changed = try #require(saved.first { $0.id == shop.id })
        changed.postedAt = day.addingTimeInterval(3_600)
        try await transactions.save([changed])
        let mismatch = try await preview(contract, in: db, history: 2)
        #expect(mismatch.plan?.duplicates == 1 && mismatch.plan?.proposedOpeningBalance == nil)
        changed.postedAt = day
        try await transactions.save([changed])

        // Дополнительное проведение внутри периода не видно в окне покупок.
        let extra = try await addPayment(in: db, id: id, bought: day.addingTimeInterval(-90 * 86_400), posted: day)
        let incomplete = try await preview(contract, in: db, history: 3)
        #expect(incomplete.plan?.proposedOpeningBalance == nil)
        try await transactions.delete(extra.id)
        let restored = try await preview(contract, in: db, history: 3)
        try #require(restored.plan?.onlyOpeningBalance == true)
        restored.setOpeningBalanceFromStatement(true)
        restored.overlapAccepted = true
        try await transactions.delete(shop.id)
        await restored.confirm()
        #expect(restored.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        let deleted = try await preview(contract, in: db, history: 3)
        #expect(deleted.plan?.duplicates == 1 && deleted.plan?.proposedOpeningBalance == nil)
        #expect(try await balance(in: db, id: id) == -100)
    }

    @Test("Пересечение в день без операций также требует отдельного согласия",
          arguments: [false, true], [false, true])
    func overlapBeforeFirstPosting(overlap: Bool, lateHistory: Bool) async throws {
        let db = try AppDatabase.inMemory()
        let card = Account(name: "Карта", kind: .card, currency: .byn, bankID: BankParsersBY.priorbank.id,
                           openingBalance: Money(minorUnits: 8_000, currency: .byn))
        let document = try PDFStatementReader.document(from: Data(contentsOf: account), fileName: account.lastPathComponent)
        let period = try #require(try PriorbankParser().parse(document).period)
        let next = period.end.addingTimeInterval(1)
        let batch = ImportBatch(
            id: UUID(), accountID: card.id, bankName: BankParsersBY.priorbank.name, fileName: "Позже.pdf",
            period: DateInterval(start: overlap ? next.addingTimeInterval(-86_400) : next,
                                 end: next.addingTimeInterval(86_399)), transactionCount: 1
        )
        let item = FinanceTransaction(
            accountID: card.id, bookedAt: next, postedAt: next, amount: Money(minorUnits: -100, currency: .byn),
            merchantRaw: "Тест", source: .imported, importBatchID: batch.id
        )
        try await GRDBImportRepository(database: db).commitImport(batch: batch, accounts: [card], transactions: [item], links: [])
        let model = try await preview(account, in: db, history: lateHistory ? nil : 1)
        await model.setTarget(.existing(card.id))
        if lateHistory {
            try #require(!model.canConfirm)
            let observer = Task { await model.observeBatches() }
            defer { observer.cancel() }
            try await waitForPreview("первую партию при поздней подписке") { model.batches.count == 1 }
        }
        let plan = try #require(model.plan)
        #expect(plan.snapshot.earliest == next)
        #expect(model.overlaps.isEmpty == !overlap)
        #expect(plan.updatesOpeningBalance == !overlap)
        #expect(plan.proposedOpeningBalance?.minorUnits == (overlap ? 10_000 : nil))
    }
}
