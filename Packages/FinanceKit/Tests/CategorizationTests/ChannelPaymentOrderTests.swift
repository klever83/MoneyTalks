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
        for order in [QuickReview.ChannelGroup.PaymentOrder.newest, .frequent, .largest, .newest] {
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

    @Test("Частые суммы разделены по счёту, коду валюты и точности. Одиночные идут последними")
    func channelFrequentAmounts() throws {
        func row(_ day: Int, _ amount: Int64 = -700, account: Account.ID? = nil, currency: Currency = .byn) -> FinanceTransaction {
            transaction("MOBILE BANK", minor: amount, account: account) {
                $0.bookedAt = now.addingTimeInterval(-TimeInterval(day * 86_400))
                $0.amount.currency = currency
            }
        }
        let precise = Currency(code: "BYN", minorUnitDigits: 3)
        let cardRows = [row(3), row(34), row(65)]
        let otherRows = [row(1, account: otherBank), row(32, account: otherBank)]
        let dollars = [row(2, currency: .usd), row(33, currency: .usd)]
        let thousandths = [row(4, currency: precise), row(35, currency: precise)]
        let singles = [row(0, -50_000), row(5, -7_000, currency: precise), row(6, -701)]
        let expected = cardRows + otherRows + dollars + thousandths + singles
        let input = expected + [transaction("INTERNET BANK", minor: -700)]
        let channels = QuickReview.channelGroups(Array(input.reversed()))
        let channel = try #require(channels.first { $0.id == "mobile" })
        let list = channel.paymentList(in: .frequent)
        #expect(list.transactions == expected)
        #expect(list.groups.count == 4)
        #expect(list.firstSingle == singles[0].id)
        for rows in [cardRows, otherRows, dollars, thousandths] {
            let group = try #require(list.groups[rows[0].id])
            #expect(group.ids == Set(rows.map(\.id)))
            let oldest = try #require(rows.last)
            #expect(group.dates == oldest.bookedAt...rows[0].bookedAt)
        }
        for order in [QuickReview.ChannelGroup.PaymentOrder.newest, .largest] {
            let flat = channel.paymentList(in: order)
            #expect(flat.groups.isEmpty && flat.firstSingle == nil)
            #expect(flat.transactions.first?.id == singles[0].id)
        }
        #expect(channel.transactions.map(\.bookedAt) == expected.map(\.bookedAt).sorted(by: >))
    }

    @Test("При совпадении дат и частот порядок групп и строк задан идентификаторами")
    func channelFrequentTies() throws {
        let sorted = (0..<5).map { _ in transaction("MOBILE BANK", minor: -400) }
            .sorted { $0.id.description < $1.id.description }
        var rows = sorted
        rows[1].amount.minorUnits = -900
        rows[2].amount.minorUnits = -900
        rows[4].amount.minorUnits = -1_000
        for input in [rows, Array(rows.reversed())] {
            let channel = try #require(QuickReview.channelGroups(input).first)
            let list = channel.paymentList(in: .frequent)
            #expect(list.transactions == [rows[0], rows[3], rows[1], rows[2], rows[4]])
            #expect(list.groups[rows[0].id]?.dates == now...now)
            #expect(list.groups[rows[1].id]?.ids == [rows[1].id, rows[2].id])
            #expect(list.firstSingle == rows[4].id)
            #expect(channel.payments(in: .newest) == rows)
        }
    }

    @Test("Если повторов нет, остаются все строки от новых к старым без пустых секций")
    func channelSingleAmounts() throws {
        let first = transaction("MOBILE BANK")
        let second = transaction("MOBILE BANK", account: otherBank) { $0.bookedAt = now.addingTimeInterval(-1) }
        for rows in [[first], [first, second]] {
            let channel = try #require(QuickReview.channelGroups(Array(rows.reversed())).first)
            let list = channel.paymentList(in: .frequent)
            #expect(list.groups.isEmpty && list.firstSingle == nil)
            #expect(list.transactions == rows)
            #expect(channel.selecting([]) == nil)
        }
    }

    @Test("В длинной истории выбор и снятие отметок ограничены группой даже после исключения строки")
    func channelFrequentLongHistory() throws {
        var rows: [FinanceTransaction] = []
        for i in 0..<2_048 {
            let amount: Int64 = i.isMultiple(of: 3) ? -3 : (i.isMultiple(of: 5) ? -5 : -Int64(100 + i))
            rows.append(transaction("MOBILE BANK", minor: amount) {
                $0.bookedAt = now.addingTimeInterval(-TimeInterval(i * 86_400))
            })
        }
        let channel = try #require(QuickReview.channelGroups(Array(rows.reversed())).first)
        let list = channel.paymentList(in: .frequent)
        let groups = [-3, -5].map { amount in rows.filter { $0.amount.minorUnits == Int64(amount) } }
        let singles = rows.filter { $0.amount.minorUnits <= -100 }
        #expect(list.transactions.map(\.id) == (groups[0] + groups[1] + singles).map(\.id))
        let first = try #require(list.groups[rows[0].id])
        let second = try #require(list.groups[rows[5].id])
        var selection: Set<FinanceTransaction.ID> = [rows[1].id]
        second.setSelected(true, in: &selection)
        let outside = selection
        first.setSelected(true, in: &selection)
        selection.remove(rows[3].id)
        #expect(selection == outside.union(groups[0].map(\.id)).subtracting([rows[3].id]))
        first.setSelected(false, in: &selection)
        #expect(selection == outside)
        first.setSelected(true, in: &selection)
        selection.remove(rows[3].id)
        first.setSelected(true, in: &selection)
        #expect(selection == outside.union(groups[0].map(\.id)))
        second.setSelected(false, in: &selection)
        #expect(selection == first.ids.union([rows[1].id]))
        #expect(channel.payments(in: .newest) == rows)
    }
}
