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
        currency: Currency = .byn, bank: BankInfo? = nil
    ) async throws -> ImportModel {
        let row = ParsedRow(bookedAt: Self.day.addingTimeInterval(Double(day * 86_400)),
                            amount: Money(minorUnits: -120, currency: currency), description: "Чай")
        let hint = AccountHint(maskedNumber: digits, currency: currency, source: source)
        let model = makeModel(FakeParser(bank: bank ?? hintBank, rows: [row], hint: hint))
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
        await oldCard.forgetAccountHint(try #require(oldCard.accountSelection))
        #expect(try await hintPreview(9).suggestedAccount == nil)
        let unchanged = try await hintPreview(10, digits: "0088")
        #expect(unchanged.suggestedAccount?.id == original.id && unchanged.accounts == before)
        #expect(try await transactions.transactions(TransactionQuery()).count == 2)
    }

    @Test("Совпадающие маски требуют выбора. Точный файл выше новой связи, замена не переносит платежи")
    func accountHintConflict() async throws {
        let first = Account(name: "Одна", kind: .card, currency: .byn, bankID: hintBank.id, maskedNumber: "•• 0042")
        let second = Account(name: "Другая", kind: .card, currency: .byn, bankID: hintBank.id, maskedNumber: "0042")
        try await accounts.save(first)
        try await accounts.save(second)
        let initial = try await hintPreview(1)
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
        #expect(exact.plan?.hasChanges == false)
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
        await other.forgetAccountHint(try #require(other.accountSelection))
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
