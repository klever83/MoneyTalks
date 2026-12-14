import Categorization
import Domain
import Foundation
import Testing

extension QuickReviewTests {
    @Test("Два частых магазина, самый дорогой из остальных и не больше двух каналов")
    func balancedQuestions() throws {
        func shop(_ name: String, _ count: Int, _ minor: Int64) -> [FinanceTransaction] {
            (0..<count).map { _ in transaction(name, minor: -minor) }
        }
        let items = shop("Alpha", 5, 100) + shop("Bravo", 4, 50)
            + shop("Charlie", 3, 70) + shop("Delta", 1, 8_000)
            + shop("Echo", 2, 80) + shop("Foxtrot", 1, 50)
        let channels = QuickReview.channelGroups([
            transaction("MOBILE BANK"), transaction("INTERNET BANK"), transaction("SMS BANK")
        ])
        #expect(channels.count == 3)
        let groups = UncategorizedReview.groups(items + [transaction("Salary", minor: 500_000)])
        let merchants = QuickReview.queue(groups)
        #expect(merchants.map(\.merchantKey) == ["alpha", "bravo", "delta", "charlie", "echo"])
        #expect(QuickReview.queue(groups, limit: 0).isEmpty)
        #expect(QuickReview.queue(groups, limit: 2).map(\.merchantKey) == ["alpha", "bravo"])
        let full = QuickReview.questions(merchants: merchants, channels: channels, deferred: [])
        #expect(full.map(\.id) == [
            "merchant-alpha", "merchant-bravo", "merchant-delta", "channel-internet", "channel-mobile"
        ])
        // Каналы пропускаем. Сравниваем вклад именно трёх выбранных магазинов.
        let all = items + channels.flatMap(\.transactions)
        let updated = full.flatMap { question -> [FinanceTransaction] in
            guard case .merchant(let group) = question else { return [] }
            return UncategorizedReview.assign(group, to: groceries, always: true, rules: []).updated
        }
        let answers = Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0) })
        let progress = QuickReview.progress(all.map { answers[$0.id] ?? $0 })
        let before = try #require(progress.baseline(from: QuickReview.progress(all))[.byn])
        let after = try #require(progress.byCurrency.first)
        #expect(before.countShare == 0 && before.amountShare == 0)
        #expect(after.countShare == 10.0 / 19 && after.amountShare == 8_700.0 / 12_120)
        let next = QuickReview.questions(merchants: merchants, channels: channels, deferred: ["internet", "mobile"])
        #expect(next.map(\.id) == [
            "merchant-alpha", "merchant-bravo", "merchant-delta", "merchant-charlie", "channel-sms"
        ])
        let onlyChannels = QuickReview.questions(merchants: [], channels: channels, deferred: ["internet", "mobile"])
        #expect(onlyChannels.map(\.id) == ["channel-sms", "channel-internet"])
        let deferred = channels.map(\.id)
        #expect(QuickReview.questions(merchants: merchants, channels: channels, deferred: deferred).count == 5)
        #expect(QuickReview.questions(merchants: [], channels: [], deferred: deferred).isEmpty)
    }

    @Test("Приоритет сравнивает суммы в одной валюте, возвраты не вытесняют покупки")
    func compatibleAmounts() {
        let items = [
            transaction("Alpha"), transaction("Alpha"), transaction("Alpha"),
            transaction("Bravo"), transaction("Bravo"), transaction("Bravo"),
            transaction("Charlie", minor: -50), transaction("Charlie", minor: -30),
            transaction("Delta", minor: -90), transaction("Возврат Delta", minor: 90),
            transaction("Echo", minor: -50_000) { $0.amount.currency = .rub },
            transaction("Возврат Foxtrot", minor: 10_000),
            transaction("Возврат Foxtrot", minor: 10_000),
            transaction("Возврат Foxtrot", minor: 10_000)
        ]
        for order in [items, Array(items.reversed())] {
            let queue = QuickReview.queue(UncategorizedReview.groups(order))
            #expect(queue.map(\.merchantKey) == ["alpha", "bravo", "delta", "charlie", "echo"])
            #expect(queue.first { $0.id == .merchant("delta") }?.transactions.count == 2)
        }
    }

    @Test("Доли без курсов по валютам счёта, включая холды и снятую вручную категорию")
    func progressByCurrency() throws {
        let byn = transaction("Alpha", minor: -300) {
            $0.categoryID = self.cafes
            $0.originalAmount = Money(minorUnits: -100, currency: .usd)
        }
        let hold = transaction("MOBILE BANK", minor: -90) { $0.isPending = true }
        let cleared = transaction("Bravo", minor: -10) { $0.categoryLocked = true }
        let usd = transaction("Charlie", minor: -1_000) { $0.amount.currency = .usd }
        let ignored = [
            transaction("Доход", minor: 30_000), transaction("Возврат Alpha", minor: 300),
            transaction("Ноль", minor: 0), transaction("Удалено") { $0.deletedAt = self.now },
            transaction("Перевод") { $0.kind = .transfer },
            transaction("MOBILE BANK") { $0.kind = .income },
            transaction("MOBILE BANK") { $0.transferPairID = UUID() }
        ]
        let all = [byn, hold, cleared, usd] + ignored
        let rows = QuickReview.progress(all).byCurrency
        #expect(rows.map(\.id) == [.byn, .usd])
        let first = try #require(rows.first)
        #expect(first.count == 3 && first.categorizedCount == 1)
        #expect(first.countShare == 1.0 / 3 && first.amountShare == 0.75)
        #expect(first.remainingCount == 2 && first.remainingAmount == Money(minorUnits: 100, currency: .byn))
        #expect(first.holdCount == 1 && first.manuallyClearedCount == 1)
        #expect(first.needsReviewCount == 1 && first.needsReviewAmount == hold.amount.absolute)
        #expect(first.manuallyClearedAmount == cleared.amount.absolute)
        let second = try #require(rows.last)
        #expect(second.count == 1 && second.amountShare == 0)
        #expect(second.remainingAmount == Money(minorUnits: 1_000, currency: .usd))
        #expect(QuickReview.progress(ignored).byCurrency.isEmpty)
        #expect(QuickReview.channelGroups(all).first?.transactions == [hold])
    }

    @Test("Одна база до и после при смене лидирующей валюты, удалении и новом импорте")
    func stableBaseline() throws {
        let paid = transaction("Alpha", minor: -100) { $0.categoryID = self.groceries }
        let other = transaction("Bravo", minor: -300)
        let own = [transaction("MOBILE BANK", minor: -500), transaction("MOBILE BANK", minor: -500)]
        let usd = (0..<3).map { _ in transaction("Echo") { $0.amount.currency = .usd } }
        let before = QuickReview.progress([paid, other] + own + usd)
        var answered = other
        answered.categoryID = cafes
        let transfers = QuickReview.markAsTransfers(try #require(QuickReview.channelGroups(own).first))
        let items = [paid, answered] + transfers + usd
        let after = QuickReview.progress(items)
        let baseline = after.baseline(from: before)
        #expect(baseline[.byn]?.amountShare == 0.25)
        #expect(baseline[.byn]?.countShare == 0.5)
        #expect(after.byCurrency.first?.amountShare == 1)
        #expect(after.byCurrency.first?.countShare == 1)
        #expect(baseline[.usd] == after.byCurrency.last)

        let deleted = QuickReview.progress([answered] + usd).baseline(from: before)
        #expect(deleted[.byn]?.count == 1 && deleted[.byn]?.amountShare == 0)
        let later = QuickReview.progress(items + [transaction("New")]).baseline(from: before)
        #expect(later[.byn] == nil && later[.usd] == baseline[.usd])
        answered.amount.minorUnits -= 1
        #expect(QuickReview.progress([answered]).baseline(from: before).isEmpty)
    }
}
