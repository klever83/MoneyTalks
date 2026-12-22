import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    @Test("Повтор выписки сохраняет выбор среди одинаковых списаний, новый платёж на ту же сумму остаётся расходом",
          arguments: [false, true])
    func repeatedChannelImport(transfer: Bool) async throws {
        let payment = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: -750, currency: .byn), description: "MOBILE BANK")
        var earlier = payment
        earlier.bookedAt = Self.day.addingTimeInterval(-32 * 86_400)
        let rows = [earlier, payment, payment]
        let first = makeModel(FakeParser(rows: rows))
        let url = try file("first.csv", "Три платежа")
        await first.open(url)
        await first.confirm()
        try #require(first.phase == .done(imported: 3))

        let saved = try await transactions.transactions(TransactionQuery())
        let channel = try #require(QuickReview.channelGroups(saved).first)
        let list = channel.paymentList(in: .frequent)
        let group = try #require(list.groups.values.first)
        let accountID = try #require(saved.first?.accountID)
        let key = ImportDeduplicator.fingerprint(for: payment, accountID: accountID, occurrence: 1)
        let excluded = try #require(saved.first { $0.fingerprint == key })
        var ids = Set<FinanceTransaction.ID>()
        group.setSelected(true, in: &ids)
        ids.remove(excluded.id)
        let selected = try #require(channel.selecting(ids))
        try #require(selected.transactions.count == 2)
        let gifts = FinanceCategory.systemID(for: "gifts")
        let answer: QuickReview.ChannelAnswer = transfer ? .ownTransfer : .expense(gifts)
        let updated = selected.transactions.map(answer.applying)
        try await transactions.saveReview(updated, replacing: selected.transactions, rule: nil)

        var later = payment
        later.bookedAt = Self.day.addingTimeInterval(32 * 86_400)
        let next = makeModel(FakeParser(rows: rows + [later]))
        let observing = Task { await next.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { next.accounts.count == 1 }
        let extended = try file("next.csv", "Те же три платежа и один новый")
        await next.open(extended)
        let plan = try #require(next.plan)
        try #require(plan.duplicates == 3 && plan.newTransactions.count == 1)
        let new = try #require(plan.newTransactions.first)
        #expect(new.accountID == accountID && new.bookedAt == later.bookedAt)
        #expect(new.kind == .expense && new.categoryID == nil && !new.categoryLocked)
        #expect(plan.links.isEmpty)
        await next.confirm()
        try #require(next.phase == .done(imported: 1))
        await next.open(extended)
        #expect(next.plan?.duplicates == 4 && next.plan?.newTransactions.isEmpty == true)
        let final = try await transactions.transactions(TransactionQuery())
        #expect(final.count == 4)
        for id in ids {
            let item = try #require(final.first { $0.id == id })
            #expect(item.kind == (transfer ? .transfer : .expense))
            #expect(item.categoryID == (transfer ? nil : gifts))
            #expect(item.categoryLocked == !transfer && item.transferPairID == nil)
        }
        let remaining = try #require(QuickReview.channelGroups(final).first)
        #expect(Set(remaining.transactions.map(\.id)) == [excluded.id, new.id])
        #expect(try await GRDBCategoryRuleRepository(database: database).rules().isEmpty)
    }
}
