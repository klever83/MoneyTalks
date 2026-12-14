import Categorization
import Domain
import Foundation
import Testing

extension QuickReviewTests {
    @Test("Подтверждённое правило узнаёт только проверенные варианты в обоих направлениях", arguments: [
        ("ЕВРООПТ 17 МИНСК", "Retail BLR MINSK EVROOPT 23"),
        ("ДОДО ПИЦЦА", "DODOPIZZA"), ("ЯНДЕКС ЕДА", "YANDEX.EDA"),
        ("YANDEXPLUS", "ЯНДЕКС ПЛЮС"), ("I.-SHOP -WILDBERRIES.BY-", "WILDBERRIES"),
    ])
    func verifiedNames(left: String, right: String) throws {
        for (first, next) in [(left, right), (right, left)] {
            let source = transaction(first)
            let target = transaction(next, account: otherBank) { $0.fingerprint = "stable" }
            let choice = try #require(AlwaysRule.make(for: source, categoryID: cafes, existing: []))
            let result = try #require(RuleCategorizer(rules: [choice] + BuiltInRules.all).apply(to: [target]).first)
            #expect(result.categoryID == cafes && !result.categoryLocked)
            #expect(result.categoryEvidence?.ruleID == choice.id && result.categoryEvidence?.reason == .user)
            #expect(result.categoryEvidence?.merchantKeyVersion == RuleMerchantKey.version)
            #expect(result.categoryEvidence?.userConfirmed == false)
            #expect(result.merchantRaw == next && result.kind == target.kind && result.fingerprint == "stable")
            #expect(AlwaysRule.affected(by: choice, in: [target]) == [target])
        }
    }

    @Test("Разные сервисы, части и продолжения названия не склеиваются", arguments: [
        ("YANDEX GO", "ЯНДЕКС ЕДА"), ("YANDEX GO", "YANDEX.PLUS"), ("YANDEX.EDA", "YANDEX ED"),
        ("EVROOPT", "EVROOP"), ("LUNA", "KAFE LUNA"), ("LUNA", "LUNAR"), ("LUNA", "LUNA…"),
    ])
    func differentNames(left: String, right: String) throws {
        let source = transaction(left)
        let target = transaction(right, account: otherBank)
        let rule = try #require(AlwaysRule.make(for: source, categoryID: groceries, existing: []))
        #expect(RuleCategorizer(rules: [rule]).apply(to: [target]) == [target])
        #expect(AlwaysRule.affected(by: rule, in: [target]).isEmpty)
        #expect(UncategorizedReview.groups([source, target]).count == 2)
    }

    @Test("Слабый ключ, обрезанное имя и канал не разрешают обучение даже старым правилам", arguments: [
        "MOBILE BANK", "MOBILE BANK BLR, MINSK", "MOBILE BANK 4321", "INTERNET BANK",
        "AB", "SHOP 123", "ООО МАГАЗИН", "INTERNET SHOP", "ИНТЕРНЕТ МАГАЗИН", "PAYMENT SERVICE",
        "CAFE", "ЯНДЕКС", "YANDEX ED", "EVROOP", "LUNA…", "LUNA...",
    ])
    func noGeneralLearning(raw: String) throws {
        let source = transaction(raw)
        let target = transaction(raw, account: otherBank)
        #expect(AlwaysRule.make(for: source, categoryID: groceries, existing: []) == nil)
        let old = CategoryRule(conditions: [.merchantKey(MerchantNormalizer.key(raw))], categoryID: groceries, origin: .user)
        #expect(RuleCategorizer(rules: [old] + BuiltInRules.all).apply(to: [target]) == [target])
        let groups = UncategorizedReview.groups([source, target], rules: [old])
        #expect(groups.count == 2 && groups.allSatisfy { !$0.canCreateRule })
        let answer = UncategorizedReview.assign(try #require(groups.first), to: cafes, always: true, rules: [old])
        #expect(answer.rule == nil && answer.updated.count == 1 && answer.updated.first?.categoryLocked == true)
    }

    @Test("MOBILE BANK остаётся каналом даже при старом правиле по подстроке")
    func blockedChannel() throws {
        let first = transaction("MOBILE BANK")
        let second = transaction("MOBILE BANK MINSK", account: otherBank)
        let old = CategoryRule(conditions: [.merchantContains("MOBILE")], categoryID: cafes, origin: .user)
        let channel = try #require(QuickReview.channelGroups([first, second]).first)
        let paid = QuickReview.assign(try #require(channel.selecting([first.id])), to: groceries)
        #expect(RuleCategorizer(rules: [old] + BuiltInRules.all).apply(to: paid + [second]) == paid + [second])
        #expect(QuickReview.queue(UncategorizedReview.groups(paid + [second], rules: [old])).isEmpty)
    }

    @Test("Одна автоматическая категория другого банка только подсказывает ответ", arguments: [false, true])
    func hintOnly(reverse: Bool) throws {
        let source = transaction("LUNA 123", account: reverse ? otherBank : card, mcc: 5812)
        let target = transaction("LUNA 45", account: reverse ? card : otherBank)
        let engine = RuleCategorizer(rules: BuiltInRules.all)
        let assigned = try #require(engine.apply(to: [source]).first)
        #expect(assigned.categoryEvidence?.reason == .mcc && assigned.categoryEvidence?.userConfirmed == false)
        let items = [assigned, target]
        #expect(engine.apply(to: items) == items)
        let group = try #require(QuickReview.queue(UncategorizedReview.groups(items)).first)
        #expect(group.transactions == [target] && group.conflict == nil)
        let hints = QuickReview.suggestions(for: group, transactions: items, categories: [category("groceries"), category("cafes")])
        #expect(hints.first == cafes)
        let once = UncategorizedReview.assign(group, to: cafes, always: false, rules: [])
        #expect(once.rule == nil && once.updated.first?.categoryLocked == true)
    }

    @Test("Подтверждение совместимо с тем же MCC, соседним кодом категории и отсутствием кода")
    func compatibleCodes() throws {
        for (left, right) in [(5812, 5814), (5811, 5811), (5814, nil), (nil, 5812), (nil, nil)] as [(Int?, Int?)] {
            let source = transaction("LUNA", mcc: left)
            let target = transaction("LUNA", account: otherBank, mcc: right)
            let rule = try #require(AlwaysRule.make(for: source, categoryID: cafes, existing: []))
            let engine = RuleCategorizer(rules: [rule] + BuiltInRules.all)
            #expect(engine.suggest(for: target)?.ruleID == rule.id)
            #expect(engine.suggest(for: transaction("Возврат LUNA", minor: 500, account: otherBank, mcc: right))?.ruleID == rule.id)
            #expect(engine.suggest(for: transaction("LUNA", minor: 500, account: otherBank)) == nil)
        }
    }

    @Test("Неизвестный MCC требует совпадения исходного кода или нового выбора")
    func unknownCodes() throws {
        let source = transaction("LUNA", mcc: 9999)
        let rule = try #require(AlwaysRule.make(for: source, categoryID: cafes, existing: []))
        let engine = RuleCategorizer(rules: [rule] + BuiltInRules.all)
        #expect(engine.suggest(for: transaction("LUNA", account: otherBank, mcc: 9999))?.ruleID == rule.id)
        for code in [nil, 9998, 5812] as [Int?] {
            #expect(engine.suggest(for: transaction("LUNA", account: otherBank, mcc: code)) == nil)
        }
        let unmarked = try #require(AlwaysRule.make(for: transaction("LUNA"), categoryID: cafes, existing: []))
        #expect(RuleCategorizer(rules: [unmarked]).suggest(for: source) == nil)
    }

    @Test("Разные категории не голосуют большинством. Выбор для одного счёта не меняет другой")
    func isolatedChoices() throws {
        let first = transaction("LUNA")
        let second = transaction("LUNA", account: otherBank)
        let third = transaction("LUNA", account: Account.ID())
        let a = try #require(AlwaysRule.make(for: first, categoryID: cafes, existing: []))
        let b = try #require(AlwaysRule.make(for: second, categoryID: groceries, existing: [a]))
        for rules in [[a, b], [b, a]] {
            let engine = RuleCategorizer(rules: rules + BuiltInRules.all)
            #expect(engine.suggest(for: first)?.ruleID == a.id)
            #expect(engine.suggest(for: second)?.ruleID == b.id)
            #expect(engine.suggest(for: third) == nil)
            let fourth = transaction("LUNA", account: Account.ID(), mcc: 5812)
            let another = transaction("LUNA", account: fourth.accountID, mcc: 5411)
            let groups = UncategorizedReview.groups([third, fourth, another], rules: rules)
            #expect(Set(groups.map(\.id)).count == 3)
            #expect(groups.allSatisfy { $0.conflict?.reason == .categories && $0.transactions.count == 1 })
            let group = try #require(groups.first { $0.transactions == [third] })
            let c = try #require(UncategorizedReview.assign(group, to: taxi, always: true, rules: rules).rule)
            let resolved = RuleCategorizer(rules: rules + [c])
            #expect(resolved.apply(to: [first, second, third, fourth]).map(\.categoryID) == [cafes, groceries, taxi, nil])
        }
    }

    @Test("Уточнение части группового ответа сохраняет остальные счета и не побеждает в новом банке")
    func narrowerAnswer() throws {
        let first = transaction("LUNA")
        let second = transaction("LUNA", account: otherBank)
        let third = transaction("LUNA", account: Account.ID())
        let group = try #require(UncategorizedReview.groups([first, second]).first)
        let common = try #require(UncategorizedReview.assign(group, to: cafes, always: true, rules: []).rule)
        let special = try #require(AlwaysRule.make(for: second, categoryID: taxi, existing: [common]))
        let engine = RuleCategorizer(rules: [common, special])
        #expect(engine.apply(to: [first, second, third]).map(\.categoryID) == [cafes, taxi, nil])
    }
}

extension CategoryBackfillTests {
    @Test("Полный снимок запрещает спорное назначение без повторного чтения или записи истории")
    func noSecondHistoryRead() async throws {
        struct Rules: CategoryRuleRepository {
            let rule: CategoryRule
            func rules() async throws -> [CategoryRule] { [rule] }
            func merchantHistory(for keys: Set<String>) async throws -> MerchantHistory {
                Issue.record("Повторное чтение истории из базы")
                return MerchantHistory()
            }
            func save(_ rule: CategoryRule) async throws { Issue.record("Запись правила") }
            func delete(_ id: CategoryRule.ID) async throws { Issue.record("Удаление правила") }
        }
        let saved = transaction("LUNA") { $0.categoryID = FinanceCategory.systemID(for: "groceries") }
        let pending = transaction("LUNA")
        let store = Store([saved, pending])
        let rule = try #require(AlwaysRule.make(for: transaction("LUNA"), categoryID: FinanceCategory.systemID(for: "gifts"),
                                               existing: []))
        let engine = RuleBasedTransactionCategorizer(repository: Rules(rule: rule))
        #expect(try await CategoryBackfill.run(transactions: store, categorizer: engine) == 0)
        #expect(store.stored == [saved, pending])
    }
}
