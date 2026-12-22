import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    private static let reviewPeriod = DateInterval(start: day.addingTimeInterval(-86_400), duration: 45 * 86_400)
    private static let reviewHold = ParsedRow(
        bookedAt: day, amount: Money(minorUnits: -3_510, currency: .byn),
        originalAmount: Money(minorUnits: -1_000, currency: .eur), description: "LUNA", mcc: 5812, isPending: true
    )
    private static let reviewPosting = ParsedRow(
        bookedAt: day.addingTimeInterval(86_400), amount: Money(minorUnits: -3_498, currency: .byn),
        originalAmount: Money(minorUnits: -1_000, currency: .eur), description: "LU NA", mcc: 5812
    )

    /// Для настоящего повтора используем тот же файл, включая хеш. Если он уже
    /// известен, заново выбираем этот счёт, как при открытии из истории.
    private func reviewPreview(
        _ rows: [ParsedRow], account: Account.ID? = nil, warnings: [ParseWarning] = [], name: String = "Проведение"
    ) async throws -> ImportModel {
        let parser = FakeParser(rows: rows, period: Self.reviewPeriod, warnings: warnings)
        let model = makeModel(parser, categorizer: RuleBasedTransactionCategorizer(
            repository: GRDBCategoryRuleRepository(database: database), builtIn: []
        ))
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        if let account { try await waitUntil { model.accounts.contains { $0.id == account } } }
        await model.open(try file(name + ".csv", name))
        try #require(model.phase == .preview)
        if let account { await model.setTarget(.existing(account)) }
        return model
    }

    private func reviewHistory(_ rows: [ParsedRow]) async throws -> [FinanceTransaction] {
        let start = try await reviewPreview(rows, name: "В обработке")
        await start.confirm()
        try #require(start.phase == .done(imported: rows.count))
        var saved = try await transactions.transactions(TransactionQuery()).sorted { $0.bookedAt < $1.bookedAt }
        for index in saved.indices {
            saved[index].note = "Бронь \(index + 1)"
            saved[index].categoryID = FinanceCategory.systemID(for: index == 0 ? "gifts" : "travel")
            saved[index].categoryLocked = true
        }
        try await transactions.save(saved)
        return try await transactions.transactions(TransactionQuery()).sorted { $0.bookedAt < $1.bookedAt }
    }

    @Test("Сверка по курсу сохраняет решение только у выбранного платежа, поддерживает повтор и откат",
          arguments: [false, true], [false, true])
    func manualHoldRepeat(same: Bool, channel: Bool) async throws {
        var pending = Self.reviewHold
        var posted = Self.reviewPosting
        if channel {
            pending.description = "MOBILE BANK BLR, MINSK"
            posted.description = pending.description
        }
        let hold = try #require(try await reviewHistory([pending]).first)
        let model = try await reviewPreview([posted], account: hold.accountID)
        let review = try #require(model.plan?.holdReview)
        let row = try #require(review.rows.first)
        #expect(row.position == 1 && row.candidates == [hold])
        #expect(row.posted.originalAmount == hold.originalAmount && row.posted.amount == posted.amount)
        #expect(row.posted.bookedAt == posted.bookedAt)
        #expect(review.choices.isEmpty && !model.canConfirm)
        #expect(model.plan?.statement.warnings.contains { $0.reason == .ambiguousHolds(count: 1) } == true)
        await model.confirm()
        #expect(try await transactions.transactions(TransactionQuery()) == [hold])
        await model.chooseHold(row.id, decision: same ? .same(hold.id) : .separate, reviewID: review.id)
        let plan = try #require(model.plan)
        let entry = try #require(plan.newTransactions.first)
        try #require(model.canConfirm && entry.id == row.id)
        #expect(plan.cancelledHolds.isEmpty && plan.statement.warnings.isEmpty)
        #expect(plan.supersededHolds == (same ? [hold.id] : []))
        #expect(entry.note == (same ? hold.note : ""))
        #expect(entry.categoryID == (same ? hold.categoryID : nil))
        #expect(entry.categoryLocked == same)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let actual = try await transactions.transactions(TransactionQuery())
        #expect(actual.count == (same ? 1 : 2))
        #expect(actual.contains(hold) == !same)
        let saved = try #require(actual.first { !$0.isPending })
        #expect(saved.note == entry.note && saved.categoryID == entry.categoryID)
        #expect(try await GRDBCategoryRuleRepository(database: database).rules().isEmpty)
        let again = try await reviewPreview([posted], account: hold.accountID)
        #expect(again.plan?.newTransactions.isEmpty == true && again.plan?.cancelledHolds.isEmpty == true)
        #expect(again.plan?.holdReview == nil && !again.canConfirm)
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        let restored = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(restored.isPending && restored.note == hold.note && restored.id == hold.id)
        let afterRollback = try await reviewPreview([posted], account: hold.accountID)
        #expect(afterRollback.plan?.holdReview?.choices.isEmpty == true)
        #expect(!afterRollback.canConfirm)
    }

    @Test("Смена ответа по холду снимает прежний отказ от пары и возвращает его собственную категорию",
          arguments: [false, true], [false, true])
    func manualHoldAfterTransfer(switchAccount: Bool, decline: Bool) async throws {
        var pending = Self.reviewHold
        var posted = Self.reviewPosting
        pending.description = "Перевод P2P"
        posted.description = "Перевод P2P"
        pending.mcc = 4829
        posted.mcc = 4829
        let hold = try #require(try await reviewHistory([pending]).first)
        let other = Account(name: "Другой банк", kind: .card, currency: .byn)
        try await accounts.save(other)
        let counterpart = FinanceTransaction(accountID: other.id, bookedAt: posted.bookedAt,
                                             amount: posted.amount.negated, merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([counterpart])
        let model = try await reviewPreview([posted], account: hold.accountID)
        let review = try #require(model.plan?.holdReview)
        let row = try #require(review.rows.first)
        await model.chooseHold(row.id, decision: .separate, reviewID: review.id)
        let link = try #require(model.plan?.links.first)
        try #require(link.incoming.id == counterpart.id && link.outgoing.id == row.id)
        if decline {
            await model.setIncluded(false, link: link)
            model.setCategory(FinanceCategory.systemID(for: "taxi"), for: row.id)
        }
        if switchAccount {
            await model.setTarget(.new)
            await model.setTarget(.existing(hold.accountID))
        } else {
            let current = try #require(model.plan?.holdReview)
            await model.chooseHold(row.id, decision: nil, reviewID: current.id)
        }
        let fresh = try #require(model.plan?.holdReview)
        try #require(model.phase == .preview && fresh.choices.isEmpty && !model.canConfirm)
        await model.chooseHold(row.id, decision: .same(hold.id), reviewID: fresh.id)
        let plan = try #require(model.plan)
        #expect(plan.links.isEmpty && plan.transferLinks.isEmpty)
        #expect(plan.newTransactions.first?.categoryID == hold.categoryID)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let live = try await transactions.transactions(TransactionQuery())
        #expect(live.count == 2 && live.allSatisfy { $0.transferPairID == nil })
        #expect(live.first { $0.id == row.id }?.note == hold.note)
        let again = try await reviewPreview([posted], account: hold.accountID)
        #expect(again.plan?.duplicates == 1 && !again.canConfirm)
    }

    @Test("Общая блокировка не назначается сразу двум одинаковым платежам")
    func manualHoldShared() async throws {
        let hold = try #require(try await reviewHistory([Self.reviewHold]).first)
        let rows = [Self.reviewPosting, Self.reviewPosting]
        let model = try await reviewPreview(rows, account: hold.accountID)
        let first = try #require(model.plan?.holdReview)
        try #require(first.rows.count == 2)
        let a = first.rows[0].id
        let b = first.rows[1].id
        #expect(a != b && first.rows.map(\.position) == [1, 2])
        await model.chooseHold(b, decision: .same(hold.id), reviewID: first.id)
        let next = try #require(model.plan?.holdReview)
        #expect(next.choices == [b: .same(hold.id)] && next.needsMoreChoices)
        #expect(!model.canConfirm && !next.canUse(hold: hold.id, for: a))
        await model.chooseHold(a, decision: .same(hold.id), reviewID: next.id)
        #expect(model.plan?.holdReview?.id == next.id)
        await model.chooseHold(a, decision: .separate, reviewID: first.id)
        #expect(!model.canConfirm)
        await model.chooseHold(a, decision: .separate, reviewID: next.id)
        try #require(model.canConfirm)
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let result = try await transactions.transactions(TransactionQuery())
        #expect(result.count == 2 && result.allSatisfy { !$0.isPending })
        #expect(result.first { $0.id == b }?.note == hold.note)
        #expect(result.first { $0.id == a }?.note == "")
        let repeatModel = try await reviewPreview(rows, account: hold.accountID)
        #expect(!repeatModel.canConfirm && repeatModel.plan?.newTransactions.isEmpty == true)
    }

    @Test("Смена холда, отмена и смена счёта очищают зависимые ответы")
    func manualHoldReset() async throws {
        var second = Self.reviewHold
        second.bookedAt.addTimeInterval(3_600)
        var other = Self.reviewHold
        other.originalAmount = Money(minorUnits: -1_000, currency: .usd)
        other.bookedAt.addTimeInterval(7_200)
        let history = try await reviewHistory([Self.reviewHold, second, other])
        let first = history[0]
        let next = history[1]
        // Независимый долларовый холд банк всё ещё показывает в обработке.
        let model = try await reviewPreview([other, Self.reviewPosting], account: first.accountID)
        let review = try #require(model.plan?.holdReview)
        let row = try #require(review.rows.first)
        #expect(row.candidates == [first, next])
        await model.chooseHold(row.id, decision: .same(history[2].id), reviewID: review.id)
        #expect(model.plan?.holdReview?.id == review.id)
        await model.chooseHold(row.id, decision: .same(first.id), reviewID: review.id)
        let taxi = FinanceCategory.systemID(for: "taxi")
        model.setCategory(taxi, for: row.id)
        #expect(model.plan?.newTransactions.first?.categoryID == taxi)
        let edited = try #require(model.plan?.holdReview)
        await model.chooseHold(row.id, decision: .same(next.id), reviewID: edited.id)
        #expect(model.plan?.newTransactions.first?.categoryID == next.categoryID)
        #expect(model.plan?.newTransactions.first?.note == next.note)
        let changed = try #require(model.plan?.holdReview)
        await model.chooseHold(row.id, decision: nil, reviewID: changed.id)
        #expect(model.plan?.supersededHolds.isEmpty == true && model.plan?.newTransactions.isEmpty == true)
        let empty = try #require(model.plan?.holdReview)
        await model.chooseHold(row.id, decision: .separate, reviewID: empty.id)
        #expect(model.plan?.newTransactions.first?.categoryID == nil)
        await model.setTarget(.new)
        #expect(model.plan?.holdReview == nil)
        await model.setTarget(.existing(first.accountID))
        #expect(model.plan?.holdReview?.choices.isEmpty == true)
        await model.chooseHold(row.id, decision: .same(first.id), reviewID: review.id)
        #expect(model.plan?.holdReview?.choices.isEmpty == true)
        #expect(try await transactions.transactions(TransactionQuery()).count == 3)
    }

    @Test("При изменении другого кандидата запись по старому списку не проходит", arguments: [false, true])
    func manualHoldStale(duringReplan: Bool) async throws {
        var second = Self.reviewHold
        second.bookedAt.addTimeInterval(60)
        let history = try await reviewHistory([Self.reviewHold, second])
        let model = try await reviewPreview([Self.reviewPosting], account: history[0].accountID)
        let review = try #require(model.plan?.holdReview)
        let row = try #require(review.rows.first)
        await model.chooseHold(row.id, decision: .same(history[0].id), reviewID: review.id)
        try #require(model.canConfirm)
        var latest = history[1]
        latest.note = "Бронь изменена"
        try await transactions.save([latest])
        if duringReplan {
            let current = try #require(model.plan?.holdReview)
            await model.chooseHold(row.id, decision: .separate, reviewID: current.id)
        }
        await model.confirm()
        #expect(!model.canConfirm)
        let result = try await transactions.transactions(TransactionQuery())
        #expect(result.count == 2 && result.allSatisfy(\.isPending))
        #expect(result.contains { $0.note == latest.note })
    }

    @Test("Неполная выписка не позволяет вручную провести или снять старый холд")
    func manualHoldIncomplete() async throws {
        let hold = try #require(try await reviewHistory([Self.reviewHold]).first)
        let model = try await reviewPreview([Self.reviewPosting], account: hold.accountID,
                                            warnings: [ParseWarning(reason: .unreadableAmount)])
        #expect(model.plan?.holdReview == nil && model.plan?.supersededHolds.isEmpty == true)
        #expect(model.plan?.statement.warnings.contains { $0.reason == .deferredHolds(count: 1) } == true)
        #expect(!model.canConfirm)
    }

    @Test("Скрытая категория сохраняется только с исходным платежом", arguments: [false, true])
    func manualHoldHidden(same: Bool) async throws {
        let hold = try #require(try await reviewHistory([Self.reviewHold]).first)
        let catalog = GRDBCategoryRepository(database: database)
        let categories = try await catalog.categories()
        var hidden = try #require(categories.first { $0.id == hold.categoryID })
        hidden.isHidden = true
        try await catalog.save(hidden)
        let model = try await reviewPreview([Self.reviewPosting], account: hold.accountID)
        let review = try #require(model.plan?.holdReview)
        let id = try #require(review.rows.first?.id)
        let choice: HoldDecision = same ? .same(hold.id) : .separate
        await model.chooseHold(id, decision: choice, reviewID: review.id)
        let chosen = try #require(model.plan?.newTransactions.first)
        #expect(chosen.categoryID == (same ? hold.categoryID : nil))
        var taxi = try #require(categories.first { $0.systemKey == "taxi" })
        model.setCategory(taxi.id, for: id)
        #expect(model.plan?.newTransactions.first?.categoryID == taxi.id)
        // Изменение между выбором и подтверждением требует нового согласия.
        taxi.isHidden = true
        try await catalog.save(taxi)
        await model.confirm()
        #expect(try await transactions.transactions(TransactionQuery()) == [hold])
        try #require(model.phase == .preview && model.plan?.holdReview?.choices == [id: choice])
        let updated = try #require(model.plan?.newTransactions.first)
        #expect(updated.categoryID == chosen.categoryID && updated.categoryLocked == chosen.categoryLocked)
        #expect(updated.note == chosen.note)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let posted = try #require(try await transactions.transactions(TransactionQuery()).first { !$0.isPending })
        #expect(posted.categoryID == chosen.categoryID && posted.note == chosen.note)
    }

    @Test("Отложенный платёж можно сверить после сохранения других строк этой же выписки",
          arguments: [false, true])
    func manualHoldLater(reverse: Bool) async throws {
        let hold = try #require(try await reviewHistory([Self.reviewHold]).first)
        var rows = [Self.reviewPosting, Self.rows[0]]
        if reverse { rows.reverse() }
        let model = try await reviewPreview(rows, account: hold.accountID)
        let deferred = try #require(model.plan?.holdReview?.rows.first)
        #expect(deferred.position == (reverse ? 2 : 1))
        #expect(model.plan?.newTransactions.map(\.merchantRaw) == [Self.rows[0].description])
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.contains(hold) && saved.count == 2)
        let next = try await reviewPreview(rows, account: hold.accountID)
        let review = try #require(next.plan?.holdReview)
        let target = try #require(review.rows.first)
        #expect(target.position == deferred.position && next.plan?.duplicates == 1)
        #expect(review.choices.isEmpty && !next.canConfirm)
        await next.chooseHold(target.id, decision: .same(hold.id), reviewID: review.id)
        await next.confirm()
        try #require(next.phase == .done(imported: 1))
        let posted = try await transactions.transactions(TransactionQuery())
        #expect(posted.count == 2 && posted.allSatisfy { !$0.isPending })
        #expect(posted.first { $0.id == target.id }?.note == hold.note)
        let repeatModel = try await reviewPreview(rows, account: hold.accountID)
        #expect(!repeatModel.canConfirm && repeatModel.plan?.duplicates == 2)
    }

    @Test("Пропуск одного из одинаковых списаний не назначает ему ответ соседа",
          arguments: [0, 1], [false, true])
    func manualHoldOnlyOneSeparate(index: Int, sameName: Bool) async throws {
        let hold = try #require(try await reviewHistory([Self.reviewHold]).first)
        var posted = Self.reviewPosting
        if sameName { posted.description = Self.reviewHold.description }
        let rows = [posted, posted]
        let model = try await reviewPreview(rows, account: hold.accountID)
        let review = try #require(model.plan?.holdReview)
        try #require(review.rows.count == 2)
        await model.chooseHold(review.rows[index].id, decision: .separate, reviewID: review.id)
        #expect(model.canConfirm && model.plan?.newTransactions.count == 1)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let next = try await reviewPreview(rows, account: hold.accountID)
        let second = try #require(next.plan?.holdReview)
        let remaining = try #require(second.rows.first)
        #expect(remaining.position == (index == 0 ? 2 : 1))
        #expect(second.rows.count == 1 && second.choices.isEmpty && !next.canConfirm)
        await next.chooseHold(remaining.id, decision: .same(hold.id), reviewID: second.id)
        await next.confirm()
        try #require(next.phase == .done(imported: 1))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 2 && saved.allSatisfy { !$0.isPending })
        #expect(saved.first { $0.id == remaining.id }?.note == hold.note)
        #expect(saved.filter { $0.note.isEmpty }.count == 1)
    }
}
