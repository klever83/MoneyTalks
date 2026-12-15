import Categorization
import Domain
@testable import FeatureTransactions
import Foundation
import Testing

extension TransactionsViewModelTests {
    @Test("Сортировка и редактирование проведения не превращают исходный канал в продавца")
    func channelDraftAndOrder() async throws {
        let account = try await cardAccount()
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        func payment(_ suffix: String, _ amount: Int64, _ offset: TimeInterval) -> FinanceTransaction {
            var hold = imported("Оплата картой INTERNET " + suffix, account: account, minor: amount)
            hold.isPending = true
            var posted = imported("Оплатакартой INTERNET " + suffix, account: account, minor: amount)
            posted.bookedAt = date.addingTimeInterval(offset)
            posted.retainChannel(from: hold)
            return posted
        }
        let large = payment("123", -1250, 0)
        let recent = payment("456", -350, 60)
        try await transactions.save([large, recent])
        let rows = try await transactions.transactions(TransactionQuery())
        let group = try #require(QuickReview.channelGroups(rows).first)
        #expect(group.payments(in: .newest).map(\.id) == [recent.id, large.id])
        let sorted = group.payments(in: .largest)
        try #require(sorted.map(\.id) == [large.id, recent.id])
        let selection = try #require(group.selecting([large.id]))
        #expect(selection.transactions == [sorted[0]])

        var draft = TransactionDetailView.Draft(sorted[0], account: account)
        draft.note = "Разовый платёж"
        draft.selectCategory(gifts)
        let edited = try #require(draft.applied())
        let offer = try await model.save(edited, original: draft.original, account: account)
        #expect(offer == nil)
        let saved = try await stored(large)
        #expect(saved.note == draft.note && saved.categoryLocked && saved.categoryID == gifts)
        #expect(AlwaysRule.merchantKey(for: saved) == nil)
        #expect(try await stored(recent) == sorted[1])

        var clear = TransactionDetailView.Draft(saved, account: account)
        clear.selectCategory(nil)
        _ = try await model.save(try #require(clear.applied()), original: saved, account: account)
        let cleared = try await stored(large)
        #expect(cleared.categoryID == nil && cleared.categoryLocked && !cleared.canLinkAutomatically)
        #expect(AlwaysRule.merchantKey(for: cleared) == nil)
        #expect(try await rules.rules().isEmpty)
    }
}
