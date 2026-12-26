import Categorization
import Domain
import Foundation
import GRDB
@testable import Persistence
import Testing

@Suite("Перевод ключей «всегда так» на новый ключ мерчанта")
struct MerchantKeyMigrationTests {
    @Test("Старый ключ правила заменяется ключом его операций, другие условия не трогаются")
    func migratesRules() throws {
        let queue = try DatabaseQueue()
        let migrator = AppDatabase.migrator
        try migrator.migrate(queue, upTo: "v11-transfer-declined")

        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let cafes = FinanceCategory.systemID(for: "cafes")
        let raws = [
            "EVROPOCHTA BLR, MINSKIY RAYON", "EVROPOCHTA BLR, MINSKIY RAYON", "Retail GEO TBILISI SPAR",
        ]
        let evropochtaOld = MerchantKeyMigration.keyV1(raws[0])
        #expect(evropochtaOld == "evropochta minskiy rayon")
        // Ключ без операций пересчитывается из самого ключа, пустой результат оставляет как было.
        let rules = [
            CategoryRule(conditions: [.merchantKey(evropochtaOld), .amountSign(.negative)], categoryID: cafes, origin: .user),
            CategoryRule(conditions: [.merchantKey(MerchantKeyMigration.keyV1(raws[2]))], categoryID: cafes, origin: .user),
            CategoryRule(conditions: [.merchantKey("покупка товара gusto")], categoryID: cafes, origin: .user),
            CategoryRule(conditions: [.merchantKey("g")], categoryID: cafes, origin: .user),
            CategoryRule(conditions: [.merchantContains("EVROOPT")], categoryID: cafes, origin: .user),
        ]
        try queue.write { db in
            try AccountRecord(account).insert(db)
            for raw in raws {
                let transaction = FinanceTransaction(
                    accountID: account.id, bookedAt: .now,
                    amount: Money(minorUnits: -100, currency: .byn), merchantRaw: raw, source: .imported
                )
                try insertLegacyTransaction(transaction, in: db)
            }
            for rule in rules {
                try CategoryRuleRecord(rule, createdAt: .now, updatedAt: .now).insert(db)
            }
        }

        try migrator.migrate(queue)

        let migrated = try queue.read { db in
            Dictionary(uniqueKeysWithValues: try CategoryRuleRecord.fetchAll(db).compactMap(\.domain).map { ($0.id, $0.conditions) })
        }
        #expect(migrated[rules[0].id] == [.merchantKey("evropochta"), .amountSign(.negative)])
        #expect(migrated[rules[1].id] == [.merchantKey("spar")])
        #expect(migrated[rules[2].id] == [.merchantKey("gusto")])
        #expect(migrated[rules[3].id] == [.merchantKey("g")])
        #expect(migrated[rules[4].id] == [.merchantContains("EVROOPT")])
    }

    @Test("С v11 конфликт SPAR требует выбора, оба исходных правила сохраняются", arguments: [false, true])
    func keepsConflictingRules(reverseDates: Bool) throws {
        let cafes = FinanceCategory.systemID(for: "cafes")
        let groceries = FinanceCategory.systemID(for: "groceries")
        let minsk = CategoryRule(conditions: [.merchantKey("spar")], categoryID: cafes, origin: .user)
        var tbilisi = CategoryRule(conditions: [.merchantKey("geo tbilisi spar")], categoryID: groceries, origin: .user)
        let (queue, purchase) = try migrateSPAR(reverseDates ? [tbilisi, minsk] : [minsk, tbilisi])
        tbilisi.conditions = minsk.conditions

        let live = try liveRules(in: queue)
        #expect(Set(live) == [minsk, tbilisi])
        for rules in [live, Array(live.reversed())] {
            #expect(RuleCategorizer(rules: rules).suggest(for: purchase) == nil)
        }

        let answer = try #require(AlwaysRule.make(for: purchase, categoryID: cafes, existing: live))
        try queue.write { db in
            try CategoryRuleRecord(answer, createdAt: .now, updatedAt: .now).insert(db)
        }
        let saved = try liveRules(in: queue)
        #expect(Set(saved) == [minsk, tbilisi, answer])
        for rules in [saved, Array(saved.reversed())] {
            let suggestion = RuleCategorizer(rules: rules).suggest(for: purchase)
            #expect(suggestion?.ruleID == answer.id)
            #expect(suggestion?.categoryID == cafes)
        }
    }

    @Test("Только полные дубли сливаются, остаётся последнее изменённое правило с исходным UUID")
    func mergesDuplicates() throws {
        let cafes = FinanceCategory.systemID(for: "cafes")
        let old = CategoryRule(conditions: [.merchantKey("geo tbilisi spar")], categoryID: cafes, origin: .user)
        let recent = CategoryRule(conditions: [.merchantKey("spar")], categoryID: cafes, origin: .user)
        let priority = CategoryRule(conditions: recent.conditions, categoryID: cafes, priority: 1, origin: .user)
        let builtIn = CategoryRule(conditions: recent.conditions, categoryID: cafes, origin: .builtIn)
        let (queue, _) = try migrateSPAR([old, recent, priority, builtIn])
        let live = try liveRules(in: queue)
        #expect(Set(live) == [recent, priority, builtIn])
        let hidden = try queue.read { db in try CategoryRuleRecord.fetchOne(db, key: old.id.rawValue) }
        #expect(hidden?.deletedAt != nil)
    }

    @Test("После v13 ранее скрытый вариант SPAR не восстанавливается")
    func keepsPreviouslyHiddenRule() throws {
        let queue = try DatabaseQueue()
        let migrator = AppDatabase.migrator
        try migrator.migrate(queue, upTo: "v13-merchant-key-last-country")
        let date = Date(timeIntervalSince1970: 1_000)
        let hidden = CategoryRule(conditions: [.merchantKey("spar")], categoryID: FinanceCategory.systemID(for: "cafes"), origin: .user)
        let kept = CategoryRule(conditions: hidden.conditions, categoryID: FinanceCategory.systemID(for: "groceries"), origin: .user)
        try queue.write { db in
            var record = try CategoryRuleRecord(hidden, createdAt: date, updatedAt: date)
            record.deletedAt = date
            try record.insert(db)
            try CategoryRuleRecord(kept, createdAt: date, updatedAt: date).insert(db)
        }

        try migrator.migrate(queue)
        let stored = try queue.read { db in try CategoryRuleRecord.fetchOne(db, key: hidden.id.rawValue) }
        #expect(stored?.deletedAt == date)
        #expect(stored?.domain == hidden)
        #expect(try liveRules(in: queue) == [kept])
    }

    private func migrateSPAR(_ rules: [CategoryRule]) throws -> (DatabaseQueue, FinanceTransaction) {
        let queue = try DatabaseQueue()
        let migrator = AppDatabase.migrator
        try migrator.migrate(queue, upTo: "v11-transfer-declined")

        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let date = Date(timeIntervalSince1970: 1_000)
        let purchase = FinanceTransaction(
            accountID: account.id, bookedAt: date,
            amount: Money(minorUnits: -100, currency: .byn), merchantRaw: "Retail GEO TBILISI SPAR",
            source: .imported, createdAt: date, updatedAt: date
        )
        try queue.write { db in
            try AccountRecord(account).insert(db)
            try insertLegacyTransaction(purchase, in: db)
            for (index, rule) in rules.enumerated() {
                try CategoryRuleRecord(rule, createdAt: date, updatedAt: date.addingTimeInterval(Double(index))).insert(db)
            }
        }

        try migrator.migrate(queue)
        let stored = try queue.read { db in try TransactionRecord.fetchOne(db, key: purchase.id.rawValue)?.domain }
        #expect(stored == purchase)
        return (queue, purchase)
    }

    private func liveRules(in queue: DatabaseQueue) throws -> [CategoryRule] {
        try queue.read { db in
            try CategoryRuleRecord.filter(Column("deletedAt") == nil).fetchAll(db).compactMap(\.domain)
        }
    }

    @Test("v13 переводит ключи v12: код страны внутри названия больше не режет его")
    func migratesFromV12() throws {
        let queue = try DatabaseQueue()
        let migrator = AppDatabase.migrator
        try migrator.migrate(queue, upTo: "v12-merchant-key-place")

        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let raw = "SUPER TUR BLR, MINSK"
        #expect(MerchantKeyV2.key(raw) == "super")
        let rule = CategoryRule(conditions: [.merchantKey(MerchantKeyV2.key(raw))], categoryID: FinanceCategory.systemID(for: "travel"), origin: .user)
        try queue.write { db in
            try AccountRecord(account).insert(db)
            let transaction = FinanceTransaction(
                accountID: account.id, bookedAt: .now,
                amount: Money(minorUnits: -100, currency: .byn), merchantRaw: raw, source: .imported
            )
            try insertLegacyTransaction(transaction, in: db)
            try CategoryRuleRecord(rule, createdAt: .now, updatedAt: .now).insert(db)
        }

        try migrator.migrate(queue)

        let conditions = try queue.read { db in
            try CategoryRuleRecord.fetchOne(db, key: rule.id.rawValue)?.domain?.conditions
        }
        #expect(conditions == [.merchantKey("super tur")])
    }

    @Test("С v11 до конца: разные мерчанты не сливаются, верный ключ не меняется")
    func fullPathKeepsDistinctRules() throws {
        let queue = try DatabaseQueue()
        let migrator = AppDatabase.migrator
        try migrator.migrate(queue, upTo: "v11-transfer-declined")

        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let travel = FinanceCategory.systemID(for: "travel")
        let subscriptions = FinanceCategory.systemID(for: "subscriptions")
        let raws = ["Retail NLD BOOKING.COM", "Retail USA PAYPAL.COM", "SUPER TUR BLR, MINSK", "SUPER BLR, MINSK"]
        let rules = raws.map { raw in
            CategoryRule(conditions: [.merchantKey(MerchantKeyMigration.keyV1(raw))], categoryID: travel, origin: .user)
        }
        #expect(rules.map(\.conditions) == [
            [.merchantKey("nld booking com")], [.merchantKey("usa paypal com")],
            [.merchantKey("super tur")], [.merchantKey("super")],
        ])
        try queue.write { db in
            try AccountRecord(account).insert(db)
            for raw in raws {
                let transaction = FinanceTransaction(
                    accountID: account.id, bookedAt: .now,
                    amount: Money(minorUnits: -100, currency: .byn), merchantRaw: raw, source: .imported
                )
                try insertLegacyTransaction(transaction, in: db)
            }
            for (index, rule) in rules.enumerated() {
                var rule = rule
                if index == 1 { rule.categoryID = subscriptions }
                try CategoryRuleRecord(rule, createdAt: .now, updatedAt: .now).insert(db)
            }
        }

        try migrator.migrate(queue)

        let live = try queue.read { db in
            try CategoryRuleRecord.filter(Column("deletedAt") == nil).fetchAll(db).compactMap(\.domain)
        }
        let byID = Dictionary(uniqueKeysWithValues: live.map { ($0.id, $0) })
        #expect(live.count == 4)
        #expect(byID[rules[0].id]?.conditions == [.merchantKey("booking com")])
        #expect(byID[rules[1].id]?.conditions == [.merchantKey("paypal com")])
        #expect(byID[rules[1].id]?.categoryID == subscriptions)
        #expect(byID[rules[2].id]?.conditions == [.merchantKey("super tur")])
        #expect(byID[rules[3].id]?.conditions == [.merchantKey("super")])
    }

    @Test("Ключ без операций теряет только служебные слова: «super tur» не становится «super»")
    func keyWithoutTransactions() throws {
        let queue = try DatabaseQueue()
        let migrator = AppDatabase.migrator
        try migrator.migrate(queue, upTo: "v12-merchant-key-place")
        let rule = CategoryRule(conditions: [.merchantKey("super tur")], categoryID: FinanceCategory.systemID(for: "travel"), origin: .user)
        try queue.write { db in
            try CategoryRuleRecord(rule, createdAt: .now, updatedAt: .now).insert(db)
        }

        try migrator.migrate(queue)

        let conditions = try queue.read { db in
            try CategoryRuleRecord.fetchOne(db, key: rule.id.rawValue)?.domain?.conditions
        }
        #expect(conditions == [.merchantKey("super tur")])
        #expect(MerchantNormalizer.withoutServiceWords("покупка товара gusto") == "gusto")
    }
}
