import Categorization
import Domain
import Foundation
import GRDB
@testable import Persistence
import Testing

extension CategoryEvidenceTests {
    @Test("Заголовок не снимает признак перевода при импорте и повторной раскладке",
          arguments: [false, true], [false, true])
    func transferInPaymentHeader(scoped: Bool, reverse: Bool) async throws {
        let db = try AppDatabase.inMemory()
        let other = Account(name: "Другой банк", kind: .card, currency: .byn, bankID: "test.b")
        var saved = purchase("LUNA", category: gifts, locked: true)
        saved.mcc = 5812
        saved.accountID = reverse ? other.id : card.id
        let rule = CategoryRule(conditions: scoped ? [.merchantKey("luna"), .merchantSide(.expense)] : [.merchantKey("luna")],
                                categoryID: gifts, origin: .user)
        try await GRDBImportRepository(database: db).commitImport(accounts: [card, other], transactions: [saved], links: [])
        let rules = GRDBCategoryRuleRepository(database: db)
        try await rules.save(rule)
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        var target = purchase("CARD PAYMENT FROM LUNA")
        target.accountID = reverse ? card.id : other.id
        let imported = try await engine.categorize([target])
        let recalculated = try await engine.categorizeHistory([saved, target])
        #expect(imported.first?.categoryID == nil)
        #expect(recalculated.last?.categoryID == nil)
        #expect(imported.first == recalculated.last)
        #expect(!rule.matches(target) && !CategoryRule.Condition.merchantKey("luna").matches(target))
        #expect(AlwaysRule.make(for: target, categoryID: gifts, existing: []) == nil)
        #expect(AlwaysRule.affected(by: rule, in: [target]).isEmpty)
        let group = try #require(UncategorizedReview.groups([target], rules: [rule]).first)
        #expect(!group.canCreateRule && group.conflict == nil)
        // Код самой строки остаётся независимым источником категории.
        for code in [5812, 5411] {
            target.mcc = code
            let withCode = try await engine.categorize([target])
            let history = try await engine.categorizeHistory([saved, target])
            #expect(withCode.first == history.last && withCode.first?.categoryEvidence?.reason == .mcc)
            #expect(withCode.first?.categoryEvidence?.ruleID != rule.id)
        }
    }

    @Test("Старое правило v5 для карточной покупки не переходит на банковский бренд",
          arguments: [false, true], [false, true])
    func oldCardPrefixKey(isRefund: Bool, removeOriginal: Bool) async throws {
        let db = try AppDatabase.inMemory()
        let other = Account(name: "Другой банк", kind: .card, currency: .byn, bankID: "test.b")
        let saved = isRefund ? refund("REFUND BANK CARD PAYMENT LUNA", category: gifts)
            : purchase("BANK CARD PAYMENT LUNA", category: gifts, locked: true)
        let old = CategoryRule(
            conditions: [.merchantKey("luna bank"), .merchantSide(.expense)], categoryID: gifts, origin: .user,
            confirmation: .init(keyVersion: 5, contexts: [.init(saved)])
        )
        try await GRDBImportRepository(database: db).commitImport(accounts: [card, other], transactions: [saved], links: [])
        let rules = GRDBCategoryRuleRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        try await rules.save(old)
        if removeOriginal {
            try await transactions.delete(saved.id)
            #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
            #expect(try await rules.rules() == [old])
        }
        let engine = RuleBasedTransactionCategorizer(repository: rules, categories: GRDBCategoryRepository(database: db))
        var target = isRefund ? refund("REFUND LUNA BANK") : purchase("LUNA BANK")
        #expect(try await engine.categorize([target]) == [target])
        target.accountID = other.id
        #expect(try await engine.categorize([target]) == [target])
        try await transactions.save([target])
        let before = try await transactions.transactions(TransactionQuery())
        let group = try #require(UncategorizedReview.groups(before, rules: [old]).first)
        #expect(group.conflict?.reason == .keyVersion)
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 0)
        #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(before))
        let answer = UncategorizedReview.assign(group, to: groceries, always: true, rules: [old])
        let current = try #require(answer.rule)
        try await transactions.save(answer.updated, with: current)
        #expect(try await engine.categorize([target]).first?.categoryEvidence?.ruleID == current.id)
        #expect(Set(try await rules.rules()) == [old, current])
        var shop = purchase("BANK CARD PAYMENT LUNA")
        shop.accountID = other.id
        #expect(try await engine.categorize([shop]) == [shop])
    }

    @Test("Подтверждённое правило магазина v5 сохраняется при наличии одноимённого банка")
    func compatibleV5Shop() async throws {
        let db = try AppDatabase.inMemory()
        let shop = purchase("LUNA", category: groceries, locked: true)
        let bank = purchase("LUNA BANK", category: gifts, locked: true)
        try await GRDBImportRepository(database: db).commitImport(accounts: [card], transactions: [bank, shop], links: [])
        let old = CategoryRule(
            conditions: [.merchantKey("luna"), .merchantSide(.expense)], categoryID: groceries, origin: .user,
            confirmation: .init(keyVersion: 5, contexts: [.init(shop)])
        )
        let rules = GRDBCategoryRuleRepository(database: db)
        try await rules.save(old)
        var target = purchase("BANK CARD PAYMENT LUNA")
        target.accountID = Account.ID()
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        #expect(try await engine.categorize([target]).first?.categoryEvidence?.ruleID == old.id)
        #expect(try await rules.rules() == [old])
    }

    /// Явный возврат в выписке имеет положительную сумму и остаётся на стороне покупок.
    private func refund(_ raw: String, category: FinanceCategory.ID? = nil) -> FinanceTransaction {
        var item = purchase(raw, category: category, locked: category != nil)
        item.amount = Money(minorUnits: 50, currency: .byn)
        item.kind = .income
        return item
    }

    @Test("Общая пометка возврата из восстановленного правила не объединяет продавцов без истории",
          arguments: [("Возврат покупки Retail BLR MINSK", "покупки"), ("REFUND Retail KAZ ALMATY", "refund"),
                      ("REFUND Retail GEO TBILISI BANK CARD PAYMENT", "refund"),
                      ("REFUND BANK CARD PAYMENT KAZ ALMATY", "refund"),
                      ("Возврат покупки CARD PAYMENT POL,WARSZAWA", "покупки")],
          [false, true])
    func restoredRefundMarker(value: (String, String), reverse: Bool) async throws {
        let (prefix, key) = value
        let source = try AppDatabase.inMemory()
        let other = Account(name: "Другой банк", kind: .card, currency: .byn, bankID: "test.b")
        let accounts = GRDBAccountRepository(database: source)
        try await accounts.save(card)
        try await accounts.save(other)
        let old = CategoryRule(conditions: [.merchantKey(key)], categoryID: gifts, origin: .user)
        try await GRDBCategoryRuleRepository(database: source).save(old)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        try source.exportBackup(to: file)
        let db = try AppDatabase.inMemory()
        try db.restoreBackup(from: file)
        let rules = GRDBCategoryRuleRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let engine = RuleBasedTransactionCategorizer(repository: rules, categories: GRDBCategoryRepository(database: db))
        let restored = try await rules.rules()
        try #require(restored == [old])
        try #require(try await transactions.transactions(TransactionQuery()).isEmpty)
        var luna = refund("\(prefix) LUNA")
        var nova = refund("\(prefix) NOVA")
        luna.accountID = reverse ? other.id : card.id
        nova.accountID = reverse ? card.id : other.id
        let rows = reverse ? [nova, luna] : [luna, nova]
        #expect(rows.allSatisfy { MerchantNormalizer.key($0.merchantRaw) == key })
        #expect(try await engine.categorize(rows) == rows)
        #expect(AlwaysRule.affected(by: old, in: rows).isEmpty)
        try await transactions.save(rows)
        let before = try await transactions.transactions(TransactionQuery())
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 0)
        #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(before))
        let groups = UncategorizedReview.groups(before, rules: restored)
        #expect(groups.count == 2)
        #expect(groups.allSatisfy { $0.conflict?.reason == .weakKey && $0.conflict?.categories.isEmpty == true })
        let question = try #require(groups.first { $0.transactions.map(\.id) == [luna.id] })
        let choice = UncategorizedReview.assign(question, to: groceries, always: true, rules: restored)
        let rule = try #require(choice.rule)
        #expect(rule.conditions.contains(.merchantKey("luna")))
        try await transactions.save(choice.updated, with: rule)
        #expect(try await engine.categorize([luna, nova]).map(\.categoryID) == [groceries, nil])
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 0)
        #expect(Set(try await rules.rules()) == [old, rule])
    }

    @Test("Старое правило возврата проверяет MCC и категории по истории продавца при любом порядке банков",
          arguments: ["REFUND LUNA", "Возврат покупки LUNA", "REFUND BANK CARD PAYMENT LUNA",
                      "Возврат покупки BANK CARD PAYMENT LUNA", "Retail KAZ ALMATY REFUND BANK CARD PAYMENT LUNA",
                      "Retail GEO TBILISI Возврат покупки BANK CARD PAYMENT LUNA"], [false, true])
    func legacyRefundHistory(raw: String, reverse: Bool) async throws {
        let db = try AppDatabase.inMemory()
        let other = Account(name: "Другой банк", kind: .card, currency: .byn, bankID: "test.b")
        let rules = GRDBCategoryRuleRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let old = CategoryRule(conditions: [.merchantKey(MerchantNormalizer.key(raw))], categoryID: gifts, origin: .user)
        var saved = refund(raw, category: gifts)
        saved.mcc = 5812
        saved.accountID = reverse ? other.id : card.id
        var target = refund(raw)
        target.accountID = reverse ? card.id : other.id
        try await GRDBImportRepository(database: db).commitImport(accounts: [card, other], transactions: [saved], links: [])
        try await rules.save(old)
        let engine = RuleBasedTransactionCategorizer(repository: rules, categories: GRDBCategoryRepository(database: db))
        #expect(try await engine.categorize([target]) == [target])
        try await transactions.save([target])
        let before = try await transactions.transactions(TransactionQuery())
        let group = try #require(UncategorizedReview.groups(before, rules: [old]).first)
        #expect(group.conflict?.reason == .mcc && group.conflict?.conflictingMCC == 5812)
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 0)
        #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(before))
        try await transactions.delete(saved.id)
        // Тот же продавец без пометки о возврате даёт другое основание для отказа.
        var conflicting = purchase("LUNA", category: groceries, locked: true)
        conflicting.accountID = saved.accountID
        try await transactions.save([conflicting])
        #expect(try await engine.categorize([target]) == [target])
        let items = try await transactions.transactions(TransactionQuery())
        #expect(UncategorizedReview.groups(items, rules: [old]).first?.conflict?.reason == .categories)
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 0)
        #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(items))
        try await transactions.delete(conflicting.id)
        #expect(try await engine.categorize([target]).first?.categoryEvidence?.ruleID == old.id)
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 1)
        #expect(try await rules.rules() == [old])
    }

    @Test("Старое правило возврата не переносится, если прежний ключ остался именем другого продавца",
          arguments: [false, true], [false, true])
    func reverseLegacyRefundCollision(reverse: Bool, withCatalog: Bool) async throws {
        let db = try AppDatabase.inMemory()
        let other = Account(name: "Другой банк", kind: .card, currency: .byn, bankID: "test.b")
        let rules = GRDBCategoryRuleRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let salary = FinanceCategory.systemID(for: "salary")
        let key = "покупки luna"
        let old = CategoryRule(conditions: [.merchantKey(key)], categoryID: gifts, origin: .user)
        var saved = refund("ПОКУПКИ LUNA: возврат", category: salary)
        saved.accountID = reverse ? other.id : card.id
        var target = refund("Возврат покупки LUNA")
        target.accountID = reverse ? card.id : other.id
        try #require(AlwaysRule.merchantKey(for: saved) == key && AlwaysRule.merchantKey(for: target) == "luna")
        try #require(old.matches(target) && saved.mcc == nil && target.mcc == nil)
        try await GRDBImportRepository(database: db).commitImport(accounts: [card, other], transactions: [saved], links: [])
        try await rules.save(old)

        let history = try await rules.merchantHistory(for: [key])
        #expect(history.hasCollision(saved: key, current: "luna", side: .expense))
        #expect(history.categories(for: key, side: .expense).isEmpty)
        #expect(history.categories(for: key, side: .income) == [salary])
        let engine = RuleBasedTransactionCategorizer(
            repository: rules, categories: withCatalog ? GRDBCategoryRepository(database: db) : nil, builtIn: []
        )
        #expect(try await engine.categorize([target]) == [target])
        let kinds = try await rules.categoryKinds()
        let rows = reverse ? [target, saved] : [saved, target]
        #expect(try await engine.categorizeHistory(rows) == rows)
        let index = QuickReview.SuggestionIndex(rows, categoryKinds: kinds)
        let group = try #require(UncategorizedReview.groups(rows, rules: [old], index: index).first)
        #expect(group.conflict?.reason == .keyVersion && group.conflict?.categories == [gifts])
        #expect(AlwaysRule.affected(by: old, in: rows, categoryKinds: kinds).isEmpty)

        try await transactions.save([target])
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 0)
        // Без второго продавца переход между формами имени снова однозначен.
        try await transactions.delete(saved.id)
        #expect(try await engine.categorize([target]).first?.categoryEvidence?.ruleID == old.id)
        #expect(try await rules.rules() == [old])
    }

    @Test("После восстановления прежний общий ключ магазина и банка требует нового подтверждения", arguments: [
        ("OZON BANK", "OZON", false, false), ("WILDBERRIES BANK", "WILDBERRIES", true, false),
        ("REFUND LUNA BANK", "REFUND LUNA", false, false),
        ("REFUND LUNA BANK", "REFUND LUNA", false, true),
        ("LUNA BANK", "BANK CARD PAYMENT LUNA", true, false),
        ("REFUND LUNA BANK", "REFUND BANK CARD PAYMENT LUNA", false, false),
    ])
    func oldServiceKey(bankName: String, name: String, scoped: Bool, manualIncome: Bool) async throws {
        let source = try AppDatabase.inMemory()
        let other = Account(name: "Другой банк", kind: .card, currency: .byn, bankID: "test.b")
        let isRefund = bankName.hasPrefix("REFUND")
        let saved = isRefund ? refund(bankName, category: gifts) : purchase(bankName, category: gifts, locked: true)
        let key = MerchantNormalizer.key(bankName)
        let old = CategoryRule(conditions: scoped ? [.merchantKey(key), .merchantSide(.expense)] : [.merchantKey(key)],
                               categoryID: gifts, origin: .user,
                               confirmation: scoped ? .init(keyVersion: 4, contexts: [.init(saved)]) : nil)
        try await GRDBImportRepository(database: source).commitImport(accounts: [card, other], transactions: [saved], links: [])
        try await GRDBCategoryRuleRepository(database: source).save(old)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        try source.exportBackup(to: file)
        let db = try AppDatabase.inMemory()
        try db.restoreBackup(from: file)
        let rules = GRDBCategoryRuleRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let engine = RuleBasedTransactionCategorizer(repository: rules, categories: GRDBCategoryRepository(database: db))
        if manualIncome {
            let original = try #require(try await transactions.transactions(TransactionQuery()).first)
            let salary = FinanceCategory.systemID(for: "salary")
            var edited = original
            edited.categoryID = salary
            try await transactions.saveReview([edited], replacing: [original], rule: nil)
            let service = try #require(AlwaysRule.merchantKey(for: edited))
            let history = try await rules.merchantHistory(for: [service])
            #expect(history.categories(for: service, side: .expense).isEmpty)
            #expect(history.categories(for: service, side: .income) == [salary])
        }
        let sameAccount = isRefund ? refund(name) : purchase(name)
        var target = isRefund ? refund(name) : purchase(name)
        target.accountID = other.id
        #expect(try await engine.categorize([sameAccount]) == [sameAccount])
        #expect(try await engine.categorize([target]) == [target])
        try await transactions.save([target])
        let before = try await transactions.transactions(TransactionQuery())
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 0)
        #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(before))
        let kinds = try await rules.categoryKinds()
        let index = QuickReview.SuggestionIndex(before, categoryKinds: kinds)
        let group = try #require(UncategorizedReview.groups(before, rules: [old], index: index).first)
        #expect(group.conflict?.reason == .keyVersion && group.transactions.map(\.id) == [target.id])
        #expect(AlwaysRule.affected(by: old, in: before, categoryKinds: kinds).isEmpty)
        let answer = UncategorizedReview.assign(group, to: groceries, always: true, rules: [old])
        let current = try #require(answer.rule)
        #expect(current.id != old.id && current.confirmation?.keyVersion == RuleMerchantKey.version)
        try await transactions.save(answer.updated, with: current)
        #expect(try await engine.categorize([target]).first?.categoryEvidence?.ruleID == current.id)
        #expect(Set(try await rules.rules()) == [old, current])
        // Ранее подтверждённый счёт с тем же MCC тоже требует уточнения.
        // Новый ответ для него не удаляет старое правило или выбор другого банка.
        if scoped {
            #expect(try await engine.categorize([sameAccount]) == [sameAccount])
            let local = try #require(AlwaysRule.make(for: sameAccount, categoryID: groceries, existing: [old, current]))
            try await rules.save(local)
            let resolved = try await engine.categorize([sameAccount, target])
            #expect(resolved.map { $0.categoryEvidence?.ruleID } == [local.id, current.id])
            #expect(Set(try await rules.rules()) == [old, current, local])
        }
        let final = try await transactions.transactions(TransactionQuery())
        #expect(final.first { $0.id == saved.id } == before.first { $0.id == saved.id })
    }

    @Test("Ограничение с холда не исчезает при распознавании наличных, взноса или своего счёта", arguments: [
        ("ATM LUNA", "LUNA", false), ("BANK CARD PAYMENT ATM LUNA", "LUNA", false),
        ("LUNA на свою карту", "LUNA СВОЮ", false),
        ("CREDIT ATM LUNA", "LUNA", true), ("PST 123 LUNA", "PST LUNA", true),
        ("CASH-IN 123 LUNA", "IN LUNA", true), ("REFUND ATM LUNA", "LUNA", true),
    ], [false, true])
    func postedContext(row: (String, String, Bool), reverse: Bool) async throws {
        let (raw, name, credit) = row
        let db = try AppDatabase.inMemory()
        let other = Account(name: "Другой банк", kind: .card, currency: .byn)
        let rules = GRDBCategoryRuleRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        let isIncome = credit && !raw.hasPrefix("REFUND")
        let category = isIncome ? FinanceCategory.systemID(for: "salary") : gifts
        var hold = purchase(raw)
        hold.accountID = reverse ? other.id : card.id
        if credit {
            hold.amount = Money(minorUnits: 100, currency: .byn)
            hold.kind = .income
        }
        hold.mcc = 5812
        hold.isPending = true
        var target = purchase(name)
        target.accountID = reverse ? card.id : other.id
        if isIncome {
            target.amount = hold.amount
            target.kind = .income
        }
        let key = try #require(AlwaysRule.merchantKey(for: hold))
        try #require(AlwaysRule.merchantKey(for: target) == key)
        var posted = hold
        posted.isPending = false
        posted.mcc = nil
        posted.categoryID = category
        posted.categoryLocked = true
        posted.retainHoldMCC(5812)
        #expect(AlwaysRule.merchantKey(for: posted) == nil)
        #expect(posted.mcc == nil && posted.historyMCC == 5812)
        try await GRDBImportRepository(database: db).commitImport(
            accounts: [card, other], transactions: [posted], links: []
        )
        let legacy = CategoryRule(conditions: [.merchantKey(key)], categoryID: category, origin: .user)
        var source = target
        source.accountID = hold.accountID
        let modern = try #require(AlwaysRule.make(for: source, categoryID: category, existing: []))
        let kinds = try await rules.categoryKinds()
        for rule in [legacy, modern] {
            try await rules.save(rule)
            #expect(try await engine.categorize([target]) == [target])
            let items = reverse ? [target, posted] : [posted, target]
            #expect(try await engine.categorizeHistory(items) == items)
            let index = QuickReview.SuggestionIndex(items, categoryKinds: kinds)
            let group = try #require(UncategorizedReview.groups(items, rules: [rule], index: index).first)
            #expect(group.conflict?.reason == .mcc && group.conflict?.conflictingMCC == 5812)
            #expect(AlwaysRule.affected(by: rule, in: items, categoryKinds: kinds).isEmpty)
            try await rules.delete(rule.id)
        }
        try await rules.save(legacy)
        try await transactions.save([target])
        let before = try await transactions.transactions(TransactionQuery())
        let sourceRow = try #require(before.first { $0.id == posted.id })
        let futureRow = try #require(before.first { $0.id == target.id })
        #expect(before.count == 2 && futureRow.categoryID == nil)
        #expect(sourceRow.mcc == nil && sourceRow.confirmedHoldMCC == 5812 && sourceRow.categoryID == category)
        #expect(try await rules.rules() == [legacy])
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 0)
        #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(before))
    }

    @Test("Восстановленное правило LUNA не переносит исключение для MCC кафе в банк без кода",
          arguments: [false, true], [false, true])
    func legacySourceMCC(scoped: Bool, pending: Bool) async throws {
        let source = try AppDatabase.inMemory()
        let other = Account(name: "Другой банк", kind: .card, currency: .byn, bankID: "test.b")
        var saved = purchase("LUNA", category: gifts, locked: true)
        saved.mcc = 5812
        saved.isPending = pending
        let rule = CategoryRule(conditions: scoped ? [.merchantKey("luna"), .merchantSide(.expense)] : [.merchantKey("luna")],
                                categoryID: gifts, origin: .user)
        try await GRDBImportRepository(database: source).commitImport(accounts: [card, other], transactions: [saved], links: [])
        try await GRDBCategoryRuleRepository(database: source).save(rule)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        try source.exportBackup(to: file)
        let db = try AppDatabase.inMemory()
        try db.restoreBackup(from: file)
        let rules = GRDBCategoryRuleRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let engine = RuleBasedTransactionCategorizer(repository: rules, categories: GRDBCategoryRepository(database: db))
        var target = purchase("LUNA")
        target.accountID = other.id
        #expect(try await engine.categorize([target]) == [target])
        try await transactions.save([target])
        let before = try await transactions.transactions(TransactionQuery())
        let group = try #require(UncategorizedReview.groups(before, rules: [rule]).first)
        #expect(group.transactions.map(\.id) == [target.id])
        #expect(group.conflict?.reason == .mcc && group.conflict?.conflictingMCC == 5812)
        #expect(group.conflict?.categories == [gifts, FinanceCategory.systemID(for: "cafes")])
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 0)
        #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(before))
        #expect(try await rules.rules() == [rule])
    }

    @Test("Ответ за холд ограничивает перенос после удаления правила, автоматический сосед его не заменяет",
          arguments: [false, true], [false, true])
    func holdHistoryAfterDeletion(modern: Bool, reverse: Bool) async throws {
        let db = try AppDatabase.inMemory()
        let other = Account(name: "Другой банк", kind: .card, currency: .byn, bankID: "test.b")
        let rules = GRDBCategoryRuleRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        var source = purchase("LUNA")
        source.accountID = reverse ? other.id : card.id
        var target = purchase("LUNA")
        target.accountID = reverse ? card.id : other.id
        let rule = modern ? try #require(AlwaysRule.make(for: source, categoryID: gifts, existing: []))
            : CategoryRule(conditions: [.merchantKey("luna")], categoryID: gifts, origin: .user)
        var hold = source
        hold.mcc = 5812
        hold.isPending = true
        let group = try #require(UncategorizedReview.groups([hold]).first)
        let answer = UncategorizedReview.assign(group, to: gifts, always: true, rules: [rule])
        let local = try #require(answer.rule)
        let manual = try #require(answer.updated.first)
        var copy = hold
        copy.id = FinanceTransaction.ID()
        let auto = try #require(RuleCategorizer(rules: [local]).apply(to: [copy]).first)
        try #require(auto.categoryEvidence?.userConfirmed == false && manual.categoryEvidence?.userConfirmed == true)
        try await GRDBImportRepository(database: db).commitImport(
            accounts: [card, other], transactions: reverse ? [manual, auto] : [auto, manual], links: []
        )
        try await rules.save(local)
        try await rules.delete(local.id)
        #expect(try await engine.categorize([target]) == [target])
        try await rules.save(rule)
        #expect(try await engine.categorize([target]) == [target])
        try await transactions.save([target])
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 0)
        let before = try await transactions.transactions(TransactionQuery())
        let question = try #require(UncategorizedReview.groups(before, rules: [rule]).first)
        #expect(question.conflict?.reason == .mcc && question.conflict?.conflictingMCC == 5812)
        #expect(AlwaysRule.affected(by: rule, in: before).isEmpty)
        try await transactions.delete(manual.id)
        #expect(try await engine.categorize([target]).first?.categoryEvidence?.ruleID == rule.id)
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 1)
        let after = try await transactions.transactions(TransactionQuery())
        #expect(after.first { $0.id == auto.id } == before.first { $0.id == auto.id })
        #expect(after.first { $0.id == target.id }?.categoryEvidence?.userConfirmed == false)
        #expect(try await rules.rules() == [rule])
    }

    @Test("Неявный возврат с расходной категорией блокирует перенос при импорте и раскладке",
          arguments: [false, true])
    func unmarkedRefundPreventsTransfer(withCatalog: Bool) async throws {
        let db = try AppDatabase.inMemory()
        let other = Account(name: "Другой банк", kind: .card, currency: .byn, bankID: "test.b")
        var refund = purchase("LUNA", category: groceries, locked: true)
        refund.amount = Money(minorUnits: 50, currency: .byn)
        refund.kind = .income
        try await GRDBImportRepository(database: db).commitImport(accounts: [card, other], transactions: [refund], links: [])
        let rules = GRDBCategoryRuleRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let rule = try #require(AlwaysRule.make(for: purchase("LUNA"), categoryID: gifts, existing: []))
        try await rules.save(rule)
        let catalog = GRDBCategoryRepository(database: db)
        var hidden = try #require(try await catalog.categories().first { $0.id == groceries })
        hidden.isHidden = true
        try await catalog.save(hidden)
        let engine = RuleBasedTransactionCategorizer(repository: rules, categories: withCatalog ? catalog : nil)
        var target = purchase("LUNA")
        target.accountID = other.id
        #expect(try await engine.categorize([target]) == [target])
        try await transactions.save([target])
        let before = try await transactions.transactions(TransactionQuery())
        let kinds = try await rules.categoryKinds()
        let index = QuickReview.SuggestionIndex(before, categoryKinds: kinds)
        let group = try #require(UncategorizedReview.groups(before, rules: [rule], index: index).first)
        #expect(group.conflict?.reason == .categories)
        #expect(Set(group.conflict?.categories ?? []) == [gifts, groceries])
        #expect(AlwaysRule.affected(by: rule, in: before, categoryKinds: kinds).isEmpty)
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 0)
        #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(before))
        #expect(try await rules.rules() == [rule])
    }

    @Test("Восстановление сохраняет точное правило без метаданных и не расширяет его на новые написания",
          arguments: ["v17-transaction-posted-at", "v19-posting-exclusions-per-batch"])
    func legacyMerchantBackup(migration: String) async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        let source = try DatabaseQueue(path: file.path)
        try AppDatabase.migrator.migrate(source, upTo: migration)
        let old = CategoryRule(conditions: [.merchantKey("евроопт"), .merchantSide(.expense)],
                               categoryID: gifts, origin: .user)
        let saved = purchase("ЕВРООПТ 17", category: gifts)
        let locked = purchase("ЕВРООПТ 18", locked: true)
        let pending = purchase("ЕВРООПТ 19")
        try await source.write { db in
            try AccountRecord(card).insert(db)
            for item in [saved, locked, pending] { try TransactionRecord(item).insert(db) }
            // Формат старой базы задаём явно, независимо от актуального кодировщика.
            let json = String(decoding: try JSONEncoder().encode(old.conditions), as: UTF8.self)
            try db.execute(sql: """
                INSERT INTO categoryRules (id, conditions, categoryID, priority, origin, createdAt, updatedAt)
                VALUES (?, ?, ?, 0, 'user', ?, ?)
                """, arguments: [old.id.rawValue, json, old.categoryID.rawValue, date, date])
        }
        try source.close()
        let db = try AppDatabase.inMemory()
        try db.restoreBackup(from: file)
        let rules = GRDBCategoryRuleRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let engine = RuleBasedTransactionCategorizer(repository: rules, builtIn: [])
        #expect(try await rules.rules() == [old])
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 1)
        let rows = try await transactions.transactions(TransactionQuery())
        #expect(rows.contains(saved) && rows.contains(locked))
        let assigned = try #require(rows.first { $0.id == pending.id })
        #expect(assigned.categoryID == gifts && assigned.categoryEvidence?.ruleID == old.id)
        #expect(assigned.categoryEvidence?.merchantKeyVersion == RuleMerchantKey.legacyVersion)
        #expect(assigned.categoryEvidence?.userConfirmed == false)
        var cafe = purchase("ЕВРООПТ 20")
        cafe.mcc = 5812
        let variant = purchase("EVROOPT 21")
        #expect(try await engine.categorize([cafe, variant]) == [cafe, variant])
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 0)
        #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(rows))
        #expect(try await rules.rules() == [old])
    }

    @Test("Подтверждение и источник переживают восстановление. Повторный ответ не обновляет правило")
    func confirmedMerchantBackup() async throws {
        let source = try AppDatabase.inMemory()
        try await GRDBAccountRepository(database: source).save(card)
        let transactions = GRDBTransactionRepository(database: source)
        var payment = purchase("Retail BLR MINSK ЕВРООПТ 42")
        payment.fingerprint = "original"
        let group = try #require(UncategorizedReview.groups([payment]).first)
        let answer = UncategorizedReview.assign(group, to: gifts, always: true, rules: [])
        let rule = try #require(answer.rule)
        try await transactions.save(answer.updated, with: rule)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        try source.exportBackup(to: file)
        let restored = try AppDatabase.inMemory()
        try restored.restoreBackup(from: file)
        let rules = GRDBCategoryRuleRepository(database: restored)
        let stored = try await rules.rules()
        #expect(stored == [rule] && stored.first?.confirmation?.contexts == [CategoryRule.Context(payment)])
        let saved = try #require(try await GRDBTransactionRepository(database: restored).transactions(TransactionQuery()).first)
        #expect(saved.fingerprint == payment.fingerprint && saved.merchantRaw == payment.merchantRaw)
        #expect(saved.kind == payment.kind && saved.categoryEvidence?.reason == .user)
        #expect(saved.categoryEvidence?.userConfirmed == true && saved.categoryEvidence?.merchantKeyVersion == RuleMerchantKey.version)

        try await restored.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_rule_update BEFORE UPDATE ON categoryRules
                BEGIN SELECT RAISE(ABORT, 'Повторная запись правила'); END
                """)
        }
        try await rules.save(rule)
        var target = purchase("EVROOPT 15")
        target.accountID = Account.ID()
        let categorizer = RuleBasedTransactionCategorizer(repository: rules)
        let result = try #require(try await categorizer.categorize([target]).first)
        #expect(result.categoryID == gifts && result.categoryEvidence?.userConfirmed == false)
        #expect(result.categoryEvidence?.ruleID == rule.id && result.categoryEvidence?.merchantKeyVersion == RuleMerchantKey.version)
        #expect(try await rules.rules() == stored)
    }

    @Test("Неизвестная версия не получает доверия, новое подтверждение не уничтожает старое",
          arguments: ["LUNA", "ЕВРООПТ", "ДОДО ПИЦЦА"])
    func unknownKeyVersion(raw: String) async throws {
        let db = try AppDatabase.inMemory()
        let rules = GRDBCategoryRuleRepository(database: db)
        let row = purchase(raw)
        var unknown = try #require(AlwaysRule.make(for: row, categoryID: gifts, existing: []))
        unknown.confirmation = .init(keyVersion: 999, contexts: [.init(row)])
        try await rules.save(unknown)
        let catalog = try await rules.rules()
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        #expect(try await engine.categorize([row]) == [row])
        let group = try #require(UncategorizedReview.groups([row], rules: catalog).first)
        #expect(group.conflict?.reason == .keyVersion)
        let current = try #require(UncategorizedReview.assign(group, to: groceries, always: true, rules: catalog).rule)
        #expect(current.id != unknown.id && current.confirmation?.keyVersion == RuleMerchantKey.version)
        try await rules.save(current)
        #expect(Set(try await rules.rules()) == [unknown, current])
        #expect(try await engine.categorize([row]).first?.categoryEvidence?.ruleID == current.id)
    }

    @Test("Импорт учитывает противоречивую историю. Раскладка не меняет ни одну прежнюю строку",
          arguments: [false, true])
    func conflictingHistory(hold: Bool) async throws {
        let db = try AppDatabase.inMemory()
        let rules = GRDBCategoryRuleRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let other = Account(name: "Другой банк", kind: .card, currency: .byn, bankID: "test.b")
        let targetAccount = Account(name: "Новый счёт", kind: .card, currency: .byn, bankID: "test.c")
        let first = purchase("LUNA 11", category: gifts, locked: true)
        let rule = try #require(AlwaysRule.make(for: first, categoryID: gifts, existing: []))
        var conflicting = purchase("LUNA 12", category: groceries, locked: true)
        conflicting.accountID = other.id
        conflicting.isPending = hold
        let pending = purchase("LUNA 15", locked: true)
        try await GRDBImportRepository(database: db).commitImport(
            accounts: [card, other, targetAccount], transactions: [first, conflicting, pending], links: []
        )
        try await rules.save(rule)
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        var target = purchase("LUNA 13")
        target.accountID = targetAccount.id
        #expect(try await engine.categorize([target]) == [target])
        try await transactions.save([target])
        let before = try await transactions.transactions(TransactionQuery())
        let group = try #require(UncategorizedReview.groups(before, rules: [rule]).first)
        #expect(group.conflict?.reason == .categories)
        #expect(Set(group.conflict?.categories ?? []) == [gifts, groceries])
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 0)
        #expect(Set(try await transactions.transactions(TransactionQuery())) == Set(before))
        try await transactions.delete(conflicting.id)
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: engine) == 1)
        let final = try await transactions.transactions(TransactionQuery())
        #expect(final.first { $0.id == target.id }?.categoryID == gifts)
        // Импорт проставляет updatedAt, поэтому сравниваем со снимком из базы.
        let unchanged = before.filter { $0.id == first.id || $0.id == pending.id }
        #expect(unchanged.count == 2 && unchanged.allSatisfy(\.categoryLocked))
        #expect(Set(final.filter { $0.id != target.id }) == Set(unchanged))
    }

    @Test("Возврат без пометки в истории не спорит с доходом. Старое правило расхода не назначается доходу")
    func historySides() async throws {
        let db = try AppDatabase.inMemory()
        let rules = GRDBCategoryRuleRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        let catalog = GRDBCategoryRepository(database: db)
        let engine = RuleBasedTransactionCategorizer(repository: rules, categories: catalog)
        try await GRDBAccountRepository(database: db).save(card)
        var refund = purchase("LUNA", category: groceries, locked: true)
        refund.amount = Money(minorUnits: 50, currency: .byn)
        refund.kind = .income
        try await transactions.save([refund])
        let old = CategoryRule(conditions: [.merchantKey("luna")], categoryID: groceries, origin: .user)
        try await rules.save(old)
        var receipt = purchase("LUNA")
        receipt.accountID = Account.ID()
        receipt.amount = Money(minorUnits: 100, currency: .byn)
        receipt.kind = .income
        #expect(try await engine.categorize([receipt]) == [receipt])
        var earlier = receipt
        earlier.accountID = card.id
        let salary = FinanceCategory.systemID(for: "salary")
        let rule = try #require(AlwaysRule.make(for: earlier, categoryID: salary, existing: [old]))
        try await rules.save(rule)
        #expect(try await engine.categorize([receipt]).first?.categoryEvidence?.ruleID == rule.id)
        #expect(try await engine.categorize([purchase("LUNA")]).first?.categoryEvidence?.ruleID == old.id)
    }
}
