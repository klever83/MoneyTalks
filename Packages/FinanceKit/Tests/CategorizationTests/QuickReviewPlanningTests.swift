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

    @Test("За месяц берём до двух платежей из всех каналов, свободные места отдаем магазинам")
    func monthlyQuestions() {
        let shops = ["Alpha", "Bravo", "Charlie", "Delta", "Echo"].map { transaction($0) }
        let merchants = QuickReview.queue(UncategorizedReview.groups(shops))
        let mobile = transaction("MOBILE BANK", minor: -800)
        let internet = transaction("INTERNET BANK", minor: -900)
        let smaller = transaction("MOBILE BANK", minor: -100)
        let rubles = transaction("SMS BANK", minor: .min) { $0.amount.currency = .rub }
        func questions(_ payments: [FinanceTransaction]) -> [String] {
            QuickReview.monthlyQuestions(merchants: merchants, channels: QuickReview.channelGroups(payments)).map(\.id)
        }
        let stores = merchants.map { "merchant-\($0.merchantKey ?? "")" }
        #expect(questions([]) == stores)
        #expect(questions([mobile]) == Array(stores.prefix(4)) + ["payment-\(mobile.id)"])
        let expected = Array(stores.prefix(3)) + ["payment-\(internet.id)", "payment-\(mobile.id)"]
        #expect(questions([mobile, smaller, rubles, internet]) == expected)
        #expect(questions([internet, rubles, smaller, mobile]) == expected)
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
        #expect(first.remainingCount == 2 && first.remainingAmount.money == Money(minorUnits: 100, currency: .byn))
        #expect(first.holdCount == 1 && first.manuallyClearedCount == 1)
        #expect(first.needsReviewCount == 1 && first.needsReviewAmount.money == hold.amount.absolute)
        #expect(first.manuallyClearedAmount.money == cleared.amount.absolute)
        let second = try #require(rows.last)
        #expect(second.count == 1 && second.amountShare == 0)
        #expect(second.remainingAmount.money == Money(minorUnits: 1_000, currency: .usd))
        #expect(QuickReview.progress(ignored).byCurrency.isEmpty)
        #expect(QuickReview.channelGroups(all).first?.transactions == [hold])
    }

    @Test("Возвраты без покупки видны отдельно, спорные зачисления и ручное снятие категории исключены")
    func onlyUncategorizedRefunds() {
        let refund = transaction("Возврат покупки LUNA", minor: 500)
        let income = transaction("LUNA", minor: 500)
        let cleared = transaction("Возврат LUNA", minor: 500) { $0.categoryLocked = true }
        let assigned = transaction("Возврат LUNA", minor: 500) { $0.categoryID = self.cafes }
        let deleted = transaction("Возврат LUNA", minor: 500) { $0.deletedAt = self.now }
        let transfer = transaction("Возврат LUNA", minor: 500) { $0.kind = .transfer }
        let empty = transaction("Возврат LUNA", minor: 0)
        let paired = transaction("Возврат LUNA", minor: 500) { $0.transferPairID = UUID() }
        let ignored = [income, cleared, assigned, deleted, transfer, paired, empty]
        let summary = QuickReview.progress(ignored + [refund])
        #expect(summary.pendingRefundCount == 1 && summary.needsReview)
        #expect(summary.byCurrency.isEmpty)
        #expect(!QuickReview.progress(ignored).needsReview)

        // Одно списание и два одинаково подходящих зачисления без пометки банка.
        let batch = UUID()
        let purchase = transaction("LUNA", minor: -500) {
            $0.importBatchID = batch
            $0.categoryID = self.groceries
        }
        let credits = (0..<2).map { _ in
            transaction("LUNA", minor: 500) {
                $0.importBatchID = batch
                $0.bookedAt = self.now.addingTimeInterval(3600)
            }
        }
        let ambiguous = QuickReview.progress([purchase] + credits)
        #expect(ambiguous.pendingRefundCount == 0)
        #expect(ambiguous.byCurrency == QuickReview.progress([purchase]).byCurrency)
    }

    @Test("Два расхода по 2⁶² копеек сохраняют долю и точный остаток")
    func largeReviewAmounts() throws {
        let half: Int64 = 1 << 62
        let first = transaction("Alpha", minor: -half) { $0.categoryID = self.groceries }
        let other = transaction("Bravo", minor: -half)
        let progress = QuickReview.progress([first, other])
        let row = try #require(progress.byCurrency.first)
        #expect(row.count == 2 && row.countShare == 0.5 && row.amountShare == 0.5)
        #expect(row.amount.minorUnits == Int128(1) << 63)
        #expect(row.amount.money == nil)
        #expect(row.amount.decimalValue == Decimal(UInt64(1) << 63) / 100)
        #expect(row.needsReviewAmount.minorUnits == Int128(half))
        #expect(progress.baseline(from: progress)[.byn] == row)
    }

    @Test("Минимальное списание, ручное решение и остаток в одну копейку")
    func extremeReviewRemainder() throws {
        let paid = transaction("Alpha", minor: .min) { $0.categoryID = self.groceries }
        let cent = transaction("Bravo", minor: -1)
        let row = try #require(QuickReview.progress([paid, cent]).byCurrency.first)
        #expect(row.amount.minorUnits == (Int128(1) << 63) + 1)
        #expect(row.categorizedAmount.minorUnits == Int128(1) << 63)
        #expect(row.needsReviewAmount.minorUnits == 1)
        #expect(row.amountShare < 1 && row.amountShare > 0.999)
        let cleared = transaction("Delta", minor: .min) { $0.categoryLocked = true }
        let all = try #require(QuickReview.progress([paid, cleared, cent]).byCurrency.first)
        #expect(all.amount.minorUnits == (Int128(1) << 64) + 1)
        #expect(all.manuallyClearedAmount.minorUnits == Int128(1) << 63)
        #expect(all.remainingAmount == row.amount)
        #expect(all.needsReviewAmount.minorUnits == 1)
    }

    @Test("Приоритет и итог магазина сохраняют разницу в одну копейку за границей Int64")
    func largeShopPriority() throws {
        let frequent = ["Alpha", "Bravo", "Charlie"].flatMap { name in
            (0..<3).map { _ in transaction(name) }
        }
        let shops = frequent + [
            transaction("Delta", minor: .min), transaction("Delta", minor: -1),
            transaction("Echo", minor: .min), transaction("Echo", minor: -2)
        ]
        let queue = QuickReview.queue(UncategorizedReview.groups(shops), limit: 3)
        #expect(queue.map(\.merchantKey) == ["alpha", "bravo", "echo"])
        let largest = try #require(queue.last)
        #expect(largest.currencyTotals.first?.minorUnits == Int128(Int64.min) - 2)
        #expect(largest.totals.isEmpty)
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
