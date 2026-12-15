import BankParsersBY
import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

/// У Альфа-Банка нет сверки разных форматов. Один и тот же PDF открываем повторно
/// с теми же байтами, чтобы проверить именно историю файла, а не только маску карты.
@MainActor
@Suite("Альфа-Банк: выбор получателя при совпадающих масках")
final class ExactFileAccountTests {
    private let database: AppDatabase
    private let accounts: GRDBAccountRepository
    private let transactions: GRDBTransactionRepository
    private let first = Account(name: "Первая", kind: .card, currency: .byn, bankID: "by.alfabank", maskedNumber: "1234")
    private let second = Account(name: "Вторая", kind: .card, currency: .byn, bankID: "by.alfabank", maskedNumber: "•• 1234")
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")

    init() async throws {
        database = try AppDatabase.inMemory()
        accounts = GRDBAccountRepository(database: database)
        transactions = GRDBTransactionRepository(database: database)
        try await accounts.save(first)
        try await accounts.save(second)
        try AlfabankParserTests.statement().data().write(to: url)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    /// После открытия останавливаем наблюдение, чтобы проверка сохранения не зависела
    /// от порядка доставки уведомлений. Внешний файл может прийти до первой подписки.
    private func preview(cold: Bool = false) async throws -> ImportModel {
        let model = ImportModel(
            registry: ParserRegistry(parsers: [AlfabankParser()]), accounts: accounts, transactions: transactions,
            imports: GRDBImportRepository(database: database), categories: GRDBCategoryRepository(database: database),
            categorizer: RuleBasedTransactionCategorizer(repository: GRDBCategoryRuleRepository(database: database))
        )
        let observing = cold ? nil : Task { await model.observeAccounts() }
        defer { observing?.cancel() }
        if !cold {
            let deadline = ContinuousClock.now + .seconds(5)
            while model.accounts.isEmpty && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            try #require(!model.accounts.isEmpty)
        }
        await model.open(url, source: cold ? .openIn : .picker)
        try #require(model.phase == .preview)
        return model
    }

    @Test("Неоднозначная маска требует выбора. Точный файл помнит любой из двух счетов",
          arguments: [false, true], [false, true])
    func exactFileRecipient(useSecond: Bool, cold: Bool) async throws {
        let selected = useSecond ? second : first
        let other = useSecond ? first : second
        let initial = try await preview()
        #expect(initial.target == .choose && !initial.canConfirm)
        await initial.setTarget(.existing(selected.id))
        await initial.confirm()
        try #require(initial.phase == .done(imported: 5))

        let exact = try await preview(cold: cold)
        #expect(exact.previousFileAccount?.id == selected.id && exact.target == .existing(selected.id))
        #expect(exact.plan?.duplicates == 5 && !exact.canConfirm)
        await exact.confirm()
        for target in [ImportModel.Target.new, .existing(other.id)] {
            await exact.setTarget(target)
            #expect(!exact.canConfirm)
            await exact.confirm()
            #expect(exact.phase == .preview)
        }
        var reader = accounts.observeAccounts().makeAsyncIterator()
        let live = try await reader.next()
        #expect(live?.count == 2)
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 5 && saved.allSatisfy { $0.accountID == selected.id })
    }

    @Test("Удалённый счёт и откат не удерживают файл. Смена валюты или типа требует ручного выбора",
          arguments: ["delete", "rollback", "cash", "currency"])
    func exactFileUnavailable(change: String) async throws {
        let initial = try await preview()
        await initial.setTarget(.existing(first.id))
        let batch = try #require(initial.plan?.batchID)
        await initial.confirm()
        try #require(initial.phase == .done(imported: 5))
        var changed = first
        switch change {
        case "delete": try await accounts.delete(first.id)
        case "rollback": try await GRDBImportRepository(database: database).rollback(batch)
        case "cash":
            changed.kind = .cash
            try await accounts.save(changed)
        default:
            changed.currency = .usd
            changed.openingBalance = .zero(.usd)
            try await accounts.save(changed)
        }
        let next = try await preview()
        #expect(next.previousFileAccount == nil)
        #expect(next.target == (change == "delete" ? .existing(second.id) : .choose))
        if change == "delete" || change == "rollback" {
            #expect(next.alreadyImported == nil)
            await next.setTarget(.existing(second.id))
            await next.confirm()
            #expect(next.phase == .done(imported: 5))
        } else {
            #expect(!next.canConfirm)
        }
    }

    @Test("Счёт точного файла важнее единственного совпадения маски другого счёта")
    func exactFileBeatsSingleMatch() async throws {
        var changed = first
        changed.maskedNumber = "•• 7777"
        try await accounts.save(changed)
        let initial = try await preview()
        try #require(initial.target == .existing(second.id))
        await initial.setTarget(.existing(first.id))
        await initial.confirm()
        try #require(initial.phase == .done(imported: 5))
        let exact = try await preview()
        #expect(exact.target == .existing(first.id) && exact.plan?.duplicates == 5)
        #expect(exact.plan?.account.maskedNumber == changed.maskedNumber && !exact.canConfirm)
    }

    @Test("Даже без маски два получателя требуют выбора до создания счёта")
    func exactFileWithoutMask() async throws {
        var pdf = AlfabankParserTests.statement()
        pdf.pages[0].removeAll { $0.text.hasPrefix("Привязанные карты") }
        try pdf.data().write(to: url)
        let initial = try await preview(cold: true)
        #expect(initial.target == .choose && !initial.canConfirm)
        await initial.setTarget(.new)
        let account = try #require(initial.plan?.account)
        await initial.confirm()
        try #require(initial.phase == .done(imported: 5))
        let exact = try await preview(cold: true)
        #expect(exact.target == .existing(account.id) && exact.plan?.duplicates == 5)
    }

    @Test("Параллельная запись на другой счёт не проходит даже за более новой скрытой партией",
          arguments: [false, true])
    func exactFileConcurrentConfirmation(hiddenBatch: Bool) async throws {
        let a = try await preview()
        let b = try await preview()
        await a.setTarget(.existing(first.id))
        await b.setTarget(.existing(second.id))
        try #require(a.canConfirm && b.canConfirm)
        await a.confirm()
        try #require(a.phase == .done(imported: 5))
        if hiddenBatch {
            // До защиты по хешу один файл мог оказаться на нескольких счетах.
            // Позднейшая партия удалённого счёта не должна скрыть действующую.
            let hidden = Account(name: "Удалённый", kind: .card, currency: .byn, bankID: "by.alfabank")
            let batch = ImportBatch(id: UUID(), accountID: hidden.id, bankName: BankParsersBY.alfabank.name,
                                    fileName: "Старый.pdf", fileHash: ImportModel.fileHash(try Data(contentsOf: url)),
                                    importedAt: .now.addingTimeInterval(60), transactionCount: 0, duplicateCount: 5)
            let imports = GRDBImportRepository(database: database)
            try await imports.commitImport(batch: batch, accounts: [hidden], transactions: [], links: [])
            try await accounts.delete(hidden.id)
            let exact = try await preview()
            #expect(exact.previousFileAccount?.id == first.id && !exact.canConfirm)
        }
        await b.confirm()
        #expect(b.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(try await transactions.transactions(TransactionQuery()).count == 5)
    }
}
