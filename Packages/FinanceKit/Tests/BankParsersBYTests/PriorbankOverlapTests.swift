import BankParsersBY
import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Observation
import Persistence
import StatementImport
import Testing

@MainActor
@Suite("Приорбанк: две выписки об одних платежах")
struct PriorbankOverlapTests {
    /// Шесть вымышленных платежей на 418,34 BYN с учётом начального остатка.
    /// В контракте они совершены 8–9 октября, в выписке по счёту проведены 10-го.
    private func document(_ format: CategoryPDF, in folder: URL, revised: Bool = false) throws -> URL {
        let statement = CategoryStatement(format: format, currency: .byn, set: .holdout,
                                          includeMCC: false, afterReview: false)
        var pdf = statement.pdf()
        if format == .priorAccount {
            for index in pdf.pages[0].indices where ["08.10.2026", "09.10.2026"].contains(pdf.pages[0][index].text) {
                pdf.pages[0][index].text = "10.10.2026"
            }
        }
        if revised {
            for index in pdf.pages[0].indices {
                pdf.pages[0][index].text = pdf.pages[0][index].text.replacingOccurrences(of: "HOTEL LARCH", with: "LARCH INN")
            }
        }
        let url = folder.appendingPathComponent((revised ? "v2-" : "") + statement.fileName)
        try pdf.data().write(to: url)
        return url
    }

    /// Ждём публикацию счетов, партий или результата сверки в модели. Подписку
    /// ставим при чтении условия на главном акторе. Observation сигнализирует
    /// до записи, поэтому читаем состояние после возврата на тот же актор.
    /// Таймер только ограничивает зависание, готовый результат возвращаем сразу.
    private func wait(sourceLocation: SourceLocation = #_sourceLocation, for condition: () -> Bool) async throws {
        guard !condition() else { return }
        let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let timeout = Task {
            try await Task.sleep(for: .seconds(60))
            signal.finish()
        }
        defer {
            timeout.cancel()
            signal.finish()
        }
        var events = changes.makeAsyncIterator()
        while !withObservationTracking(condition, onChange: { signal.yield(()) }) {
            guard await events.next() != nil else {
                try Task.checkCancellation()
                try #require(condition(), "Модель импорта не перешла в ожидаемое состояние", sourceLocation: sourceLocation)
                return
            }
        }
    }

    /// В прежнем импорте платежи прочитаны из того же PDF, а оба остатка пропущены.
    /// Маска счёта приложения отличается от маски в шапке. Подсказка не заменяет
    /// проверку исходной партии и отдельное согласие на изменение начальной суммы.
    @Test("Подсказка Приорбанка и полный повтор PDF исправляют только остаток, откат сохраняет связь",
          arguments: [CategoryPDF.priorCard, .priorAccount])
    func priorOpeningRepeat(_ format: CategoryPDF) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Priorbank-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = try document(format, in: folder)
        let db = try AppDatabase.inMemory()
        let accounts = GRDBAccountRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let imports = GRDBImportRepository(database: db)
        let target = Account(name: "Мой счёт", kind: .current, currency: .byn,
                             bankID: BankParsersBY.priorbank.id, maskedNumber: "•• 0099")
        try await accounts.save(target)
        func model(_ parser: any StatementParser) -> ImportModel {
            ImportModel(
                registry: ParserRegistry(parsers: [parser]), accounts: accounts, transactions: transactions,
                imports: imports, categories: GRDBCategoryRepository(database: db),
                categorizer: RuleBasedTransactionCategorizer(repository: GRDBCategoryRuleRepository(database: db))
            )
        }

        let old = model(PriorWithoutBalances())
        let oldHistory = Task { await old.observeBatches() }
        defer { oldHistory.cancel() }
        await old.open(url)
        await old.setTarget(.existing(target.id))
        try await wait { old.canConfirm }
        let original = try #require(old.plan?.batchID)
        old.setRememberAccount(true, for: target.id, batchID: original)
        try #require(old.rememberAccount)
        await old.confirm()
        try #require(old.phase == .done(imported: 6))
        let payments = try await transactions.transactions(TransactionQuery())

        let current = model(PriorbankParser())
        let history = Task { await current.observeBatches() }
        defer { history.cancel() }
        try await wait { current.batches.count == 1 }

        // Те же платежи и подсказка, но другой хеш. Одного совпадения строк для
        // замены остатка счёта с другой маской недостаточно.
        let other = folder.appendingPathComponent("Другой.pdf")
        var data = try Data(contentsOf: url)
        data.append(0x0A)
        try data.write(to: other)
        await current.open(other)
        #expect(current.suggestedAccount?.id == target.id && current.alreadyImported == nil)
        #expect(current.plan?.duplicates == 6 && current.plan?.proposedOpeningBalance == nil)

        await current.open(url)
        let preview = try #require(current.plan)
        let key = try #require(current.accountSelection?.key)
        let hash = try #require(current.alreadyImported?.fileHash)
        #expect(current.suggestedAccount?.id == target.id && current.previousFileAccount?.id == target.id)
        #expect(current.target == .existing(target.id) && current.alreadyImported?.id == original)
        #expect(preview.account.maskedNumber == target.maskedNumber && current.proposedAccount?.maskedNumber != target.maskedNumber)
        try #require(preview.onlyOpeningBalance && preview.duplicates == 6)
        #expect(preview.proposedOpeningBalance?.minorUnits == 50_000 && !current.canConfirm)
        current.overlapAccepted = true
        await current.confirm()
        #expect(current.phase == .preview && !current.rememberAccount)
        current.setOpeningBalanceFromStatement(true)
        #expect(current.overlapBlocksImport && !current.canConfirm)
        current.overlapAccepted = true
        try #require(current.canConfirm)
        await current.confirm()
        try #require(current.phase == .done(imported: 0))
        let corrected = try await imports.batches(fileHash: hash)
        let correction = try #require(corrected.first { $0.isOpeningBalanceCorrection })
        #expect(corrected.count == 2 && correction.accountID == target.id)
        #expect(correction.previousOpeningBalanceMinor == 0 && correction.appliedOpeningBalanceMinor == 50_000)
        var balances = accounts.observeBalances().makeAsyncIterator()
        #expect(try await balances.next()?[target.id]?.minorUnits == 41_834)
        #expect(try await imports.accountSelection(for: key).hint?.batchID == original)
        #expect(try await transactions.transactions(TransactionQuery()) == payments)

        await current.open(url)
        #expect(current.target == .existing(target.id) && current.plan?.hasChanges == false)
        try await imports.rollback(correction.id)
        await current.open(url)
        #expect(current.plan?.onlyOpeningBalance == true && !current.canConfirm)
        #expect(current.suggestedAccount?.id == target.id && current.alreadyImported?.id == original)
        #expect(try await transactions.transactions(TransactionQuery()) == payments)
    }

    @Test("Оба порядка PDF: пропуск всех шести, один счёт и тот же остаток даже после повтора",
          arguments: [false, true], [false, true])
    func fullOverlap(contractFirst: Bool, remember: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Priorbank-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let card = try document(.priorCard, in: folder)
        let account = try document(.priorAccount, in: folder)
        let second = contractFirst ? account : card
        let db = try AppDatabase.inMemory()
        let accounts = GRDBAccountRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let model = ImportModel(
            registry: ParserRegistry(parsers: [PriorbankParser()]), accounts: accounts, transactions: transactions,
            imports: GRDBImportRepository(database: db), categories: GRDBCategoryRepository(database: db),
            categorizer: RuleBasedTransactionCategorizer(repository: GRDBCategoryRuleRepository(database: db))
        )
        let a = Task { await model.observeAccounts() }
        let b = Task { await model.observeBatches() }
        defer { a.cancel(); b.cancel() }
        await model.open(contractFirst ? card : account)
        try await wait { !model.overlapBlocksImport }
        await model.confirm()
        try #require(model.phase == .done(imported: 6))
        try await wait { model.accounts.count == 1 && model.batches.count == 1 }
        let original = try #require(model.accounts.first)
        let before = try await transactions.transactions(TransactionQuery())
        let balance = [original.id: Money(minorUnits: 41_834, currency: .byn)]
        var initial = accounts.observeBalances().makeAsyncIterator()
        #expect(try await initial.next() == balance)

        await model.open(second)
        try #require(model.target == .new)
        #expect(original.maskedNumber != model.proposedAccount?.maskedNumber)
        #expect(model.overlapBlocksImport)
        let comparing = Task { await model.observePostingMatches() }
        defer { comparing.cancel() }
        try await wait { model.postingCounts.values.first == 6 }
        let previous = try #require(model.postingMatches)
        #expect(previous.groups.isEmpty)
        await model.confirm()
        #expect(model.phase == .preview)

        await model.setTarget(.existing(original.id))
        let watching = Task { await model.observePostingMatches() }
        defer { watching.cancel() }
        try await wait { model.postingMatches != nil }
        let review = try #require(model.postingMatches)
        try #require(review.groups.count == 6 && review.groups.allSatisfy(\.isSinglePair))
        for group in review.groups {
            let lhs = group.incoming[0], rhs = group.saved[0]
            #expect(lhs.bookedAt != rhs.bookedAt && lhs.merchantRaw != rhs.merchantRaw)
            #expect(lhs.amount == rhs.amount && lhs.postedAt == rhs.postedAt)
        }
        await model.setAllSinglePostings(true, reviewID: previous.id)
        #expect(model.postingSelection.isEmpty)
        await model.setAllSinglePostings(true, reviewID: review.id)
        let plan = try #require(model.plan)
        #expect(plan.onlyPostingDecisions && plan.excludedPostings.count == 6)
        #expect(plan.accountsToSave.isEmpty && plan.transactionsToSave.isEmpty && plan.links.isEmpty)
        #expect(model.overlapBlocksImport)
        #expect(model.canRememberAccount && !model.rememberAccount)
        model.setRememberAccount(remember, for: original.id, batchID: plan.batchID)
        #expect(model.rememberAccount == remember)
        await model.confirm()
        #expect(model.phase == .preview)
        #expect(model.accountSelection?.hint == nil)
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 0))
        try await wait { model.batches.count == 2 }
        #expect(model.batches.first?.transactionCount == 0 && model.batches.first?.duplicateCount == 6)
        #expect(model.accounts == [original])
        #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(before))
        var final = accounts.observeBalances().makeAsyncIterator()
        #expect(try await final.next() == balance)

        await model.open(second)
        #expect(model.target == .existing(original.id))
        #expect(model.plan?.duplicates == 6 && model.plan?.hasChanges == false)
        await model.confirm()
        #expect(model.phase == .preview)
        await model.setTarget(.new)
        model.overlapAccepted = true
        await model.confirm()
        #expect(model.overlapBlocksImport && model.accounts.count == 1)

        // Даже при явно запомненном счёте для изменённого описания нужно новое
        // решение. Без согласия на связь по-прежнему выбираем счёт вручную.
        let changed = try document(contractFirst ? .priorAccount : .priorCard, in: folder, revised: true)
        await model.open(changed)
        #expect(model.suggestedAccount?.id == (remember ? original.id : nil))
        #expect(!model.rememberAccount && model.postingSelection.isEmpty && !model.overlapAccepted)
        try #require(model.target == (remember ? .existing(original.id) : .new))
        if !remember { await model.setTarget(.existing(original.id)) }
        try #require(model.plan?.duplicates == 5 && model.plan?.newTransactions.count == 1)
        let updated = Task { await model.observePostingMatches() }
        defer { updated.cancel() }
        try await wait { model.postingMatches != nil }
        let revision = try #require(model.postingMatches)
        try #require(revision.possibleCount == 1)
        let group = try #require(revision.groups.first)
        #expect(group.incoming.first?.merchantRaw.contains("LARCH INN") == true)
        #expect(group.saved.first?.merchantRaw.contains("HOTEL LARCH") == true)
        #expect(model.postingSelection.isEmpty && model.overlapBlocksImport)
        await model.setAllSinglePostings(true, reviewID: revision.id)
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 0))
        #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(before))
        var unchanged = accounts.observeBalances().makeAsyncIterator()
        #expect(try await unchanged.next() == balance)
        for url in [second, changed] {
            await model.open(url)
            #expect(model.target == .existing(original.id))
            #expect(model.plan?.duplicates == 6 && model.plan?.hasChanges == false)
        }
        if remember {
            let shown = try #require(model.accountSelection)
            let previewID = try #require(model.plan?.batchID)
            await model.checkAccountSelection(for: previewID)
            await model.forgetAccountHint(shown, for: previewID)
            #expect(model.suggestedAccount == nil)
            await model.open(second)
            #expect(model.target == .existing(original.id) && model.suggestedAccount == nil)
            #expect(model.plan?.duplicates == 6 && model.plan?.hasChanges == false)
            #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(before))
        }
    }
}

/// Имитируем чтение старой версией без изменения байтов синтетического PDF и отпечатков операций.
private struct PriorWithoutBalances: StatementParser {
    private let parser = PriorbankParser()
    var id: ParserID { parser.id }
    var bank: BankInfo { parser.bank }
    var formats: Set<StatementFormat> { parser.formats }

    func confidence(for document: StatementDocument) -> Double { parser.confidence(for: document) }

    func parse(_ document: StatementDocument) throws(ParseError) -> ParsedStatement {
        var statement = try parser.parse(document)
        statement.openingBalance = nil
        statement.closingBalance = nil
        return statement
    }
}
