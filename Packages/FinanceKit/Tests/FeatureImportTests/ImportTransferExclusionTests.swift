import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    /// Запускаем настоящий пересчёт справочника и ждём публикации нового плана.
    private func hideTransferCategory(_ key: String, in model: ImportModel) async throws {
        var category = try #require(model.categories.all.first { $0.systemKey == key && !$0.isHidden })
        category.isHidden = true
        try await GRDBCategoryRepository(database: database).save(category)
        let observer = Task { await model.observePreviewCategories() }
        defer { observer.cancel() }
        try await waitUntil {
            model.phase != .preview || model.categories.all.contains { $0.id == category.id && $0.isHidden }
        }
        try #require(model.phase == .preview && model.canConfirm)
    }

    /// Проверяем итог аналитики за все дни, включая операции на соседних счетах.
    private func checkTransferTotals(_ minorUnits: Int64) async throws {
        let period = DateInterval(start: Self.day, duration: 6 * 86_400)
        let analytics = GRDBAnalyticsRepository(database: database)
        var summaries = analytics.observeSummaries([period], convertingTo: nil).makeAsyncIterator()
        let summary = try #require(try await summaries.next()?.first)
        let totals = try #require(summary.incomeExpense(in: .byn))
        #expect(totals.expense.minorUnits == minorUnits && totals.income.minorUnits == minorUnits)
    }

    @Test("Скрытие первой категории не отдаёт другой паре ни одну сторону снятой связи",
          arguments: [false, true], [2, 3])
    func transferExclusionHiddenCategory(incoming: Bool, count: Int) async throws {
        let amount = Money(minorUnits: incoming ? 10_000 : -10_000, currency: .byn)
        let rows = (0..<count).map {
            ParsedRow(bookedAt: Self.day.addingTimeInterval(TimeInterval($0 * 900)),
                      amount: amount, description: "Перевод P2P")
        }
        let model = makeModel(FakeParser(rows: rows))
        await model.open(try file())
        let plan = try #require(model.plan)
        let first = try #require(plan.newTransactions.first)
        let key = incoming ? "salary" : "gifts"
        model.setCategory(FinanceCategory.systemID(for: key), for: first.id)
        let card = Account(name: "Банк Б", kind: .card, currency: .byn)
        try await accounts.save(card)
        let partners = (0..<count).map {
            FinanceTransaction(accountID: card.id, bookedAt: Self.day.addingTimeInterval(TimeInterval($0 * 3_600)),
                               amount: amount.negated, merchantRaw: "Перевод P2P", source: .manual)
        }
        try await transactions.save(partners)
        let before = Set(try await transactions.transactions(TransactionQuery()))
        try await hideTransferCategory("taxi", in: model)
        let links = try #require(model.plan?.links)
        try #require(links.count == count - 1)
        if count == 2 {
            let second = plan.newTransactions[1]
            #expect(links[0].outgoing.id == (incoming ? partners[0].id : second.id))
            #expect(links[0].incoming.id == (incoming ? second.id : partners[0].id))
        }
        for link in links { await model.setIncluded(false, link: link) }
        try #require(model.plan?.links.allSatisfy(\.isExcluded) == true)

        try await hideTransferCategory(key, in: model)
        let refreshed = try #require(model.plan)
        #expect(Set(refreshed.links.map(\.id)) == Set(links.map(\.id)))
        #expect(refreshed.links.allSatisfy(\.isExcluded) && refreshed.transferLinks.isEmpty)
        #expect(refreshed.newTransactions.allSatisfy { $0.kind == first.kind && !$0.categoryLocked })
        #expect(refreshed.newTransactions.first?.categoryID != FinanceCategory.systemID(for: key))
        await model.confirm()
        try #require(model.phase == .done(imported: count))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 2 * count && saved.allSatisfy { $0.transferPairID == nil })
        #expect(before.isSubset(of: saved))
        try await checkTransferTotals(Int64(count) * 10_000)
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        #expect(Set(try await transactions.transactions(TransactionQuery())) == before)
    }

    /// Пара 4–5 ближе, чем обе возможности для операции 3-го числа. Отказ от неё
    /// не должен менять состав доступных сторон между превью и транзакцией записи.
    private func overlappingTransferPreview(incoming: Bool) async throws -> (ImportModel, ImportLink, ImportLink) {
        let first = Money(minorUnits: incoming ? 10_000 : -10_000, currency: .byn)
        let second = Account(name: "Банк Б", kind: .card, currency: .byn)
        let third = Account(name: "Банк В", kind: .card, currency: .byn)
        try await accounts.save(second)
        try await accounts.save(third)
        let partner = FinanceTransaction(accountID: second.id, bookedAt: Self.day.addingTimeInterval(2 * 86_400),
                                         amount: first.negated, merchantRaw: "Перевод P2P", source: .manual)
        let rival = FinanceTransaction(accountID: third.id, bookedAt: Self.day.addingTimeInterval(4 * 86_400),
                                       amount: first, merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([partner, rival])
        let model = makeModel(FakeParser(rows: [
            ParsedRow(bookedAt: Self.day, amount: first, description: "Перевод P2P"),
            ParsedRow(bookedAt: Self.day.addingTimeInterval(3 * 86_400), amount: first.negated, description: "Перевод P2P")
        ]))
        await model.open(try file())
        let plan = try #require(model.plan)
        let accepted = try #require(plan.links.first { $0.outgoing.id == partner.id || $0.incoming.id == partner.id })
        let excluded = try #require(plan.links.first { $0.outgoing.id == rival.id || $0.incoming.id == rival.id })
        await model.setIncluded(false, link: excluded)
        try #require(model.plan?.transferLinks.map(\.pairID) == [accepted.id])
        return (model, accepted, excluded)
    }

    enum ExcludedCategoryChoice: CaseIterable { case category, cleared, refreshed, hidden }

    @Test("Снятая пара и выбор категории одинаково учитываются при пересчёте и записи",
          arguments: [false, true], ExcludedCategoryChoice.allCases)
    func transferExclusionConsistentCommit(incoming: Bool, choice: ExcludedCategoryChoice) async throws {
        let (model, accepted, excluded) = try await overlappingTransferPreview(incoming: incoming)
        let plan = try #require(model.plan)
        let edited = incoming ? excluded.outgoing : excluded.incoming
        let key = incoming ? "gifts" : "salary"
        let category = choice == .cleared ? nil : FinanceCategory.systemID(for: key)
        model.setCategory(category, for: edited.id)
        if choice == .refreshed { try await hideTransferCategory("taxi", in: model) }
        if choice == .hidden { try await hideTransferCategory(key, in: model) }
        let refreshed = try #require(model.plan)
        try #require(refreshed.links.filter(\.isExcluded).map(\.id) == [excluded.id])
        try #require(refreshed.transferLinks.map(\.pairID) == [accepted.id])
        let expected = try #require(refreshed.newTransactions.first { $0.id == edited.id })
        #expect(expected.categoryLocked == (choice != .hidden))
        if choice != .hidden { #expect(expected.categoryID == category) }
        let before = try await transactions.transactions(TransactionQuery())
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 4 && saved.filter { $0.transferPairID == accepted.id }.count == 2)
        let actual = try #require(saved.first { $0.id == edited.id })
        #expect(actual.kind == expected.kind && actual.transferPairID == nil)
        #expect(actual.categoryLocked == expected.categoryLocked && actual.categoryID == expected.categoryID)
        #expect(!saved.contains { $0.transferPairID == excluded.id })
        try await checkTransferTotals(10_000)
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        let remaining = try await transactions.transactions(TransactionQuery())
        #expect(Set(remaining.map(\.id)) == Set(before.map(\.id)))
        #expect(remaining.allSatisfy { $0.transferPairID == nil })
    }

    enum HistoryAfterExclusion: CaseIterable { case unrelated, competitor, editedSide }

    @Test("Исключение относится только к исходной операции и не скрывает реального конкурента",
          arguments: [false, true], HistoryAfterExclusion.allCases)
    func transferExclusionHistory(incoming: Bool, change: HistoryAfterExclusion) async throws {
        let (model, accepted, excluded) = try await overlappingTransferPreview(incoming: incoming)
        let plan = try #require(model.plan)
        let edited = incoming ? excluded.outgoing : excluded.incoming
        model.setCategory(nil, for: edited.id)
        let original = incoming ? excluded.incoming : excluded.outgoing
        if change == .editedSide {
            // Тот же ID, но время теперь ближе к сохранённой стороне принятой пары.
            var changed = original
            changed.bookedAt.addTimeInterval(-120)
            try await transactions.save([changed])
        } else {
            let other = Account(name: "Банк Г", kind: .card, currency: .byn)
            try await accounts.save(other)
            var extra = FinanceTransaction(accountID: other.id, bookedAt: Self.day, amount: original.amount,
                                           merchantRaw: "Перевод P2P", source: .manual)
            if change == .unrelated { extra.amount.minorUnits += 1 }
            try await transactions.save([extra])
        }
        let before = try await transactions.transactions(TransactionQuery())
        await model.confirm()
        let saved = try await transactions.transactions(TransactionQuery())
        if change == .unrelated {
            try #require(model.phase == .done(imported: 2))
            #expect(saved.filter { $0.transferPairID == accepted.id }.count == 2)
            #expect(saved.first { $0.id == original.id } == original)
        } else {
            #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
            #expect(saved == before)
            var balances = accounts.observeBalances().makeAsyncIterator()
            #expect(try await balances.next()?[plan.account.id] == nil)
        }
    }

    @Test("Явный возврат снятой связи не разрешает подмену её стороны более близкой",
          arguments: [false, true])
    func transferExclusionRestore(incoming: Bool) async throws {
        let amount = Money(minorUnits: incoming ? 10_000 : -10_000, currency: .byn)
        let other = Account(name: "Банк Б", kind: .card, currency: .byn)
        try await accounts.save(other)
        let partner = FinanceTransaction(accountID: other.id, bookedAt: Self.day.addingTimeInterval(900),
                                         amount: amount.negated, merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([partner])
        let row = ParsedRow(bookedAt: Self.day, amount: amount, description: "Перевод P2P")
        let model = makeModel(FakeParser(rows: [row]))
        await model.open(try file())
        let link = try #require(model.plan?.links.first)
        await model.setIncluded(false, link: link)
        let replacement = FinanceTransaction(accountID: other.id, bookedAt: Self.day,
                                             amount: amount.negated, merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([replacement])
        let before = try await transactions.transactions(TransactionQuery())
        await model.setIncluded(true, link: link)
        #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
        #expect(!model.canConfirm)
        await model.confirm()
        #expect(try await transactions.transactions(TransactionQuery()) == before)
    }

    @Test("Снятие нескольких внутренних пар сохраняет ручные ответы при возврате только одной связи")
    func transferExclusionMultipleSides() async throws {
        let rows = [0, 900, 1_800].flatMap { time in
            [Int64(-10_000), 10_000].map {
                ParsedRow(bookedAt: Self.day.addingTimeInterval(TimeInterval(time)),
                          amount: Money(minorUnits: $0, currency: .byn), description: "Перевод 123456")
            }
        }
        let model = makeModel(FakeParser(rows: rows))
        await model.open(try file())
        let plan = try #require(model.plan)
        try #require(plan.links.count == 3)
        let salary = FinanceCategory.systemID(for: "salary")
        for link in plan.links {
            await model.setIncluded(false, link: link)
            model.setCategory(nil, for: link.outgoing.id)
            model.setCategory(salary, for: link.incoming.id)
        }
        try await hideTransferCategory("salary", in: model)
        await model.setIncluded(true, link: plan.links[1])
        let refreshed = try #require(model.plan)
        #expect(refreshed.links.filter { !$0.isExcluded }.map(\.id) == [plan.links[1].id])
        #expect(refreshed.links.filter(\.isExcluded).count == 2)
        await model.confirm()
        try #require(model.phase == .done(imported: 6))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.filter { $0.transferPairID == plan.links[1].id && !$0.categoryLocked }.count == 2)
        #expect(saved.filter { $0.kind == .expense && $0.categoryLocked && $0.categoryID == nil }.count == 2)
        #expect(saved.filter { $0.kind == .income && !$0.categoryLocked && $0.categoryID != salary }.count == 2)
        try await checkTransferTotals(20_000)
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }
}
