import Categorization
import Domain
import Foundation
import GRDB
@testable import Persistence
import Testing

/// В тестовых базах v11–v15 ещё нет столбца основания из текущего TransactionRecord.
func insertLegacyTransaction(_ transaction: FinanceTransaction, in db: Database) throws {
    let row = TransactionRecord(transaction)
    try db.execute(sql: """
        INSERT INTO transactions
            (id, accountID, bookedAt, amountMinor, currencyCode, currencyDigits, merchantRaw,
             merchantNormalized, categoryID, categoryLocked, kind, source, createdAt, updatedAt)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, arguments: [
            row.id, row.accountID, row.bookedAt, row.amountMinor, row.currencyCode, row.currencyDigits,
            row.merchantRaw, row.merchantNormalized, row.categoryID, row.categoryLocked, row.kind,
            row.source, row.createdAt, row.updatedAt,
        ])
}

@Suite("Основание автоматической категории")
struct CategoryEvidenceTests {
    let card = Account(name: "Карта", kind: .card, currency: .byn)
    let groceries = FinanceCategory.systemID(for: "groceries")
    let gifts = FinanceCategory.systemID(for: "gifts")
    let date = Date(timeIntervalSince1970: 1_000)

    func purchase(_ merchant: String, category: FinanceCategory.ID? = nil, locked: Bool = false) -> FinanceTransaction {
        FinanceTransaction(
            accountID: card.id, bookedAt: date, amount: Money(minorUnits: -100, currency: .byn),
            merchantRaw: merchant, categoryID: category, categoryLocked: locked, source: .imported,
            createdAt: date, updatedAt: date
        )
    }

    @Test("Снимок прежнего формата с одним MCC использует имя проведения")
    func legacyDecisionContext() throws {
        var posted = purchase("LUNA", category: gifts, locked: true)
        posted.retainHoldMCC(5812)
        var record = TransactionRecord(posted)
        let data = Data(try #require(record.categoryEvidence).utf8)
        var fields = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        fields["holdMerchant"] = nil
        record.categoryEvidence = String(decoding: try JSONSerialization.data(withJSONObject: fields), as: UTF8.self)
        #expect(record.domain == posted)
        record.categoryID = groceries.rawValue
        #expect(record.domain.holdDecisionSource == nil)
    }

    @Test("Запоздалая раскладка сверяет исходную операцию и оставляет независимую заметку",
          arguments: ["знак", "тип", "сумма", "дата", "имя", "описание", "MCC", "холд", "отказ", "заметка", "отмена правки"])
    func fillSnapshot(change: String) async throws {
        let db = try AppDatabase.inMemory()
        let transactions = GRDBTransactionRepository(database: db)
        try await GRDBAccountRepository(database: db).save(card)
        try await transactions.save([purchase("LUNA")])
        let source = try #require(try await transactions.transactions(TransactionQuery()).first)
        let suggested = source.applying(CategoryEvidence(categoryID: gifts, reason: .user, ruleID: CategoryRule.ID(),
                                                         rulesVersion: nil, userConfirmed: false))
        var actual = source
        switch change {
        case "знак": actual.amount = actual.amount.absolute
        case "тип": actual.kind = .income
        case "сумма": actual.amount.minorUnits -= 1
        case "дата": actual.bookedAt.addTimeInterval(60)
        case "имя": actual.merchantNormalized = "NOVA"
        case "описание": actual.merchantRaw = "NOVA"
        case "MCC": actual.mcc = 5812
        case "холд": actual.isPending = true
        case "отказ": actual.transferDeclined = true
        case "отмена правки":
            actual.merchantNormalized = "NOVA"
            try await transactions.save([actual])
            actual = source
        default: break
        }
        actual.note = "Поздняя заметка"
        try await transactions.save([actual])
        let unchanged = change == "заметка" || change == "отмена правки"
        let count = try await transactions.fillCategories([suggested])
        let after = try #require(try await transactions.transactions(TransactionQuery()).first)
        let expected = unchanged ? suggested.categoryEvidence : nil
        #expect(count == (unchanged ? 1 : 0))
        #expect(after.categoryEvidence == expected)
        #expect(after.categoryID == expected?.categoryID && after.note == actual.note)
        #expect(after.amount == actual.amount && after.kind == actual.kind)
    }

    @Test("Старое превью не заменяет решённую операцию новой строкой с тем же ID")
    func protectedImportID() async throws {
        let db = try AppDatabase.inMemory()
        let transactions = GRDBTransactionRepository(database: db)
        let imports = GRDBImportRepository(database: db)
        try await GRDBAccountRepository(database: db).save(card)
        var row = purchase("LU NA")
        row.fingerprint = "h:purchase"
        let stale = row
        row.categoryID = gifts
        row.categoryLocked = true
        row.retainHoldMCC(5812, merchantRaw: "LUNA")
        try await transactions.save([row])
        let saved = try await transactions.transactions(TransactionQuery())
        await #expect(throws: ImportCommitError.transactionChanged) {
            try await imports.commitImport(accounts: [], transactions: [stale], links: [])
        }
        #expect(try await transactions.transactions(TransactionQuery()) == saved)
        try await transactions.delete(row.id)
        await #expect(throws: ImportCommitError.transactionChanged) {
            try await imports.commitImport(accounts: [], transactions: [stale], links: [])
        }
        #expect(try await transactions.transactions(TransactionQuery()).isEmpty)
    }

    @Test("Восстановление оборванной пары оставляет новое решение и исходный контекст", arguments: [false, true])
    func repairPairWithDecision(locked: Bool) async throws {
        let db = try AppDatabase.inMemory()
        let transactions = GRDBTransactionRepository(database: db)
        try await GRDBAccountRepository(database: db).save(card)
        let evidence = CategoryEvidence(categoryID: gifts, reason: .user, ruleID: CategoryRule.ID(),
                                        rulesVersion: nil, userConfirmed: true)
        var chosen = purchase("LU NA").applying(evidence)
        chosen.categoryLocked = locked
        chosen.note = "Новое решение"
        chosen.retainHoldMCC(5812, merchantRaw: "LUNA")
        chosen.transferPairID = UUID()
        try await transactions.save([chosen])
        try await db.writer.write { db in try repairBrokenTransferPairs(in: db) }
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.transferPairID == nil && saved.kind == .expense && saved.note == chosen.note)
        #expect(saved.categoryID == gifts && saved.categoryEvidence == chosen.categoryEvidence)
        #expect(saved.holdDecisionSource?.merchantRaw == "LUNA" && saved.historyMCC == 5812)
    }

    @Test("Ошибка второй операции откатывает и правило мерчанта, и первое назначение")
    func rollbackMerchantAnswer() async throws {
        let database = try AppDatabase.inMemory()
        let transactions = GRDBTransactionRepository(database: database)
        let rules = GRDBCategoryRuleRepository(database: database)
        try await GRDBAccountRepository(database: database).save(card)
        var second = purchase("LUNA")
        second.bookedAt = date.addingTimeInterval(60)
        try await transactions.save([purchase("LUNA"), second])
        let snapshot = try await transactions.transactions(TransactionQuery())
        let group = try #require(UncategorizedReview.groups(snapshot).first)
        let answer = UncategorizedReview.assign(group, to: gifts, always: true, rules: [])

        // Ошибка возможна только после записи правила и первой категории в той же транзакции.
        try await database.writer.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_second_assignment BEFORE UPDATE OF categoryID ON transactions
                WHEN EXISTS (SELECT 1 FROM categoryRules)
                 AND EXISTS (SELECT 1 FROM transactions WHERE categoryID IS NOT NULL)
                BEGIN SELECT RAISE(ABORT, 'Ошибка второго назначения'); END
                """)
        }
        do {
            try await transactions.saveReview(answer.updated, replacing: group.transactions, rule: answer.rule)
            Issue.record("Ожидалась ошибка второго назначения")
        } catch let error as DatabaseError {
            #expect(error.message == "Ошибка второго назначения")
        }
        #expect(try await rules.rules().isEmpty)
        #expect(try await transactions.transactions(TransactionQuery()) == snapshot)
    }

    @Test("Импорт, правка заметки и восстановление копии сохраняют решение встроенного правила")
    func importAndBackup() async throws {
        let database = try AppDatabase.inMemory()
        let transactions = GRDBTransactionRepository(database: database)
        let rules = RuleCategorizer(rules: BuiltInRules.all)
        var payment = purchase("GREEN CAFE")
        payment.mcc = 5411
        let suggestion = try #require(rules.suggest(for: payment))
        try await GRDBImportRepository(database: database).commitImport(
            accounts: [card], transactions: rules.apply(to: [payment]), links: []
        )
        var saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        let evidence = try #require(saved.categoryEvidence)
        #expect(saved.categoryID == groceries && evidence.categoryID == groceries)
        #expect(evidence.reason == .mcc && evidence.rulesVersion == BuiltInRules.version)
        #expect(evidence.ruleID != nil && evidence.ruleID == suggestion.ruleID)
        saved.note = "Покупка"
        try await transactions.save([saved])

        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        try database.exportBackup(to: file)
        let target = try AppDatabase.inMemory()
        try target.restoreBackup(from: file)
        let restored = try await GRDBTransactionRepository(database: target).transactions(TransactionQuery())
        #expect(restored.first?.categoryEvidence == evidence)
        #expect(restored.first?.note == "Покупка")
    }

    @Test("Неизвестное или повреждённое основание не мешает чтению истории", arguments: ["{}", "{", "null"])
    func unreadableEvidence(raw: String) async throws {
        let database = try AppDatabase.inMemory()
        let rules = RuleCategorizer(rules: BuiltInRules.all)
        let payments = rules.apply(to: [purchase("EVROOPT"), purchase("EVROOPT")])
        try await GRDBImportRepository(database: database).commitImport(accounts: [card], transactions: payments, links: [])
        try await database.writer.write { db in
            try db.execute(sql: "UPDATE transactions SET categoryEvidence = ? WHERE id = ?",
                           arguments: [raw, payments[0].id.rawValue])
        }
        let rows = try await GRDBTransactionRepository(database: database).transactions(TransactionQuery())
        try #require(rows.count == 2)
        #expect(rows.allSatisfy { $0.categoryID == groceries })
        #expect(rows.contains { $0.id == payments[0].id && $0.categoryEvidence == nil })
        #expect(rows.contains { $0.id == payments[1].id && $0.categoryEvidence != nil })
    }

    @Test("Правило поступлений не записывает основание нулевой операции")
    func positiveEvidence() throws {
        var zero = purchase("LUNA")
        zero.amount = Money(minorUnits: 0, currency: .byn)
        var income = purchase("LUNA")
        income.amount = Money(minorUnits: 100, currency: .byn)
        let rule = CategoryRule(conditions: [.merchantKey("luna"), .amountSign(.positive)],
                                categoryID: gifts, origin: .user)
        let rows = AlwaysRule.apply(rule, to: [zero, income])
        try #require(rows.count == 2)
        #expect(rows[0] == zero && rows[0].categoryEvidence == nil)
        #expect(rows[1].categoryEvidence?.ruleID == rule.id)
    }

    @Test("Назначение категории нулевой операции не создаёт правило для будущих платежей")
    func zeroOnly() throws {
        var zero = purchase("LUNA")
        zero.amount = Money(minorUnits: 0, currency: .byn)
        let group = try #require(UncategorizedReview.groups([zero]).first)
        let choice = UncategorizedReview.assign(group, to: gifts, always: true, rules: [])
        #expect(choice.rule == nil)
        let saved = try #require(choice.updated.first)
        #expect(saved.categoryID == gifts && saved.categoryLocked && saved.categoryEvidence == nil)
    }

    @Test("Копия v15 не получает выдуманных оснований, раскладка заполняет только пустые категории")
    func legacyBackupAndBackfill() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        defer { try? FileManager.default.removeItem(at: file) }
        let source = try DatabaseQueue(path: file.path)
        try AppDatabase.migrator.migrate(source, upTo: "v15-opening-balance-history")
        let old = [
            purchase("EVROOPT", category: groceries),
            purchase("EVROOPT", category: gifts, locked: true),
            purchase("EVROOPT", locked: true),
        ]
        let pending = purchase("EVROOPT")
        let other = purchase("KFC")
        try await source.write { db in
            try AccountRecord(card).insert(db)
            for row in old + [pending, other] { try insertLegacyTransaction(row, in: db) }
        }
        try source.close()

        let database = try AppDatabase.inMemory()
        try database.restoreBackup(from: file)
        let transactions = GRDBTransactionRepository(database: database)
        let rules = GRDBCategoryRuleRepository(database: database)
        let rule = CategoryRule(conditions: [.merchantEquals("EVROOPT")], categoryID: gifts, origin: .user)
        try await rules.save(rule)
        let categorizer = RuleBasedTransactionCategorizer(repository: rules)
        #expect(try await transactions.transactions(TransactionQuery()).allSatisfy { $0.categoryEvidence == nil })
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: categorizer) == 2)
        try await rules.delete(rule.id)
        #expect(try await CategoryBackfill.run(transactions: transactions, categorizer: categorizer) == 0)
        let saved = try await transactions.transactions(TransactionQuery())
        for original in old { #expect(saved.contains(original)) }
        let assigned = try #require(saved.first { $0.id == pending.id })
        let evidence = try #require(assigned.categoryEvidence)
        #expect(assigned.categoryID == gifts && !assigned.categoryLocked)
        #expect(evidence.reason == .user && evidence.ruleID == rule.id && evidence.rulesVersion == nil)
        let builtIn = try #require(saved.first { $0.id == other.id }?.categoryEvidence)
        #expect(builtIn.reason == .merchant && builtIn.rulesVersion == BuiltInRules.version)
    }

    @Test("Повторное «всегда так» обновляет основание, связь снимает только автоматическое назначение")
    func reapplyAndLink() async throws {
        let database = try AppDatabase.inMemory()
        let transactions = GRDBTransactionRepository(database: database)
        let imports = GRDBImportRepository(database: database)
        let payment = purchase("EVROOPT")
        let rule = try #require(AlwaysRule.make(for: payment, categoryID: groceries, existing: []))
        let first = AlwaysRule.apply(rule, to: [payment])
        try await imports.commitImport(accounts: [card], transactions: first, links: [])
        let changed = try #require(AlwaysRule.make(for: payment, categoryID: gifts, existing: [rule]))
        try await transactions.save(AlwaysRule.apply(changed, to: first), with: changed)

        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.categoryID == gifts && saved.categoryEvidence?.categoryID == gifts)
        #expect(saved.categoryEvidence?.ruleID == rule.id && saved.categoryEvidence?.reason == .user)
        #expect(saved.categoryEvidence?.userConfirmed == true)
        await #expect(throws: ImportCommitError.transactionChanged) {
            try await imports.commitImport(
                accounts: [], transactions: [], links: [TransferLink(transactionID: payment.id, pairID: UUID())]
            )
        }
        #expect(try await transactions.transactions(TransactionQuery()) == [saved])

        let auto = RuleCategorizer(rules: [changed]).apply(to: [purchase("EVROOPT")])
        let repeated = try #require(auto.first)
        try #require(repeated.categoryEvidence?.userConfirmed == false && repeated.categoryID == gifts)
        try await transactions.save(auto)
        try await imports.commitImport(
            accounts: [], transactions: [], links: [TransferLink(transactionID: repeated.id, pairID: UUID())]
        )
        let linked = try #require(try await transactions.transactions(TransactionQuery()).first { $0.id == repeated.id })
        #expect(linked.kind == .transfer && linked.categoryID == nil && linked.categoryEvidence == nil)
    }

    @Test("Смена категории, закрепление и перевод очищают основание в модели и при сохранении")
    func changes() async throws {
        let database = try AppDatabase.inMemory()
        try await GRDBAccountRepository(database: database).save(card)
        let transactions = GRDBTransactionRepository(database: database)
        let rules = RuleCategorizer(rules: BuiltInRules.all)
        var rows = rules.apply(to: [purchase("EVROOPT"), purchase("EVROOPT"), purchase("EVROOPT")])
        try await transactions.save(rows)
        rows[0].categoryID = gifts
        rows[1].categoryLocked = true
        rows[2].kind = .transfer
        #expect(rows.allSatisfy { $0.categoryEvidence == nil })
        try await transactions.save(rows)
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.allSatisfy { $0.categoryEvidence == nil })
        #expect(saved.contains { $0.id == rows[1].id && $0.categoryID == groceries && $0.categoryLocked })
    }

    @Test("Прямое изменение операции удаляет основание из SQLite", arguments: [
        "categoryID = (SELECT id FROM categories WHERE systemKey = 'gifts')",
        "categoryID = NULL", "categoryLocked = 1", "kind = 'transfer'",
    ])
    func directSQL(change: String) async throws {
        let database = try AppDatabase.inMemory()
        let rules = RuleCategorizer(rules: BuiltInRules.all)
        try await GRDBImportRepository(database: database).commitImport(
            accounts: [card], transactions: rules.apply(to: [purchase("EVROOPT")]), links: []
        )
        try await database.writer.write { db in
            #expect(try Bool.fetchOne(db, sql: "SELECT categoryEvidence IS NOT NULL FROM transactions") == true)
            try db.execute(sql: "UPDATE transactions SET \(change)")
            #expect(try Bool.fetchOne(db, sql: "SELECT categoryEvidence IS NULL FROM transactions") == true)
        }
    }
}
