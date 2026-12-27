import Categorization
import Domain
import Foundation
import Testing

@Suite("Анкета разбора трат")
struct QuickReviewTests {
    let card = Account.ID()
    let otherBank = Account.ID()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let cafes = FinanceCategory.systemID(for: "cafes")
    let groceries = FinanceCategory.systemID(for: "groceries")
    let taxi = FinanceCategory.systemID(for: "taxi")

    func transaction(
        _ merchant: String,
        minor: Int64 = -1000,
        account: Account.ID? = nil,
        mcc: Int? = nil,
        change: (inout FinanceTransaction) -> Void = { _ in }
    ) -> FinanceTransaction {
        var transaction = FinanceTransaction(
            accountID: account ?? card, bookedAt: now,
            amount: Money(minorUnits: minor, currency: .byn),
            merchantRaw: merchant, mcc: mcc, source: .imported
        )
        change(&transaction)
        return transaction
    }

    func category(_ key: String, kind: FinanceCategory.Kind = .expense) -> FinanceCategory {
        FinanceCategory(id: FinanceCategory.systemID(for: key), name: key, systemImage: "tag", colorHex: "#888888", kind: kind)
    }

    @Test("Подсказка учитывает, что с кодом покупки ATM BRAVO не является банкоматом")
    func restoredHints() throws {
        let gifts = category("gifts")
        let rule = try #require(AlwaysRule.make(for: transaction("BRAVO"), categoryID: gifts.id, existing: []))
        let payment = transaction("ATM BRAVO", mcc: 5812)
        let group = try #require(UncategorizedReview.groups([payment]).first)
        let hints = QuickReview.suggestions(
            for: group, index: .init([]), categories: [category("cafes"), category("groceries"), category("taxi"), gifts],
            rules: RuleCategorizer(rules: [rule])
        )
        #expect(Array(hints.prefix(2)) == [gifts.id, cafes])
        // Скрытое уточнение не должно вытеснить доступную общую категорию.
        let hidden = try #require(AlwaysRule.make(for: payment, categoryID: taxi, existing: [rule]))
        let visible = QuickReview.suggestions(
            for: group, index: .init([]), categories: [category("cafes"), category("groceries"), gifts],
            rules: RuleCategorizer(rules: [rule, hidden])
        )
        #expect(Array(visible.prefix(2)) == [gifts.id, cafes])
    }

    @Test("Совпавшие старые ключи без MCC дают оба варианта, пока нет уточнения для этого счёта")
    func legacyConflictHints() throws {
        let purchase = transaction("SPAR")
        let group = try #require(UncategorizedReview.groups([purchase]).first)
        let old = [cafes, groceries].map { CategoryRule(conditions: [.merchantKey("spar")], categoryID: $0, origin: .user) }
        let catalog = [category("taxi"), category("cafes"), category("groceries")]
        func hints(for account: Account.ID) -> [FinanceCategory.ID] {
            let specific = CategoryRule(conditions: [.merchantKey("spar"), .account(account)], categoryID: taxi, origin: .user)
            return QuickReview.suggestions(
                for: group, index: .init([]), categories: catalog, rules: RuleCategorizer(rules: old + [specific]), limit: 2
            )
        }
        #expect(hints(for: otherBank) == [cafes, groceries])
        #expect(hints(for: card).first == taxi)
    }

    @Test("В общей группе спор на одном счёте виден раньше ответа для более свежей покупки с другого")
    func conflictAcrossAccounts() throws {
        let older = transaction("LUNA") { $0.bookedAt = self.now.addingTimeInterval(-60) }
        let newer = transaction("LUNA", account: otherBank)
        let group = try #require(UncategorizedReview.groups([older, newer]).first)
        let rules = [cafes, groceries, taxi].map { id in
            CategoryRule(conditions: [.merchantKey("luna"), .account(id == taxi ? otherBank : card)],
                         categoryID: id, origin: .user)
        }
        let catalog = [category("taxi"), category("cafes"), category("groceries"), category("transport")]
        let hints = QuickReview.suggestions(
            for: group, index: .init([]), categories: catalog, rules: RuleCategorizer(rules: rules)
        )
        #expect(hints == [cafes, groceries, taxi])
    }

    enum ExtraRule: CaseIterable { case none, general, account }

    @Test("После скрытия категории на третьем счёте спор общих правил с MCC остаётся в подсказках",
          arguments: ExtraRule.allCases, [false, true])
    func disputedMCCAcrossAccounts(extra: ExtraRule, reverse: Bool) throws {
        let third = Account.ID()
        let purchases = [card, otherBank, third].map { transaction("LUNA", account: $0, mcc: 5812) }
        let health = category("health")
        let gifts = category("gifts")
        var travel = category("travel")
        var general = try #require(AlwaysRule.make(for: transaction("LUNA"), categoryID: gifts.id, existing: []))
        let scoped = [(otherBank, health.id), (otherBank, gifts.id), (third, taxi), (third, travel.id)].map { account, id in
            CategoryRule(conditions: general.conditions + [.account(account)], categoryID: id, origin: .user)
        }
        let conditions = extra == .general ? general.conditions : [.merchantKey("luna"), .account(card)]
        var another = CategoryRule(conditions: conditions, categoryID: health.id, origin: .user)
        let low = CategoryRule.ID(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
        let high = CategoryRule.ID(UUID(uuidString: "00000000-0000-0000-0000-000000000002")!)
        general.id = reverse ? low : high
        another.id = reverse ? high : low
        let rules = (extra == .none ? [general] : [general, another]) + scoped
        let engine = RuleCategorizer(rules: (reverse ? Array(rules.reversed()) : rules) + BuiltInRules.all)
        let imported = engine.apply(to: purchases)
        #expect(imported.allSatisfy { $0.categoryID == nil })
        let group = try #require(UncategorizedReview.groups(imported).first)

        travel.isHidden = true
        let catalog = [category("taxi"), health, gifts, travel, category("cafes"), category("groceries")]
        let hints = QuickReview.suggestions(for: group, index: .init(imported), categories: catalog, rules: engine)
        #expect(hints == [health.id, gifts.id, cafes])
    }

    @Test("В споре за MCC видны только доступные лидеры, затем код банка")
    func visibleConflictHints() throws {
        let purchase = transaction("LUNA", mcc: 5812)
        let group = try #require(UncategorizedReview.groups([purchase]).first)
        let gifts = category("gifts")
        var hidden = category("health")
        hidden.isHidden = true
        var child = category("travel")
        child.parentID = hidden.id
        let salary = category("salary", kind: .income)
        let general = try #require(AlwaysRule.make(for: transaction("LUNA"), categoryID: taxi, existing: []))
        let catalog = [category("taxi"), hidden, child, salary, gifts, category("groceries"), category("cafes")]
        let exact = try [groceries, gifts.id, hidden.id, child.id, salary.id].map { id in
            try #require(AlwaysRule.make(for: purchase, categoryID: id, existing: []))
        }
        let rules = [general] + exact
        for order in [rules, Array(rules.reversed())] {
            let engine = RuleCategorizer(rules: order)
            let hints = QuickReview.suggestions(for: group, index: .init([]), categories: catalog, rules: engine)
            #expect(hints == [gifts.id, groceries, cafes])
            let limited = QuickReview.suggestions(for: group, index: .init([]), categories: catalog, rules: engine, limit: 1)
            #expect(limited == [gifts.id])
        }
    }

    @Test("Очередь: только расходы, частые первыми, без отложенных и не длиннее лимита")
    func queue() {
        let items = [
            transaction("FASTEN BLR, MINSK", minor: -300),
            transaction("FASTEN BLR, MINSK", minor: -300),
            transaction("ORION KhOLL BLR, MINSK", minor: -5000),
            transaction("GOSTINNAYA BLR, MINSK", minor: -900),
            transaction("OOO ROMASHKA", minor: 100_000),
        ]
        let groups = UncategorizedReview.groups(items)

        #expect(QuickReview.queue(groups).map(\.title) == [
            items[0].merchantNormalized, items[2].merchantNormalized, items[3].merchantNormalized,
        ])
        let snoozed = QuickReview.queue(groups, snoozedUntil: ["orion kholl": now.addingTimeInterval(60)], now: now)
        #expect(snoozed.map(\.title) == [items[0].merchantNormalized, items[3].merchantNormalized])
        let expired = QuickReview.queue(groups, snoozedUntil: ["orion kholl": now.addingTimeInterval(-60)], now: now)
        #expect(expired.count == 3)
        #expect(QuickReview.queue(groups, limit: 1).count == 1)
    }

    @Test("MOBILE BANK: один вопрос на все платежи, ответы «свои карты» и «одна категория»")
    func channels() throws {
        let items = [
            transaction("MOBILE BANK BLR, MINSK", minor: -2000),
            transaction("MOBILE BANK BLR, MINSK", minor: -3000),
            transaction("MOBILE BANK BLR, MINSK", minor: 4000),
            transaction("ORION KhOLL BLR, MINSK"),
        ]
        let channel = try #require(QuickReview.channelGroups(items).first)
        #expect(QuickReview.channelGroups(items).count == 1)
        #expect(channel.transactions.count == 2)
        #expect(channel.totals == [Money(minorUnits: -5000, currency: .byn)])

        let transfers = QuickReview.markAsTransfers(channel)
        #expect(transfers.allSatisfy { $0.kind == .transfer && $0.categoryID == nil })
        let assigned = QuickReview.assign(channel, to: cafes)
        #expect(assigned.allSatisfy { $0.categoryID == cafes && $0.categoryLocked })
    }

    @Test("БСБ: интернет-банкинг без магазина разбирается как канал")
    func bsbChannel() throws {
        let raw = "Оплата товаров и услуг в устройствах Банка INTERNET-BANKING BSB"
        let anonymous = transaction(raw)
        let shop = transaction(raw + " МАГАЗИН РОМАШКА")
        let incoming = transaction(raw, minor: 500)
        let shopAfterPlace = transaction(raw + " BLR MINSK МАГАЗИН РОМАШКА")
        let withPlace = transaction(raw + " BLR, MINSK")
        let channels = QuickReview.channelGroups([anonymous, withPlace, shop, shopAfterPlace, incoming])
        // Если нормализатор потерял магазин, не создаём общее правило по ключу канала.
        #expect(AlwaysRule.make(for: shopAfterPlace, categoryID: cafes, existing: []) == nil)
        #expect(UncategorizedReview.groups([shopAfterPlace]).first?.canCreateRule == false)
        let channel = try #require(channels.first)
        #expect(channels.count == 1)
        #expect(Set(channel.transactions.map(\.id)) == [anonymous.id, withPlace.id])
        #expect(AlwaysRule.make(for: anonymous, categoryID: cafes, existing: []) == nil)
        #expect(AlwaysRule.make(for: shop, categoryID: groceries, existing: []) != nil)
    }

    @Test("Смешанный канал: ответ и сумма относятся только к отмеченным операциям")
    func selectedPayments() throws {
        let own = transaction("MOBILE BANK MINSK", minor: -2500)
        let purchase = transaction("MOBILE BANK MINSK", minor: -450)
        let channel = try #require(QuickReview.channelGroups([own, purchase]).first)
        #expect(channel.selecting([]) == nil)
        let selected = try #require(channel.selecting([own.id, FinanceTransaction.ID()]))
        #expect(selected.totals == [own.amount])
        #expect(QuickReview.markAsTransfers(selected).map(\.id) == [own.id])
        #expect(QuickReview.assign(selected, to: groceries).map(\.id) == [own.id])
    }

    @Test("«Это не перевод»: непарный перевод возвращается в расходы без категории, парный не трогается")
    func undoTransfer() throws {
        let channel = try #require(QuickReview.channelGroups([transaction("MOBILE BANK BLR, MINSK", minor: -2000)]).first)
        let marked = try #require(QuickReview.markAsTransfers(channel).first)
        let restored = try #require(QuickReview.undoTransfer(marked))
        #expect(restored.kind == .expense)
        #expect(restored.categoryID == nil && !restored.categoryLocked)
        #expect(UncategorizedReview.isPending(restored))
        #expect(restored.transferDeclined)
        // Ответ «Да, это переводы» после отказа снова делает её переводом: решение тоже пользователя.
        let again = try #require(QuickReview.channelGroups([restored]).first)
        #expect(QuickReview.markAsTransfers(again).first?.transferDeclined == false)

        let incoming = transaction("ПОПОЛНЕНИЕ", minor: 5000) { $0.kind = .transfer; $0.categoryLocked = true }
        #expect(QuickReview.undoTransfer(incoming)?.kind == .income)

        let paired = transaction("ПЕРЕВОД") { $0.kind = .transfer; $0.transferPairID = UUID() }
        #expect(QuickReview.undoTransfer(paired) == nil)
        #expect(QuickReview.undoTransfer(transaction("EVROOPT")) == nil)
    }

    @Test("Подсказки: тот же мерчант в другом банке, MCC, потом частые категории пользователя")
    func suggestions() throws {
        let pending = transaction("KOFEMANIYA 12 BLR, MINSK")
        let items = [
            pending,
            // Тот же мерчант в выписке другого банка с MCC: такси (4121).
            transaction("KOFEMANIYA 45 GOMEL", account: otherBank, mcc: 4121) { $0.categoryID = FinanceCategory.systemID(for: "taxi") },
            transaction("KOFEMANIYA 46 GOMEL", account: otherBank, mcc: 5814),
            transaction("EVROOPT 1") { $0.categoryID = FinanceCategory.systemID(for: "groceries") },
            transaction("EVROOPT 2") { $0.categoryID = FinanceCategory.systemID(for: "groceries") },
        ]
        let group = try #require(UncategorizedReview.groups(items).first)
        let categories = [category("cafes"), category("groceries"), category("taxi"), category("salary", kind: .income)]

        let ids = QuickReview.suggestions(for: group, transactions: items, categories: categories)

        #expect(ids == [taxi, cafes, groceries])
        #expect(QuickReview.suggestions(for: group, transactions: items, categories: categories, limit: 1) == [taxi])
        let index = QuickReview.SuggestionIndex(items)
        #expect(QuickReview.suggestions(for: group, index: index, categories: categories) == ids)
    }

    @Test("Первый импорт: пять вопросов и до трёх доступных вариантов без истории")
    func firstImport() throws {
        let items = ["Alpha", "Bravo", "Charlie", "Delta", "Echo", "Foxtrot"].map { transaction($0) }
        let queue = QuickReview.queue(UncategorizedReview.groups(items))
        #expect(queue.count == 5)
        let group = try #require(queue.first)
        let visible = ["taxi", "cafes", "health", "gifts"].map { category($0) }
        let ids = QuickReview.suggestions(for: group, transactions: items, categories: visible)
        #expect(ids == [cafes, taxi, FinanceCategory.systemID(for: "health")])
    }

    @Test("Прогресс: доля расходов с категорией в валюте счёта, без переводов и поступлений")
    func progress() throws {
        let items = [
            transaction("EVROOPT", minor: -3000) { $0.categoryID = FinanceCategory.systemID(for: "groceries") },
            transaction("FASTEN", minor: -1000),
            transaction("ПЕРЕВОД", minor: -50_000) { $0.kind = .transfer },
            transaction("ЗАРПЛАТА", minor: 100_000),
        ]
        let progress = try #require(QuickReview.progress(items).byCurrency.first)
        #expect(progress.id == .byn)
        #expect(progress.amountShare == 0.75)
        #expect(QuickReview.progress([]).byCurrency.isEmpty)
    }
}
