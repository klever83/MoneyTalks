import Categorization
import Domain
import Foundation
@testable import Persistence
import Testing

extension CategoryEvidenceTests {
    @Test("Скрытие оставляет правило действующим, после удаления повторная запись запрещена")
    func deletedRuleTarget() async throws {
        let db = try AppDatabase.inMemory()
        let rules = GRDBCategoryRuleRepository(database: db)
        let catalog = GRDBCategoryRepository(database: db)
        let transactions = GRDBTransactionRepository(database: db)
        try await GRDBAccountRepository(database: db).save(card)
        var category = FinanceCategory(name: "Выбор", systemImage: "bag", colorHex: "#224466", kind: .expense)
        category.isHidden = true
        try await catalog.save(category)
        let item = purchase("LUNA")
        let rule = try #require(AlwaysRule.make(for: item, categoryID: category.id, existing: []))
        let answer = item.applying(rule.evidence(userConfirmed: true))
        try await transactions.save([answer], with: rule)
        try #require(try await rules.rules() == [rule])
        try await catalog.delete(category.id)
        await #expect(throws: CategoryError.unavailable) { try await rules.save(rule) }
        await #expect(throws: CategoryError.unavailable) { try await transactions.save([answer]) }
        #expect(try await rules.rules().isEmpty)
        let current = try await transactions.transactions(TransactionQuery())
        #expect(current.first?.categoryID == nil && current.first?.categoryEvidence == nil)
    }

    @Test("Удаление категории между ответом и записью отменяет всю анкету вместе с правилом",
          arguments: ["ответ", "правило", "оба", "пустая группа"])
    func reviewAfterCategoryDeletion(mode: String) async throws {
        let db = try AppDatabase.inMemory()
        let transactions = GRDBTransactionRepository(database: db)
        let rules = GRDBCategoryRuleRepository(database: db)
        let catalog = GRDBCategoryRepository(database: db)
        try await GRDBAccountRepository(database: db).save(card)
        let custom = FinanceCategory(name: "Выбор", systemImage: "bag", colorHex: "#224466", kind: .expense)
        try await catalog.save(custom)
        try await transactions.save([purchase("LUNA"), purchase("NOVA")])
        let originals = try await transactions.transactions(TransactionQuery())
        let ruleID = mode == "ответ" ? gifts : custom.id
        let rule = try #require(AlwaysRule.make(for: originals[0], categoryID: ruleID, existing: []))
        var changes = originals
        changes[0].categoryID = gifts
        changes[1].categoryID = mode == "правило" ? gifts : custom.id
        for index in changes.indices { changes[index].categoryLocked = true }
        try await catalog.delete(custom.id)
        let onlyRule = mode == "пустая группа"
        await #expect(throws: CategoryError.unavailable) {
            try await transactions.saveReview(onlyRule ? [] : changes, replacing: onlyRule ? [] : originals, rule: rule)
        }
        #expect(try await rules.rules().isEmpty)
        #expect(try await transactions.transactions(TransactionQuery()) == originals)
    }

    @Test("Запоздалая раскладка не оживляет удалённую категорию, сохраняя независимые назначения")
    func fillAfterCategoryDeletion() async throws {
        let db = try AppDatabase.inMemory()
        let transactions = GRDBTransactionRepository(database: db)
        let catalog = GRDBCategoryRepository(database: db)
        try await GRDBAccountRepository(database: db).save(card)
        let custom = FinanceCategory(name: "Выбор", systemImage: "bag", colorHex: "#224466", kind: .expense)
        try await catalog.save(custom)
        try await transactions.save([purchase("LUNA"), purchase("NOVA")])
        let originals = try await transactions.transactions(TransactionQuery())
        var next = originals
        next[0].categoryID = custom.id
        next[1].categoryID = gifts
        try await catalog.delete(custom.id)
        #expect(try await transactions.fillCategories(next) == 1)
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.contains(originals[0]))
        #expect(saved.first { $0.id == next[1].id }?.categoryID == gifts)
    }
}
