import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    @Test("При проведении и откате только выбранный повтор LUNA сохраняет ответ анкеты",
          arguments: [nil, 5812, 6010, 6011, 9999] as [Int?], [false, true])
    func postedMerchantDecision(code: Int?, removeRule: Bool) async throws {
        let pending = ParsedRow(
            bookedAt: Self.day, amount: Money(minorUnits: -700, currency: .byn),
            description: "LUNA", isPending: true
        )
        let first = makeModel(FakeParser(rows: [pending, pending]))
        await first.open(try file("holds.csv", "Холды"))
        await first.confirm()
        try #require(first.phase == .done(imported: 2))
        let holds = try await transactions.transactions(TransactionQuery())
        let accountID = try #require(holds.first?.accountID)
        let key = ImportDeduplicator.fingerprint(for: pending, accountID: accountID, occurrence: 1)
        let chosen = try #require(holds.first { $0.fingerprint == key })
        let sibling = try #require(holds.first { $0.id != chosen.id })
        let gifts = FinanceCategory.systemID(for: "gifts")
        let group = try #require(UncategorizedReview.groups([chosen]).first)
        let answer = UncategorizedReview.assign(group, to: gifts, always: true, rules: [])
        let rule = try #require(answer.rule)
        let evidence = try #require(answer.updated.first?.categoryEvidence)
        try #require(evidence.userConfirmed == true)
        try await transactions.saveReview(answer.updated, replacing: [chosen], rule: rule)
        let auto = RuleCategorizer(rules: [rule]).apply(to: [sibling])
        try #require(auto.first?.categoryEvidence?.userConfirmed == false)
        try await transactions.save(auto)
        let rules = GRDBCategoryRuleRepository(database: database)
        if removeRule { try await rules.delete(rule.id) }

        var posted = pending
        posted.isPending = false
        posted.mcc = code
        let second = makeModel(FakeParser(rows: [posted, posted]))
        let observing = Task { await second.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { second.accounts.count == 1 }
        let url = try file("posted.csv", "Проведение")
        await second.open(url)
        let plan = try #require(second.plan)
        let fingerprint = ImportDeduplicator.fingerprint(for: posted, accountID: accountID, occurrence: 1)
        let replacement = try #require(plan.newTransactions.first { $0.fingerprint == fingerprint })
        #expect(plan.replacedHoldByTransactionID[replacement.id]?.id == chosen.id)
        #expect(replacement.categoryEvidence == evidence && replacement.categoryID == gifts)
        #expect(replacement.mcc == code && !replacement.categoryLocked && replacement.kind == .expense)
        let neighbor = try #require(plan.newTransactions.first { $0.id != replacement.id })
        #expect(neighbor.categoryEvidence?.userConfirmed != true)
        #expect((neighbor.categoryID == gifts) == (!removeRule && code == nil))
        let cash = code == 6010 || code == 6011
        if cash { #expect(plan.walletTransactions.count == 1 && neighbor.kind == .transfer) }
        await second.confirm()
        try #require(second.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        let row = try #require(saved.first { $0.id == replacement.id })
        #expect(row.categoryEvidence == evidence && !row.isPending)
        #expect(try await rules.rules() == (removeRule ? [] : [rule]))
        if !cash {
            let other = try #require(AlwaysRule.make(
                for: row, categoryID: FinanceCategory.systemID(for: "groceries"), existing: [rule]
            ))
            #expect(AlwaysRule.affected(by: other, in: [row]).isEmpty)
        }
        let target = FinanceTransaction(accountID: Account.ID(), bookedAt: Self.day, amount: pending.amount,
                                        merchantRaw: "LUNA", source: .imported)
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        if code != nil && !removeRule {
            #expect(try await engine.categorize([target]) == [target])
            #expect(try await engine.categorizeHistory([row, target]) == [row, target])
            let question = try #require(UncategorizedReview.groups([row, target], rules: [rule]).first)
            #expect(question.conflict?.reason == .mcc && question.conflict?.conflictingMCC == code)
            if cash { #expect(AlwaysRule.merchantKey(for: row) == nil) }
        }

        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        let restored = try await transactions.transactions(TransactionQuery())
        let original = try #require(restored.first { $0.id == chosen.id })
        #expect(restored.count == 2 && original.isPending && original.categoryEvidence == evidence)
        let afterRollback = try await engine.categorize([target])
        #expect(afterRollback.first?.categoryID == (removeRule ? nil : gifts))
        await second.open(url)
        let repeated = try #require(second.plan?.newTransactions.first { $0.fingerprint == fingerprint })
        #expect(repeated.categoryEvidence == evidence && repeated.mcc == code)
    }

    @Test("MOBILE BANK с MCC 6011 не передаёт решение соседнему платежу без MCC",
          arguments: [false, true])
    func separateChannelPayments(holdFirst: Bool) async throws {
        let hold = ParsedRow(
            bookedAt: Self.day, amount: Money(minorUnits: -700, currency: .byn),
            description: "MOBILE BANK", mcc: 6011, isPending: true
        )
        let neighbor = ParsedRow(
            bookedAt: Self.day.addingTimeInterval(86_400), amount: hold.amount, description: hold.description
        )
        let order = holdFirst ? [hold, neighbor] : [neighbor, hold]
        for (index, row) in order.enumerated() {
            let model = makeModel(FakeParser(rows: [row]))
            let observing = Task { await model.observeAccounts() }
            defer { observing.cancel() }
            if index > 0 { try await waitUntil { model.accounts.count == 1 } }
            let url = try file(row.isPending ? "hold.csv" : "payment.csv", row.isPending ? "Холд" : "Платёж")
            await model.open(url)
            let plan = try #require(model.plan)
            #expect(plan.supersededHolds.isEmpty && plan.duplicates == 0)
            #expect(plan.walletTransactions.isEmpty && plan.links.isEmpty)
            let item = try #require(plan.newTransactions.first)
            #expect(item.kind == .expense && item.note.isEmpty)
            await model.confirm()
            try #require(model.phase == .done(imported: 1))
            if row.isPending {
                let saved = try await transactions.transactions(TransactionQuery())
                let channel = try #require(QuickReview.channelGroups(saved).first?.selecting([item.id]))
                var answer = try #require(QuickReview.markAsTransfers(channel).first)
                answer.note = "Только этот перевод"
                try await transactions.saveReview([answer], replacing: channel.transactions, rule: nil)
            }
        }

        let saved = try await transactions.transactions(TransactionQuery())
        let pending = try #require(saved.first { $0.isPending })
        let payment = try #require(saved.first { !$0.isPending })
        #expect(saved.count == 2 && pending.kind == .transfer && pending.mcc == 6011)
        #expect(payment.kind == .expense && payment.mcc == nil && payment.note.isEmpty)
        #expect(QuickReview.progress(saved).byCurrency.first?.needsReviewAmount.minorUnits == 700)
        #expect(try await GRDBCategoryRuleRepository(database: database).rules().isEmpty)
    }

    @Test("Решение по одному холду MOBILE BANK переходит только на его проведение и переживает откат",
          arguments: [false, true], [nil, 6011] as [Int?])
    func postedChannelDecision(undo: Bool, holdMCC: Int?) async throws {
        let pending = ParsedRow(
            bookedAt: Self.day, amount: Money(minorUnits: -700, currency: .byn),
            description: "MOBILE BANK", mcc: holdMCC, isPending: true
        )
        let first = makeModel(FakeParser(rows: [pending, pending]))
        await first.open(try file("holds.csv", "Холды"))
        await first.confirm()
        try #require(first.phase == .done(imported: 2))

        let holds = try await transactions.transactions(TransactionQuery())
        let accountID = try #require(holds.first?.accountID)
        let key = ImportDeduplicator.fingerprint(for: pending, accountID: accountID, occurrence: 1)
        let chosen = try #require(holds.first { $0.fingerprint == key })
        let channel = try #require(QuickReview.channelGroups(holds).first?.selecting([chosen.id]))
        var answer = try #require(QuickReview.markAsTransfers(channel).first)
        if undo { answer = try #require(QuickReview.undoTransfer(answer)) }
        answer.note = "Ручной выбор"
        try await transactions.saveReview([answer], replacing: [chosen], rule: nil)

        var posted = pending
        posted.isPending = false
        posted.mcc = nil
        var next = posted
        next.bookedAt = Self.day.addingTimeInterval(3600)
        let second = makeModel(FakeParser(rows: [posted, posted, next]))
        let observing = Task { await second.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { second.accounts.count == 1 }
        let url = try file("posted.csv", "Проведение")
        await second.open(url)
        let plan = try #require(second.plan)
        #expect(plan.replacedHolds.count == 2 && plan.links.isEmpty)
        let fingerprint = ImportDeduplicator.fingerprint(for: posted, accountID: accountID, occurrence: 1)
        let replacement = try #require(plan.newTransactions.first { $0.fingerprint == fingerprint })
        #expect(plan.replacedHoldByTransactionID[replacement.id]?.id == chosen.id)
        #expect(replacement.kind == (undo ? .expense : .transfer))
        #expect(replacement.transferDeclined == undo && replacement.transferPairID == nil)
        #expect(replacement.categoryID == nil && replacement.note == answer.note)
        await second.confirm()
        try #require(second.phase == .done(imported: 3))

        let saved = try await transactions.transactions(TransactionQuery())
        let row = try #require(saved.first { $0.id == replacement.id })
        #expect(!row.isPending && row.kind == answer.kind && row.transferDeclined == undo)
        let others = saved.filter { $0.id != row.id }
        #expect(others.count == 2 && others.allSatisfy {
            $0.kind == .expense && !$0.transferDeclined && $0.categoryID == nil && $0.note.isEmpty
        })
        #expect(QuickReview.progress(saved).byCurrency.first?.count == (undo ? 3 : 2))
        #expect(try await GRDBCategoryRuleRepository(database: database).rules().isEmpty)

        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        let restored = try await transactions.transactions(TransactionQuery())
        let original = try #require(restored.first { $0.id == chosen.id })
        #expect(restored.count == 2 && original.isPending)
        #expect(original.kind == answer.kind && original.transferDeclined == undo)
        await second.open(url)
        let repeated = try #require(second.plan?.newTransactions.first { $0.fingerprint == fingerprint })
        #expect(repeated.kind == answer.kind && repeated.transferDeclined == undo)
    }
}
