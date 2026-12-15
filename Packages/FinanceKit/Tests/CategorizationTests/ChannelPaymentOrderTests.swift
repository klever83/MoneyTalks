import Categorization
import Domain
import Foundation
import Testing

extension QuickReviewTests {
    @Test("Сначала крупные внутри валюты, при равных суммах сохраняется порядок по дате и ID")
    func channelCurrencies() throws {
        let earlier = transaction("MOBILE BANK", minor: -400) { $0.bookedAt = now.addingTimeInterval(-30) }
        let sameDate = [transaction("MOBILE BANK", minor: -400), transaction("MOBILE BANK", minor: -400)]
        let tie = sameDate.sorted { $0.id.description < $1.id.description }
        let tiny = transaction("MOBILE BANK", minor: -5) { $0.bookedAt = now.addingTimeInterval(30) }
        let thousandths = transaction("MOBILE BANK", minor: -900) {
            $0.amount.currency = Currency(code: "BYN", minorUnitDigits: 3)
        }
        let usd = transaction("MOBILE BANK", minor: -99_000) { $0.amount.currency = .usd }
        let usdSmall = transaction("MOBILE BANK", minor: -98_000) { $0.amount.currency = .usd }
        let items = [earlier, tie[1], tiny, usdSmall, thousandths, usd, tie[0]]
        let group = try #require(QuickReview.channelGroups(items).first)
        #expect(group.payments(in: .newest).first?.id == tiny.id)
        let expected = tie + [earlier, tiny, thousandths, usd, usdSmall]
        #expect(group.payments(in: .largest).map(\.id) == expected.map(\.id))
        let reverse = try #require(QuickReview.channelGroups(Array(items.reversed())).first)
        #expect(reverse.payments(in: .largest).map(\.id) == expected.map(\.id))
        #expect(group.payments(in: .newest).map(\.id) == group.transactions.map(\.id))
    }

    @Test("Все 230 строк доступны, ответы и сумма выбора остаются с теми же платежами")
    func channelLargeHistory() throws {
        var items: [FinanceTransaction] = []
        for i in 1...230 {
            items.append(transaction("MOBILE BANK", minor: -Int64(i)) {
                $0.bookedAt = now.addingTimeInterval(-Double(i))
            })
        }
        let group = try #require(QuickReview.channelGroups(items).first)
        let latest = try #require(group.payments(in: .newest).first)
        let biggest = try #require(group.payments(in: .largest).first)
        #expect(latest.id == items[0].id)
        #expect(biggest.id == items[229].id)
        #expect(group.selecting([]) == nil)
        let choices: [FinanceTransaction.ID: QuickReview.ChannelAnswer] = [
            latest.id: .ownTransfer, biggest.id: .expense(cafes),
        ]
        for order in [QuickReview.ChannelGroup.PaymentOrder.newest, .largest, .newest] {
            let ordered = group.payments(in: order)
            #expect(ordered.count == 230)
            #expect(Set(ordered.map(\.id)) == Set(items.map(\.id)))
            let selected = try #require(group.selecting(Set(choices.keys)))
            #expect(selected.totals == [Money(minorUnits: -231, currency: .byn)])
            let updated = ordered.compactMap { payment in choices[payment.id]?.applying(to: payment) }
            #expect(updated.count == 2)
            #expect(updated.first(where: { $0.id == latest.id })?.kind == .transfer)
            #expect(updated.first(where: { $0.id == biggest.id })?.categoryID == cafes)
        }
        #expect(AlwaysRule.make(for: biggest, categoryID: cafes, existing: []) == nil)
        #expect(QuickReview.channelGroups([transaction("MOBILE BANK")]).count == 1)
    }
}
