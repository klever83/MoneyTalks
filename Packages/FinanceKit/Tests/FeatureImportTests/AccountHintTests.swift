import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    private var hintBank: BankInfo {
        BankInfo(id: "by.priorbank", name: "Приорбанк", country: "BY", hasOverlappingFormats: true)
    }

    /// Отдельный файл и непересекающийся день для каждой загрузки. Останавливаем
    /// подписки до подтверждения, чтобы проверить защиту от устаревшего превью в базе.
    private func hintPreview(
        _ day: Int, digits: String? = "0042", source: ImportAccountKey.Source = .card,
        currency: Currency = .byn, bank: BankInfo? = nil, categorizer: (any TransactionCategorizer)? = nil
    ) async throws -> ImportModel {
        let row = ParsedRow(bookedAt: Self.day.addingTimeInterval(Double(day * 86_400)),
                            amount: Money(minorUnits: -120, currency: currency), description: "Чай")
        let hint = AccountHint(maskedNumber: digits, currency: currency, source: source)
        let model = makeModel(FakeParser(bank: bank ?? hintBank, rows: [row], hint: hint), categorizer: categorizer)
        var accountStream = accounts.observeAccounts().makeAsyncIterator()
        var history = GRDBImportRepository(database: database).observeBatches().makeAsyncIterator()
        let live = try await accountStream.next() ?? []
        let batches = try await history.next() ?? []
        let a = Task { await model.observeAccounts() }
        let b = Task { await model.observeBatches() }
        defer { a.cancel(); b.cancel() }
        try await waitUntil { model.accounts == live && model.batches == batches }
        await model.open(try file("Тест.csv", "Партия \(day)"))
        try #require(model.phase == .preview)
        if model.target != .choose { try await waitUntil { !model.overlapBlocksImport } }
        return model
    }

    /// Явный выбор при импорте одной новой операции.
    private func remember(_ model: ImportModel, on account: Account) async throws -> UUID {
        await model.setTarget(.existing(account.id))
        try #require(!model.rememberAccount && model.canRememberAccount)
        model.setRememberAccount(true, for: account.id)
        let id = try #require(model.plan?.batchID)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        return id
    }

    @Test("Смена карты, валюта и формат независимы. Отмена превью и смена счёта сбрасывают согласие")
    func accountHintScope() async throws {
        let original = Account(name: "Основной", kind: .current, currency: .byn,
                               bankID: hintBank.id, maskedNumber: "•• 1122")
        let other = Account(name: "Другой банк", kind: .card, currency: .byn,
                            bankID: "by.other", maskedNumber: "•• 0042")
        let usd = Account(name: "Валютный", kind: .card, currency: .usd, bankID: hintBank.id)
        for account in [original, other, usd] { try await accounts.save(account) }

        let preview = try await hintPreview(1)
        let before = preview.accounts
        #expect(preview.target == .new)
        await preview.setTarget(.existing(original.id))
        preview.setRememberAccount(true, for: original.id)
        #expect(preview.rememberAccount)
        await preview.setTarget(.existing(other.id))
        preview.setRememberAccount(true, for: other.id)
        #expect(!preview.rememberAccount && !preview.canRememberAccount)
        await preview.setTarget(.existing(original.id))
        preview.setRememberAccount(true, for: original.id)
        preview.reset()
        #expect(preview.accountSelection == nil && !preview.rememberAccount)

        let first = try await hintPreview(1)
        #expect(first.suggestedAccount == nil)
        _ = try await remember(first, on: original)
        let next = try await hintPreview(2)
        #expect(next.suggestedAccount?.id == original.id && next.target == .existing(original.id))
        #expect(next.accounts == before && !next.rememberAccount)
        let statement = try await hintPreview(3, source: .account)
        let foreign = try await hintPreview(4, currency: .usd)
        let replacement = try await hintPreview(5, digits: "0088")
        let anotherBank = BankInfo(id: "by.other", name: "Иной банк", country: "BY", hasOverlappingFormats: true)
        let otherBank = try await hintPreview(6, bank: anotherBank)
        for model in [statement, foreign, replacement, otherBank] {
            #expect(model.suggestedAccount == nil && model.target != .existing(original.id))
        }
        _ = try await remember(replacement, on: original)
        let oldCard = try await hintPreview(7)
        let newCard = try await hintPreview(8, digits: "0088")
        #expect(oldCard.suggestedAccount?.id == original.id && newCard.suggestedAccount?.id == original.id)
        await oldCard.forgetAccountHint(try #require(oldCard.accountSelection), for: try #require(oldCard.plan?.batchID))
        #expect(try await hintPreview(9).suggestedAccount == nil)
        let unchanged = try await hintPreview(10, digits: "0088")
        #expect(unchanged.suggestedAccount?.id == original.id && unchanged.accounts == before)
        #expect(try await transactions.transactions(TransactionQuery()).count == 2)
    }

    @Test("Совпадающие маски требуют выбора. Точный файл выше новой связи, замена не переносит платежи",
          arguments: [false, true])
    func accountHintConflict(sameName: Bool) async throws {
        let first = Account(name: "Основной", kind: .card, currency: .byn, bankID: hintBank.id,
                            maskedNumber: "•• 0042", createdAt: Self.day)
        let second = Account(name: sameName ? first.name : "Другой", kind: .card, currency: .byn,
                             bankID: hintBank.id, maskedNumber: "0042", createdAt: Self.day)
        try await accounts.save(first)
        try await accounts.save(second)
        let initial = try await hintPreview(1)
        let titles = PreviewAccountTitles(initial.targetAccounts, proposed: initial.proposedAccount)
        #expect(titles[first] != titles[second])
        #expect(initial.target == .choose && initial.overlapBlocksImport)
        await initial.confirm()
        #expect(initial.phase == .preview && !initial.canRememberAccount)
        let firstBatch = try await remember(initial, on: first)
        let before = try await transactions.transactions(TransactionQuery(accountID: first.id))
        let ambiguous = try await hintPreview(2)
        #expect(ambiguous.suggestedAccount?.id == first.id && ambiguous.target == .choose)
        let stale = try #require(ambiguous.accountSelection)
        let secondBatch = try await remember(ambiguous, on: second)
        let exact = try await hintPreview(1)
        #expect(exact.suggestedAccount?.id == second.id && exact.target == .existing(first.id))
        let repeated = PreviewAccountTitles(exact.targetAccounts, proposed: exact.proposedAccount)
        let previous = try #require(exact.previousFileAccount)
        let suggested = try #require(exact.suggestedAccount)
        #expect(repeated[previous] == titles[first] && repeated[suggested] == titles[second])
        #expect(exact.plan?.account.id == first.id && exact.plan?.hasChanges == false)
        await exact.setTarget(.existing(second.id))
        await exact.confirm()
        #expect(exact.phase == .preview && exact.overlapBlocksImport)
        #expect(try await transactions.transactions(TransactionQuery(accountID: first.id)) == before)
        #expect(try await transactions.transactions(TransactionQuery(accountID: second.id)).count == 1)

        let imports = GRDBImportRepository(database: database)
        await #expect(throws: ImportCommitError.stalePreview) { try await imports.forgetAccountHint(stale) }
        try await imports.rollback(firstBatch)
        #expect(try await hintPreview(3).suggestedAccount?.id == second.id)
        try await imports.rollback(secondBatch)
        let rolledBack = try await hintPreview(4)
        #expect(rolledBack.suggestedAccount == nil && rolledBack.target == .choose)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }

    @Test("Без согласия известна только исходная маска того же формата. Удаление счёта снимает связь")
    func accountHintOrigin() async throws {
        let first = try await hintPreview(1)
        let created = try #require(first.plan?.account)
        #expect(!first.rememberAccount)
        await first.confirm()
        try #require(first.phase == .done(imported: 1))
        let card = try await hintPreview(2)
        #expect(card.target == .existing(created.id) && card.suggestedAccount == nil)
        let statement = try await hintPreview(3, source: .account)
        #expect(statement.target == .choose && statement.suggestedAccount == nil)
        _ = try await remember(statement, on: created)
        try await accounts.delete(created.id)
        let after = try await hintPreview(4, source: .account)
        #expect(after.suggestedAccount == nil && after.target == .new && after.accounts.isEmpty)
    }

    @Test("Устаревшее превью не воскрешает забытую связь и не записывает платёж")
    func staleAccountHint() async throws {
        let account = Account(name: "Счёт", kind: .current, currency: .byn, bankID: hintBank.id)
        try await accounts.save(account)
        _ = try await remember(hintPreview(1), on: account)
        let stale = try await hintPreview(2)
        let other = try await hintPreview(3)
        await other.forgetAccountHint(try #require(other.accountSelection), for: try #require(other.plan?.batchID))
        await stale.confirm()
        guard case .failed = stale.phase else { Issue.record("Подсказка исчезла после превью"); return }
        #expect(stale.plan == nil)
        #expect(try await transactions.transactions(TransactionQuery()).count == 1)
        #expect(try await hintPreview(4).suggestedAccount == nil)
    }

    @Test("Открытие файла извне до первой подписки загружает получателя, включая точный повтор")
    func coldAccountHint() async throws {
        let account = Account(name: "Основной", kind: .current, currency: .byn, bankID: hintBank.id)
        try await accounts.save(account)
        _ = try await remember(hintPreview(1), on: account)
        let hint = AccountHint(maskedNumber: "0042", currency: .byn, source: .card)
        for day in [1, 2] {
            let model = makeModel(FakeParser(bank: hintBank, rows: Self.rows, hint: hint))
            await model.open(try file("Открыть.csv", "Партия \(day)"), source: .openIn)
            #expect(model.phase == .preview && model.target == .existing(account.id))
            #expect(model.suggestedAccount?.id == account.id)
            #expect((model.previousFileAccount != nil) == (day == 1))
            #expect(model.overlapBlocksImport)
        }
    }

    @Test("Новый возможный получатель после превью отменяет автоматический выбор")
    func competingAccountHint() async throws {
        let account = Account(name: "Основной", kind: .current, currency: .byn, bankID: hintBank.id)
        try await accounts.save(account)
        _ = try await remember(hintPreview(1), on: account)
        let stale = try await hintPreview(2)
        #expect(stale.target == .existing(account.id))
        try await accounts.save(Account(name: "Второй", kind: .card, currency: .byn,
                                        bankID: hintBank.id, maskedNumber: "•• 0042"))
        await stale.confirm()
        guard case .failed = stale.phase else { Issue.record("Появился новый получатель"); return }
        let fresh = try await hintPreview(2)
        #expect(fresh.target == .choose && fresh.suggestedAccount?.id == account.id)
        #expect(try await transactions.transactions(TransactionQuery()).count == 1)
    }

    @Test("Возврат на вкладку сохраняет ручной выбор и согласие при перезапуске пересчёта категорий")
    func accountHintAfterTabChange() async throws {
        let original = Account(name: "Первый", kind: .card, currency: .byn, bankID: hintBank.id)
        let selected = Account(name: "Второй", kind: .current, currency: .byn, bankID: hintBank.id)
        try await accounts.save(original)
        try await accounts.save(selected)
        _ = try await remember(hintPreview(1), on: original)
        let gate = PausedCategorizer()
        let model = try await hintPreview(2, categorizer: gate)
        let batch = try #require(model.plan?.batchID)
        await model.setTarget(.existing(selected.id))
        model.setRememberAccount(true, for: selected.id)
        var hidden = try #require(model.categories.all.first { $0.systemKey == "taxi" })
        hidden.isHidden = true
        try await GRDBCategoryRepository(database: database).save(hidden)

        gate.pause = true
        let leaving = Task { await model.observePreviewCategories() }
        try await waitUntil { gate.waiting.count == 1 }
        leaving.cancel()
        let returned = Task { await model.observePreviewCategories() }
        defer { returned.cancel() }
        try await waitUntil { gate.waiting.count == 2 }
        await model.checkAccountSelection(for: batch)
        #expect(model.isPlanning && !model.canConfirm)
        gate.pause = false
        gate.resume()
        await leaving.value
        gate.resume()
        try await waitUntil { !model.isPlanning }
        #expect(gate.cancellations == [true, false])
        #expect(model.plan?.batchID == batch && model.target == .existing(selected.id))
        #expect(model.suggestedAccount?.id == original.id && model.rememberAccount && model.canConfirm)
        await model.confirm()
        #expect(model.phase == .done(imported: 1))
        #expect(try await hintPreview(3).suggestedAccount?.id == selected.id)
    }

    @Test("После возврата на вкладку изменение связи или удаление получателя блокирует старое превью",
          arguments: [false, true])
    func accountHintChangedWhileAway(delete: Bool) async throws {
        let account = Account(name: "Основной", kind: .current, currency: .byn, bankID: hintBank.id)
        try await accounts.save(account)
        _ = try await remember(hintPreview(1), on: account)
        let model = try await hintPreview(2)
        let batch = try #require(model.plan?.batchID)
        if delete {
            try await accounts.delete(account.id)
        } else {
            let shown = try #require(model.accountSelection)
            try await GRDBImportRepository(database: database).forgetAccountHint(shown)
        }
        await model.checkAccountSelection(for: batch)
        guard case .failed = model.phase else { Issue.record("Снимок выбора устарел"); return }
        #expect(model.plan == nil && !model.canConfirm && model.suggestedAccount == nil)
        await model.confirm()
        #expect(try await transactions.transactions(TransactionQuery()).count == (delete ? 0 : 1))
    }

    @Test("Откат точного файла на другой вкладке снимает прежний выбор даже без маски",
          arguments: ["0042", nil] as [String?])
    func accountHintExactFileRolledBack(digits: String?) async throws {
        let account = Account(name: "Счёт", kind: .current, currency: .byn, bankID: hintBank.id)
        try await accounts.save(account)
        let first = try await hintPreview(1, digits: digits)
        await first.setTarget(.existing(account.id))
        let imported = try #require(first.plan?.batchID)
        await first.confirm()
        try #require(first.phase == .done(imported: 1))

        let exact = try await hintPreview(1, digits: digits)
        let batch = try #require(exact.plan?.batchID)
        try #require(exact.previousFileAccount?.id == account.id && exact.suggestedAccount == nil)
        #expect((exact.accountSelection == nil) == (digits == nil))
        let repository = GRDBImportRepository(database: database)
        try await repository.rollback(imported)
        if let selection = exact.accountSelection {
            #expect(try await repository.accountSelection(for: selection.key) == selection)
        }
        await exact.checkAccountSelection(for: batch)
        guard case .failed = exact.phase else { Issue.record("Партия точного файла уже отменена"); return }
        #expect(exact.plan == nil && !exact.canConfirm)
        #expect(try await hintPreview(1, digits: digits).previousFileAccount == nil)
    }

    @Test("После возврата на вкладку проверяется и выбранный вручную счёт без привязки к банку")
    func accountHintManualAccountDeleted() async throws {
        let account = Account(name: "Вручную", kind: .current, currency: .byn)
        try await accounts.save(account)
        let model = try await hintPreview(1)
        await model.setTarget(.existing(account.id))
        try #require(model.canConfirm && !model.canRememberAccount)
        try await accounts.delete(account.id)
        let returned = Task { await model.observeAccounts() }
        defer { returned.cancel() }
        try await waitUntil { model.accounts.isEmpty }
        guard case .failed = model.phase else { Issue.record("Счёт удалён"); return }
        #expect(model.plan == nil && !model.canConfirm)
    }

    @Test("Забыть подсказку можно без выбора получателя. Старый диалог не применяется к другому файлу")
    func forgetAccountHintInPreview() async throws {
        let account = Account(name: "Основной", kind: .card, currency: .byn, bankID: hintBank.id)
        try await accounts.save(account)
        _ = try await remember(hintPreview(1), on: account)
        try await accounts.save(Account(name: "Другой", kind: .card, currency: .byn, bankID: hintBank.id))
        let model = try await hintPreview(2)
        let oldBatch = try #require(model.plan?.batchID)
        let shown = try #require(model.accountSelection)
        await model.open(try file("Ещё.csv", "Партия 3"))
        let current = try #require(model.plan?.batchID)
        try #require(model.accountSelection == shown && current != oldBatch)
        await model.forgetAccountHint(shown, for: oldBatch)
        #expect(model.suggestedAccount?.id == account.id)
        await model.checkAccountSelection(for: current)
        try #require(model.target == .choose && !model.canConfirm)
        await model.forgetAccountHint(shown, for: current)
        #expect(model.phase == .preview && model.target == .choose && model.suggestedAccount == nil)
        await model.checkAccountSelection(for: current)
        #expect(model.phase == .preview && !model.isPlanning)
        model.reset()
        #expect(try await hintPreview(4).suggestedAccount == nil)
        #expect(try await transactions.transactions(TransactionQuery()).count == 1)
    }

    @Test("Смена файла и возврат на вкладку отбрасывают запоздалую ошибку поиска подсказки",
          arguments: [false, true])
    func cancelledAccountHintRead(returning: Bool) async throws {
        let account = Account(name: "Карта", kind: .card, currency: .byn, bankID: hintBank.id)
        try await accounts.save(account)
        _ = try await remember(hintPreview(1), on: account)
        let repository = DelayedHintRepository(database: database)
        let hint = AccountHint(maskedNumber: "0042", currency: .byn, source: .card)
        let parser = FakeParser(bank: hintBank, rows: Self.rows, hint: hint)
        let model = ImportModel(registry: ParserRegistry(parsers: [parser]), accounts: accounts,
                                transactions: transactions, imports: repository,
                                categories: GRDBCategoryRepository(database: database), categorizer: PausedCategorizer())
        let old = try file("Старая.csv", "Старая")
        if returning { await model.open(old) }
        let previous = model.plan?.batchID
        repository.pause = true
        let late = Task {
            if let previous { await model.checkAccountSelection(for: previous) }
            else { await model.open(old) }
        }
        try await waitUntil { repository.waiting != nil }
        #expect(model.isPlanning && !model.canConfirm)
        repository.pause = false
        if let previous {
            late.cancel()
            await model.checkAccountSelection(for: previous)
        } else {
            await model.open(try file("Новая.csv", "Новая"))
        }
        repository.waiting?.resume()
        await late.value
        #expect(repository.cancelled)
        #expect(model.phase == .preview && !model.isPlanning && model.errorMessage == nil)
        #expect(model.fileName == (returning ? "Старая.csv" : "Новая.csv"))
        #expect(model.suggestedAccount?.id == account.id && model.target == .existing(account.id))
    }

    @Test("Копия сохраняет подтверждённую карту с другой маской у ранее созданного счёта")
    func differentAccountHintInBackup() async throws {
        let first = try await hintPreview(1, digits: "1122", source: .account)
        let account = try #require(first.plan?.account)
        await first.confirm()
        try #require(first.phase == .done(imported: 1))
        _ = try await remember(hintPreview(2, digits: "0042"), on: account)
        let backup = GRDBBackupService(database: database)
        let url = folder.appendingPathComponent("prior.sqlite")
        try await backup.exportBackup(to: url)
        let shown = try await hintPreview(3)
        await shown.forgetAccountHint(try #require(shown.accountSelection), for: try #require(shown.plan?.batchID))
        #expect(try await hintPreview(3).suggestedAccount == nil)
        try await backup.restoreBackup(from: url)
        let restored = try await hintPreview(3)
        #expect(restored.suggestedAccount?.id == account.id)
        #expect(restored.suggestedAccount?.maskedNumber == "•• 1122")
        #expect(restored.accountSelection?.key.digits == "0042")
        #expect(try await transactions.transactions(TransactionQuery()).count == 2)
    }

    @Test("Без надёжного ключа даже первый счёт Приорбанка создаётся только по явному выбору",
          arguments: [ImportAccountKey.Source.card, .account])
    func missingPriorbankKey(source: ImportAccountKey.Source) async throws {
        let model = try await hintPreview(1, digits: nil, source: source)
        #expect(model.target == .choose && !model.canConfirm && !model.canRememberAccount)
        await model.confirm()
        try #require(model.phase == .preview)
        await model.setTarget(.new)
        #expect(model.plan?.account.maskedNumber == nil)
        model.setRememberAccount(true, for: try #require(model.plan?.account.id))
        #expect(!model.rememberAccount && model.canConfirm)
        await model.confirm()
        #expect(model.phase == .done(imported: 1))
        let exact = try await hintPreview(1, digits: nil, source: source)
        #expect(exact.previousFileAccount != nil && exact.plan?.duplicates == 1)
        let next = try await hintPreview(2, digits: nil, source: source)
        #expect(next.target == .choose && next.suggestedAccount == nil)
    }

    @Test("Полный номер и некорректная маска не дают подсказки",
          arguments: [nil, "", "123", "12345", "0000000000000042", "•• 0042", "00A2", "００４２"] as [String?])
    func unsafeAccountHint(digits: String?) async throws {
        let account = Account(name: "Счёт", kind: .card, currency: .byn,
                              bankID: hintBank.id, maskedNumber: "•• 0042")
        try await accounts.save(account)
        let model = try await hintPreview(1, digits: digits)
        #expect(model.accountSelection == nil && model.target == .choose && !model.canRememberAccount)
        await model.setTarget(.existing(account.id))
        model.setRememberAccount(true, for: account.id)
        #expect(!model.rememberAccount)
    }
}

/// Ошибка приходит после отмены, когда уже открыто новое превью или снова видна вкладка.
/// Все остальные запросы идут в настоящую синтетическую базу.
@MainActor
private final class DelayedHintRepository: ImportRepository {
    private let base: GRDBImportRepository
    var pause = false
    private(set) var waiting: CheckedContinuation<Void, Never>?
    private(set) var cancelled = false

    init(database: AppDatabase) { base = GRDBImportRepository(database: database) }

    func accountSelection(for key: ImportAccountKey) async throws -> ImportAccountSelection {
        if pause {
            await withCheckedContinuation { waiting = $0 }
            cancelled = Task.isCancelled
            throw CocoaError(.fileReadCorruptFile)
        }
        return try await base.accountSelection(for: key)
    }

    nonisolated func observeBatches() -> AsyncThrowingStream<[ImportBatch], any Error> { base.observeBatches() }
    func fileSnapshot(fileHash: String) async throws -> ImportFileSnapshot {
        try await base.fileSnapshot(fileHash: fileHash)
    }
    func forgetAccountHint(_ selection: ImportAccountSelection) async throws { try await base.forgetAccountHint(selection) }
    func rollback(_ id: UUID) async throws -> [FinanceTransaction] { try await base.rollback(id) }
    func commitImport(
        batch: ImportBatch?, accounts: [Account], transactions: [FinanceTransaction], links: [TransferLink],
        supersededHolds: [FinanceTransaction.ID], snapshot: ImportSnapshot?
    ) async throws {
        try await base.commitImport(batch: batch, accounts: accounts, transactions: transactions, links: links,
                                    supersededHolds: supersededHolds, snapshot: snapshot)
    }
}
