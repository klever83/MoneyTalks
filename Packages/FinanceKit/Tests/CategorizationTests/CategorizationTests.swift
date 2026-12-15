import Categorization
import Domain
import Foundation
import Testing

@Suite("Категоризация")
struct CategorizationTests {
    @Test("Нормализация мерчанта", arguments: [
        ("EVROOPT 123 MINSK BY", "Evroopt"),
        ("YANDEX*GO 4455 MINSK", "Yandex Go"),
        ("  Gippo  ", "Gippo"),
    ])
    func normalize(raw: String, expected: String) {
        #expect(MerchantNormalizer.normalize(raw) == expected)
    }

    @Test("Правило пользователя важнее встроенного")
    func userRuleWins() {
        let groceries = FinanceCategory.ID()
        let cafes = FinanceCategory.ID()
        let categorizer = RuleCategorizer(rules: [
            CategoryRule(conditions: [.mccRange(5411...5411)], categoryID: groceries, priority: 100, origin: .builtIn),
            CategoryRule(conditions: [.merchantContains("evroopt")], categoryID: cafes, origin: .user),
        ])
        let transaction = FinanceTransaction(
            accountID: Account.ID(), bookedAt: .now,
            amount: Money(minorUnits: -1000, currency: .byn),
            merchantRaw: "EVROOPT 123", merchantNormalized: "Evroopt", mcc: 5411, source: .imported
        )
        let suggestion = categorizer.suggest(for: transaction)
        #expect(suggestion?.categoryID == cafes)
        #expect(suggestion?.confidence == 1)
    }

    @Test("Без совпадений подсказки нет")
    func noMatch() {
        let categorizer = RuleCategorizer(rules: [
            CategoryRule(conditions: [.merchantEquals("Gippo")], categoryID: FinanceCategory.ID(), origin: .builtIn),
        ])
        let transaction = FinanceTransaction(
            accountID: Account.ID(), bookedAt: .now,
            amount: Money(minorUnits: -1000, currency: .byn), merchantRaw: "Santa", source: .manual
        )
        #expect(categorizer.suggest(for: transaction) == nil)
    }
}

@Suite("Встроенные правила")
struct BuiltInRulesTests {
    let categorizer = RuleCategorizer(rules: BuiltInRules.all)

    func transaction(_ merchant: String, minor: Int64 = -1000, mcc: Int? = nil) -> FinanceTransaction {
        FinanceTransaction(
            accountID: Account.ID(), bookedAt: .now,
            amount: Money(minorUnits: minor, currency: .byn),
            merchantRaw: merchant, mcc: mcc, source: .imported
        )
    }

    func key(_ merchant: String, minor: Int64 = -1000, mcc: Int? = nil) -> FinanceCategory.ID? {
        categorizer.suggest(for: transaction(merchant, minor: minor, mcc: mcc))?.categoryID
    }

    @Test("Мерчанты Беларуси", arguments: [
        ("EVROOPT 123 MINSK BY", "groceries"),
        ("Магазин ГИППО", "groceries"),
        ("YANDEX*GO 4455 MINSK", "taxi"),
        ("Пополнение МТС", "telecom"),
        ("A1 internet", "telecom"),
        ("APTEKA 12 BELFARMACIYA", "health"),
        ("NETFLIX.COM", "subscriptions"),
        ("BELARUSNEFT AZS 45", "transport"),
    ])
    func merchants(merchant: String, expected: String) {
        #expect(key(merchant) == FinanceCategory.systemID(for: expected))
    }

    @Test("Короткие названия не находятся внутри других слов", arguments: [
        "PALMIRA", "PIZZALAND", "VALIDOL", "GUBERNIYA", "MELODEX", "ZARAFSHAN",
    ])
    func noMatchesInsideWords(merchant: String) {
        #expect(key(merchant) == nil)
    }

    @Test("Среди равных по приоритету побеждает самое длинное совпадение")
    func longestMatchWins() {
        #expect(key("SILVER SCREEN GREEN CITY") == FinanceCategory.systemID(for: "entertainment"))
        #expect(key("GREEN CITY") == FinanceCategory.systemID(for: "groceries"))
    }

    @Test("Короткие названия совпадают только отдельным словом")
    func wordsNeedBoundaries() {
        #expect(key("МТСБАНК ОПЛАТА") == nil)
        #expect(key("SA1NT SHOP") == nil)
        #expect(key("A1") == FinanceCategory.systemID(for: "telecom"))
        #expect(key("KFC Galleria") == FinanceCategory.systemID(for: "cafes"))
    }

    @Test("MCC, если мерчант неизвестен", arguments: [
        (5411, "groceries"), (5812, "cafes"), (4121, "taxi"), (5912, "health"), (4511, "travel"), (3012, "travel"),
    ])
    func mcc(code: Int, expected: String) {
        #expect(key("SOME SHOP", mcc: code) == FinanceCategory.systemID(for: expected))
    }

    @Test("Мерчант важнее MCC")
    func merchantBeatsMCC() {
        #expect(key("YANDEX GO", mcc: 5411) == FinanceCategory.systemID(for: "taxi"))
    }

    @Test("Зарплата только поступлением")
    func salaryIsIncomeOnly() {
        #expect(key("Зарплата за октябрь", minor: 150_000) == FinanceCategory.systemID(for: "salary"))
        #expect(key("Зарплата за октябрь", minor: -150_000) == nil)
    }

    @Test("ID встроенных правил уникальны и стабильны")
    func stableIDs() {
        let ids = BuiltInRules.all.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(BuiltInRules.all.allSatisfy { $0.origin == .builtIn })
    }
}

@Suite("Категоризация операций")
struct TransactionCategorizerTests {
    final class StubRules: CategoryRuleRepository, @unchecked Sendable {
        var stored: [CategoryRule]
        init(_ rules: [CategoryRule] = []) { stored = rules }
        func rules() async throws -> [CategoryRule] { stored }
        func save(_ rule: CategoryRule) async throws { stored.append(rule) }
        func delete(_ id: CategoryRule.ID) async throws { stored.removeAll { $0.id == id } }
    }

    let groceries = FinanceCategory.systemID(for: "groceries")
    let gifts = FinanceCategory.systemID(for: "gifts")

    func evroopt(_ change: (inout FinanceTransaction) -> Void = { _ in }) -> FinanceTransaction {
        var transaction = FinanceTransaction(
            accountID: Account.ID(), bookedAt: .now,
            amount: Money(minorUnits: -1000, currency: .byn),
            merchantRaw: "EVROOPT 123", source: .imported
        )
        change(&transaction)
        return transaction
    }

    @Test("Пустая категория заполняется, правило пользователя важнее встроенного")
    func fillsEmptyCategory() async throws {
        let builtInOnly = RuleBasedTransactionCategorizer(repository: StubRules())
        #expect(try await builtInOnly.categorize([evroopt()]).first?.categoryID == groceries)

        let userRule = CategoryRule(conditions: [.merchantContains("evroopt")], categoryID: gifts, origin: .user)
        let withUser = RuleBasedTransactionCategorizer(repository: StubRules([userRule]))
        #expect(try await withUser.categorize([evroopt()]).first?.categoryID == gifts)
    }

    @Test("При отмене между операциями категоризация не возвращает частичный результат")
    func interruptCategorization() {
        let engine = RuleCategorizer(rules: BuiltInRules.all)
        var checks = 0
        #expect(throws: CancellationError.self) {
            _ = try engine.apply(to: [evroopt(), evroopt(), evroopt()]) {
                checks += 1
                if checks == 2 { throw CancellationError() }
            }
        }
        #expect(checks == 2)
    }

    @Test("Отмена прерывает и импорт по правилу продавца, и повторную раскладку всей истории",
          arguments: [false, true])
    func cancelledMerchantCategorization(completeHistory: Bool) async throws {
        let source = evroopt { $0.categoryID = gifts }
        let rule = try #require(AlwaysRule.make(for: source, categoryID: gifts, existing: []))
        let categorizer = RuleBasedTransactionCategorizer(repository: StubRules([rule]))
        let target = evroopt()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            if completeHistory { return try await categorizer.categorizeHistory([source, target]) }
            return try await categorizer.categorize([target])
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test("Закреплённая, уже выбранная категория и переводы не меняются")
    func keepsUserChoices() async throws {
        let categorizer = RuleBasedTransactionCategorizer(repository: StubRules())
        let locked = evroopt { $0.categoryLocked = true }
        let chosen = evroopt { $0.categoryID = gifts }
        let transfer = evroopt { $0.kind = .transfer }
        let result = try await categorizer.categorize([locked, chosen, transfer])
        #expect(result[0].categoryID == nil)
        #expect(result[1].categoryID == gifts)
        #expect(result[2].categoryID == nil)
    }
}

@Suite("Правило «всегда так»")
struct AlwaysRuleTests {
    @Test("Ключ мерчанта один у разных точек сети", arguments: [
        ("EVROOPT 123 MINSK BY", "evroopt"),
        ("EVROOPT 7", "evroopt"),
        ("EVROOPT 45 GRODNO", "evroopt"),
        ("YANDEX*GO 4455 MINSK", "yandex go"),
        ("Retail BLR MINSK EVROOPT 123", "evroopt"),
        ("Безналичная оплата EVROOPT 12", "evroopt"),
        ("Оплата услуг ЕРИП МТС 375291234567", "мтс"),
        // Место после кода страны: перед мерчантом уходят код и город, после — всё до конца.
        ("Retail GEO TBILISI SPAR", "spar"),
        ("Retail GEO Tbilisi WD-40 LLC", "wd llc"),
        ("Retail GBR Hornchurch XTIX/xtix.ai", "xtix xtix ai"),
        ("EVROPOCHTA BLR, MINSKIY RAYON", "evropochta"),
        ("YANDEX.EDA BLR, MINSK", "yandex eda"),
        ("MOBILE BANK BLR, MINSK", "mobile"),
        // Без города после кода уходит только код, город — одно слово по пробелам.
        ("Retail BLR EVROOPT 12", "evroopt"),
        ("Retail NLD BOOKING.COM", "booking com"),
        ("Retail IRL ITUNES.COM APPLE.COM/BILL", "apple com bill"),
        ("CH Debit BLR MINSK P2P SDBO NO FEE", ""),
        // Код страны внутри названия: место режется по последнему коду.
        ("SUPER TUR BLR, MINSK", "super tur"),
        // Название, которое начинается с кода страны, не трогается.
        ("USA NAILS MINSK BY", "usa nails"),
        // Альфа-Банк: «покупка товара» и «G» из «G.MINSK».
        ("g MINSK Покупка товара / получение услуг TRANSPORT", "transport"),
        ("WARSZAWA Покупка товара / получение услуг SHOP ABROAD", "shop abroad"),
        ("TRANSPORT PAYBYCARD.BY g MINSK", "transport paybycard"),
        ("Оплата товаров и услуг ERIP/ BLR MINSK", ""),
    ])
    func merchantKey(raw: String, expected: String) {
        #expect(MerchantNormalizer.key(raw) == expected)
    }

    @Test("P2P, ЕРИП и переводы без мерчанта не получают «всегда так»", arguments: [
        "CH Debit BLR MINSK P2P SDBO NO FEE",
        "Оплата услуг ЕРИП 1234567",
        "Перевод с карты на карту",
        "Поступление на счёт",
        "Перевод на карту другого банка",
        "P2P Пинск",
    ])
    func noRuleWithoutMerchant(raw: String) {
        let transaction = FinanceTransaction(
            accountID: Account.ID(), bookedAt: .now, amount: Money(minorUnits: -100, currency: .byn),
            merchantRaw: raw, source: .imported
        )
        #expect(AlwaysRule.make(for: transaction, categoryID: FinanceCategory.systemID(for: "gifts"), existing: []) == nil)
    }

    @Test("Пустой ключ в правиле ни с чем не совпадает")
    func emptyKeyNeverMatches() {
        let transaction = FinanceTransaction(
            accountID: Account.ID(), bookedAt: .now, amount: Money(minorUnits: -100, currency: .byn),
            merchantRaw: "P2P 123", source: .imported
        )
        #expect(!CategoryRule.Condition.merchantKey("").matches(transaction))
    }

    @Test("Затрагивает только незакреплённые операции мерчанта с другой категорией")
    func affected() throws {
        let account = Account.ID()
        let gifts = FinanceCategory.systemID(for: "gifts")
        func make(_ merchant: String, category: FinanceCategory.ID? = nil, locked: Bool = false, kind: FinanceTransaction.Kind? = nil) -> FinanceTransaction {
            FinanceTransaction(
                accountID: account, bookedAt: .now, amount: Money(minorUnits: -100, currency: .byn),
                merchantRaw: merchant, categoryID: category, categoryLocked: locked, kind: kind, source: .imported
            )
        }
        let rule = try #require(AlwaysRule.make(for: make("EVROOPT 1"), categoryID: gifts, existing: []))
        let candidates = [
            make("EVROOPT 2"),
            make("EVROOPT 3", category: gifts),
            make("EVROOPT 4", locked: true),
            make("EVROOPT 5", kind: .transfer),
            make("GIPPO 6"),
        ]
        #expect(AlwaysRule.affected(by: rule, in: candidates).map(\.merchantRaw) == ["EVROOPT 2"])
    }
}
