import Categorization
import Domain
@testable import FeatureImport
import Foundation
@testable import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    @Test("Проведение без кода сохраняет ограничение MCC холда, повтор остаётся дублем",
          arguments: [false, true], ["LUNA", "ATM LUNA", "Cash BLR MINSK LUNA", "BANK CARD PAYMENT ATM LUNA"])
    func postedWithoutCode(answered: Bool, name: String) async throws {
        let rules = GRDBCategoryRuleRepository(database: database)
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        let gifts = FinanceCategory.systemID(for: "gifts")
        let pending = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: -700, currency: .byn),
                                description: name, mcc: 5812, isPending: true)
        let first = makeModel(FakeParser(rows: [pending]),
                              categorizer: RuleBasedTransactionCategorizer(repository: rules, builtIn: []))
        await first.open(try file("hold.csv", "Холд"))
        await first.confirm()
        try #require(first.phase == .done(imported: 1))
        let holds = try await transactions.transactions(TransactionQuery())
        let hold = try #require(holds.first)
        let group = try #require(UncategorizedReview.groups(holds).first)
        try #require(group.merchantKey == "luna")
        let answer = UncategorizedReview.assign(group, to: gifts, always: answered, rules: [])
        try await transactions.saveReview(answer.updated, replacing: holds, rule: answer.rule)
        if let rule = answer.rule { try await rules.delete(rule.id) }
        let old = CategoryRule(conditions: [.merchantKey("luna")], categoryID: gifts, origin: .user)
        try await rules.save(old)
        let target = FinanceTransaction(accountID: Account.ID(), bookedAt: Self.day, amount: pending.amount,
                                        merchantRaw: "LUNA", source: .imported)
        #expect(try await engine.categorize([target]) == [target])

        var posted = pending
        posted.isPending = false
        posted.mcc = nil
        let fingerprint = ImportDeduplicator.fingerprint(for: posted, accountID: hold.accountID, occurrence: 0)
        let model = makeModel(FakeParser(rows: [posted]))
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { model.accounts.count == 1 }
        let url = try file("posted.csv", "Проведение без кода")
        await model.open(url)
        let plan = try #require(model.plan)
        let preview = try #require(plan.newTransactions.first)
        #expect(plan.replacedHoldByTransactionID[preview.id]?.id == hold.id)
        #expect(preview.mcc == nil && preview.fingerprint == fingerprint)
        #expect(preview.categoryID == gifts && preview.categoryLocked == !answered)
        #expect(try await engine.categorizeHistory([preview, target]) == [preview, target])
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let saved = try await transactions.transactions(TransactionQuery())
        try #require(saved.count == 1)
        #expect(plan.walletTransactions.isEmpty)
        let row = saved[0]
        #expect(row.mcc == nil && row.fingerprint == fingerprint && !row.isPending)
        #expect(row.categoryID == gifts && row.categoryEvidence == answer.updated.first?.categoryEvidence)
        #expect(try await engine.categorize([target]) == [target])
        #expect(try await engine.categorizeHistory(saved + [target]) == saved + [target])
        let question = try #require(UncategorizedReview.groups(saved + [target], rules: [old]).first)
        #expect(question.conflict?.reason == .mcc && question.conflict?.conflictingMCC == 5812)
        #expect(AlwaysRule.affected(by: old, in: saved + [target]).isEmpty)
        var edited = row
        edited.note = "Подарок"
        try await transactions.save([edited])
        #expect(try await engine.categorize([target]) == [target])
        let backup = folder.appendingPathComponent("решение.sqlite")
        try database.exportBackup(to: backup)
        let copy = try AppDatabase.inMemory()
        try copy.restoreBackup(from: backup)
        let restoredRules = GRDBCategoryRuleRepository(database: copy)
        let copyEngine = RuleBasedTransactionCategorizer(repository: restoredRules)
        let copyRows = try await GRDBTransactionRepository(database: copy).transactions(TransactionQuery())
        let copyRow = try #require(copyRows.first)
        #expect(copyRow.mcc == nil && copyRow.confirmedHoldMCC == 5812 && copyRow.note == edited.note)
        #expect(copyRow.categoryEvidence == row.categoryEvidence && copyRow.categoryLocked == row.categoryLocked)
        #expect(try await copyEngine.categorize([target]) == [target])
        #expect(try await copyEngine.categorizeHistory(copyRows + [target]) == copyRows + [target])
        // Повтор на том же счёте подтверждаем по реальному коду проведения.
        // За пределами этого счёта известный код холда всё ещё ограничивает перенос.
        var local = target
        local.accountID = copyRow.accountID
        if name == "LUNA" {
            let current = try #require(AlwaysRule.make(for: copyRow, categoryID: gifts, existing: [old]))
            #expect(current.confirmation?.contexts == [CategoryRule.Context(local)])
            let next = RuleCategorizer(rules: [current]).apply(to: [copyRow, local, target])
            #expect(next.map(\.categoryID) == [gifts, gifts, nil])
        } else {
            // Отсутствие MCC в проведении оставляет признак наличных.
            // Свидетельство холда ограничивает перенос, но не разрешает новое правило.
            #expect(AlwaysRule.make(for: copyRow, categoryID: gifts, existing: [old]) == nil)
        }
        var corrected = copyRow
        corrected.categoryID = FinanceCategory.systemID(for: "groceries")
        corrected.categoryLocked = true
        let copyTransactions = GRDBTransactionRepository(database: copy)
        try await copyTransactions.save([corrected])
        let changed = try #require(try await copyTransactions.transactions(TransactionQuery()).first)
        #expect(changed.categoryID == corrected.categoryID && changed.categoryEvidence == nil)
        #expect(changed.mcc == nil && changed.confirmedHoldMCC == 5812)
        await model.open(url)
        #expect(model.phase == .preview && model.plan?.duplicates == 1 && model.plan?.newTransactions.isEmpty == true)

        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        let restored = try await transactions.transactions(TransactionQuery())
        #expect(restored.count == 1 && restored.first?.id == hold.id && restored.first?.mcc == 5812)
        #expect(try await engine.categorize([target]) == [target])
        await model.open(url)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let repeated = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(repeated.fingerprint == fingerprint && repeated.mcc == nil)
        #expect(try await engine.categorize([target]) == [target])
        try await transactions.delete(repeated.id)
        #expect(try await engine.categorize([target]).first?.categoryID == gifts)
        #expect(try await rules.rules() == [old])
    }

    @Test("Автоназначение на холде не даёт проведению ни подтверждения, ни ограничения MCC")
    func automaticHoldWithoutCode() async throws {
        let pending = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: -700, currency: .byn),
                                description: "LUNA", mcc: 5812, isPending: true)
        let first = makeModel(FakeParser(rows: [pending]))
        await first.open(try file("hold.csv", "Холд"))
        await first.confirm()
        try #require(first.phase == .done(imported: 1))
        let hold = try #require(try await transactions.transactions(TransactionQuery()).first)
        try #require(hold.categoryEvidence?.userConfirmed == false)
        var posted = pending
        posted.isPending = false
        posted.mcc = nil
        let second = makeModel(FakeParser(rows: [posted]))
        let observing = Task { await second.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { second.accounts.count == 1 }
        await second.open(try file("posted.csv", "Проведение"))
        try #require(second.plan?.replacedHolds.first?.id == hold.id)
        await second.confirm()
        try #require(second.phase == .done(imported: 1))
        let row = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(!row.isPending && row.categoryID == nil && row.categoryEvidence == nil)
        #expect(row.mcc == nil && row.confirmedHoldMCC == nil)
    }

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

    @Test("Комиссия канала остаётся расходом даже с MCC наличных, заметка не переходит соседу",
          arguments: ["Комиссия: MOBILE BANK", "Commission: INTERNET BANK", "Оплата картой Fee: SMS BANK",
                      "Оплата комиссии за МОБИЛЬНЫЙ БАНК", "Fee: MOBILE BANK на свою карту",
                      "BANKCARDPAYMENTCOMMISSION: SMS 123", "Оп лата кар тойКомис сия: MOBILE BANK"], [false, true])
    func channelFeeImport(name: String, holdFirst: Bool) async throws {
        let fees = FinanceCategory.systemID(for: "fees")
        let hold = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: -120, currency: .byn),
                             description: name, mcc: 6011, isPending: true)
        var neighbor = hold
        neighbor.isPending = false
        neighbor.bookedAt.addTimeInterval(86_400)
        let rows: [ParsedRow] = holdFirst ? [hold, neighbor] : [neighbor, hold]
        for index in rows.indices {
            let row = rows[index]
            let model = makeModel(FakeParser(rows: [row]))
            let observing = Task { await model.observeAccounts() }
            defer { observing.cancel() }
            if index > 0 { try await waitUntil { model.accounts.count == 1 } }
            let url = try file("fee\(index).csv", "Комиссия \(index)")
            await model.open(url)
            let plan = try #require(model.plan)
            let item = try #require(plan.newTransactions.first)
            #expect(plan.supersededHolds.isEmpty && plan.duplicates == 0)
            #expect(plan.walletTransactions.isEmpty && plan.links.isEmpty)
            #expect(item.kind == .expense && item.note.isEmpty)
            #expect(item.categoryID == fees && item.categoryEvidence?.reason == .bankFee)
            await model.confirm()
            try #require(model.phase == .done(imported: 1))
            var saved = try #require(try await transactions.transactions(TransactionQuery()).first { $0.id == item.id })
            if row.isPending {
                saved.note = "За первый платёж"
                try await transactions.save([saved])
            }
            await model.open(url)
            #expect(model.plan?.duplicates == 1 && model.plan?.newTransactions.isEmpty == true)
        }
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == 2 && saved.allSatisfy { $0.kind == .expense && $0.categoryID == fees })
        #expect(saved.first { $0.isPending }?.note == "За первый платёж")
        #expect(saved.first { !$0.isPending }?.note == "")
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
