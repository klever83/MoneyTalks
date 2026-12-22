import Categorization
import Domain
@testable import FeatureImport
import Foundation
@testable import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    private func importRow(_ row: ParsedRow, name: String, other: Bool = false) async throws -> ImportPlan {
        let parser = other
            ? FakeParser(id: "test.other", bank: BankInfo(id: "test.other", name: "Другой банк", country: "BY"), rows: [row])
            : FakeParser(rows: [row])
        let model = makeModel(parser, categorizer: RuleBasedTransactionCategorizer(
            repository: GRDBCategoryRuleRepository(database: database), builtIn: []
        ))
        var iterator = accounts.observeAccounts().makeAsyncIterator()
        let count = try await iterator.next()?.count ?? 0
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { model.accounts.count == count }
        await model.open(try file(name + ".csv", name))
        let plan = try #require(model.plan)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        return plan
    }

    private func answerHold(_ raw: String, code: Int?, always: Bool) async throws -> FinanceTransaction {
        let pending = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: -700, currency: .byn),
                                description: raw, mcc: code, isPending: true)
        let plan = try await importRow(pending, name: "Холд")
        let rows = try await transactions.transactions(TransactionQuery(accountID: plan.account.id))
        let group = try #require(UncategorizedReview.groups(rows).first)
        let gifts = FinanceCategory.systemID(for: "gifts")
        let answer = UncategorizedReview.assign(group, to: gifts, always: always, rules: [])
        try #require((answer.rule != nil) == always)
        try await transactions.saveReview(answer.updated, replacing: rows, rule: answer.rule)
        if let rule = answer.rule { try await GRDBCategoryRuleRepository(database: database).delete(rule.id) }
        return try #require(try await transactions.transactions(TransactionQuery(accountID: plan.account.id)).first)
    }

    @Test("При потере пробела в пометке возврата ручной доход и MCC холда учитываются раздельно")
    func refundMarkerAfterPosting() async throws {
        let amount = Money(minorUnits: 500, currency: .byn)
        let pending = ParsedRow(bookedAt: Self.day, amount: amount, description: "REFUND LUNA",
                                mcc: 5812, isPending: true)
        _ = try await importRow(pending, name: "Холд возврата")
        var hold = try #require(try await transactions.transactions(TransactionQuery()).first)
        let salary = FinanceCategory.systemID(for: "salary")
        hold.categoryID = salary
        hold.categoryLocked = true
        try await transactions.save([hold])

        let row = ParsedRow(bookedAt: Self.day, amount: amount, description: "REFUNDLUNA")
        let plan = try await importRow(row, name: "Проведение возврата")
        try #require(plan.replacedHolds.map(\.id) == [hold.id])
        let posted = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(posted.merchantRaw == row.description && posted.mcc == nil)
        #expect(posted.holdDecisionSource?.merchantRaw == hold.merchantRaw && posted.historyMCC == 5812)
        #expect(posted.categoryID == salary && posted.categoryLocked && !posted.canLinkAutomatically)

        let rules = GRDBCategoryRuleRepository(database: database)
        let postedKey = try #require(AlwaysRule.merchantKey(for: posted))
        #expect(postedKey != "luna")
        let history = try await rules.merchantHistory(for: ["luna", postedKey])
        for key in ["luna", postedKey] {
            #expect(history.categories(for: key, side: .income) == [salary])
            #expect(history.categories(for: key, side: .expense).isEmpty)
            #expect(history.codes(for: key, side: .expense, onlyConfirmed: true) == [5812])
            #expect(history.codes(for: key, side: .income, onlyConfirmed: false).isEmpty)
        }
        let target = FinanceTransaction(accountID: Account.ID(), bookedAt: Self.day, amount: amount.negated,
                                        merchantRaw: "LUNA", source: .imported)
        // Без действующего правила исходный MCC тоже ограничивает покупки.
        // Варианты конфликта не должны включать вручную выбранную зарплату.
        let groceries = FinanceCategory.systemID(for: "groceries")
        let cafes = FinanceCategory.systemID(for: "cafes")
        var purchase = target
        purchase.id = FinanceTransaction.ID()
        purchase.categoryID = groceries
        purchase.categoryLocked = true
        let receipt = FinanceTransaction(accountID: target.accountID, bookedAt: Self.day, amount: amount,
                                         merchantRaw: "LUNA", source: .imported)
        let rows = [posted, purchase, target, receipt]
        let review = QuickReview.SuggestionIndex(rows, categoryKinds: try await rules.categoryKinds())
        let groups = UncategorizedReview.groups(rows, index: review)
        let expense = try #require(groups.first { $0.isExpense })
        let income = try #require(groups.first { !$0.isExpense })
        #expect(income.transactions == [receipt] && income.conflict == nil)
        #expect(expense.transactions == [target] && expense.conflict?.reason == .categories)
        #expect(Set(expense.conflict?.categories ?? []) == [groceries, cafes])
        let catalog = try await GRDBCategoryRepository(database: database).categories()
        let choices = QuickReview.suggestions(for: expense, index: review, categories: catalog)
        #expect(choices.prefix(2) == [groceries, cafes] && !choices.contains(salary))

        let rule = CategoryRule(conditions: [.merchantKey("luna"), .merchantSide(.expense)],
                                categoryID: groceries, origin: .user)
        try await rules.save(rule)
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        #expect(try await engine.categorize([target]) == [target])
        let items = [posted, target]
        #expect(try await engine.categorizeHistory(items) == items)
        let index = QuickReview.SuggestionIndex(items, categoryKinds: try await rules.categoryKinds())
        let group = try #require(UncategorizedReview.groups(items, rules: [rule], index: index).first)
        #expect(group.conflict?.reason == .mcc && group.conflict?.conflictingMCC == 5812)
    }

    @Test("Пометка возврата и MCC появляются при проведении, затем пользователь выбирает доход",
          arguments: [5411, 5812, 9999])
    func refundMarkerAppearsOnPosting(code: Int) async throws {
        let amount = Money(minorUnits: 500, currency: .byn)
        let pending = ParsedRow(bookedAt: Self.day, amount: amount, description: "REFUNDLUNA", isPending: true)
        _ = try await importRow(pending, name: "Холд без пометки")
        let groceries = FinanceCategory.systemID(for: "groceries")
        let salary = FinanceCategory.systemID(for: "salary")
        var hold = try #require(try await transactions.transactions(TransactionQuery()).first)
        hold.categoryID = groceries
        hold.categoryLocked = true
        try await transactions.save([hold])

        let row = ParsedRow(bookedAt: Self.day, amount: amount, description: "REFUND LUNA", mcc: code)
        let plan = try await importRow(row, name: "Проведение с пометкой")
        try #require(plan.replacedHolds.map(\.id) == [hold.id])
        let posted = try #require(try await transactions.transactions(TransactionQuery()).first)
        try #require(posted.categoryID == groceries && posted.categoryLocked)
        var edited = posted
        edited.categoryID = salary
        try await transactions.saveFromForm(edited, replacing: posted, in: plan.account)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.mcc == code && saved.confirmedHoldMCC == nil && saved.amount == amount)
        #expect(saved.holdDecisionSource?.merchantRaw == hold.merchantRaw && saved.categoryLocked)

        let rules = GRDBCategoryRuleRepository(database: database)
        let history = try await rules.merchantHistory(for: ["luna", "refundluna"])
        for key in ["luna", "refundluna"] {
            #expect(history.categories(for: key, side: .income) == [salary])
            #expect(history.categories(for: key, side: .expense).isEmpty)
            #expect(history.codes(for: key, side: .expense, onlyConfirmed: true) == [code])
            #expect(history.codes(for: key, side: .income, onlyConfirmed: false).isEmpty)
        }
        let local = FinanceTransaction(accountID: saved.accountID, bookedAt: Self.day, amount: amount.negated,
                                       merchantRaw: "LUNA", source: .imported)
        var other = local
        other.id = FinanceTransaction.ID()
        other.accountID = Account.ID()
        let rule = try #require(AlwaysRule.make(for: local, categoryID: groceries, existing: []))
        try await rules.save(rule)
        let engine = RuleBasedTransactionCategorizer(repository: rules, builtIn: [])
        let expected = code == 5411 ? groceries : nil
        let result = try await engine.categorize([local, other])
        #expect(result.map(\.categoryID) == [groceries, expected])
        let rows = [saved, other]
        let index = QuickReview.SuggestionIndex(rows, categoryKinds: try await rules.categoryKinds())
        let group = try #require(UncategorizedReview.groups(rows, rules: [rule], index: index).first)
        #expect(group.conflict?.reason == (code == 5411 ? nil : .mcc))
        #expect(group.conflict?.conflictingMCC == (code == 5411 ? nil : code))
        let repeated = try await engine.categorizeHistory(rows)
        #expect(repeated.map(\.categoryID) == [salary, expected])
    }

    @Test("При смене пробелов в проведении MCC ограничивает перенос по имени холда",
          arguments: [false, true], [" LUNA", "L unA", "LU NA", "lun A", "LUNA ", "l\tu\u{a0}N  a", "lUnA"])
    func originalMerchantAfterPosting(always: Bool, name: String) async throws {
        let hold = try await answerHold("LUNA", code: 5812, always: always)
        let rules = GRDBCategoryRuleRepository(database: database)
        let legacy = CategoryRule(conditions: [.merchantKey("luna")], categoryID: try #require(hold.categoryID), origin: .user)
        try await rules.save(legacy)
        let target = FinanceTransaction(accountID: Account.ID(), bookedAt: Self.day, amount: hold.amount,
                                        merchantRaw: "LUNA", source: .imported)
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        #expect(try await engine.categorize([target]) == [target])
        let row = ParsedRow(bookedAt: Self.day, amount: hold.amount, description: name)
        let plan = try await importRow(row, name: "Проведение")
        try #require(plan.replacedHolds == [hold])
        let posted = try #require(try await transactions.transactions(TransactionQuery()).first)
        let fingerprint = ImportDeduplicator.fingerprint(for: row, accountID: hold.accountID, occurrence: 0)
        #expect(posted.fingerprint == fingerprint && hold.fingerprint == "p" + fingerprint)
        #expect(posted.merchantRaw == row.description && posted.mcc == nil && posted.confirmedHoldMCC == 5812)
        #expect(posted.holdDecisionSource?.merchantRaw == hold.merchantRaw)
        #expect(posted.categoryID == hold.categoryID && posted.categoryEvidence == hold.categoryEvidence)
        #expect(try await engine.categorize([target]) == [target])
        #expect(try await engine.categorizeHistory([posted, target]) == [posted, target])
        let group = try #require(UncategorizedReview.groups([posted, target], rules: [legacy]).first)
        #expect(group.conflict?.reason == .mcc && group.conflict?.conflictingMCC == 5812)
        #expect(AlwaysRule.affected(by: legacy, in: [posted, target]).isEmpty)
    }

    @Test("Копия, откат и повтор с тем же ID сохраняют только действующее решение холда",
          arguments: [false, true])
    func repeatedHoldContext(always: Bool) async throws {
        let hold = try await answerHold("LUNA", code: 5812, always: always)
        let category = try #require(hold.categoryID)
        let rules = GRDBCategoryRuleRepository(database: database)
        let legacy = CategoryRule(conditions: [.merchantKey("luna")], categoryID: category, origin: .user)
        try await rules.save(legacy)
        let target = FinanceTransaction(accountID: Account.ID(), bookedAt: Self.day, amount: hold.amount,
                                        merchantRaw: "LUNA", source: .imported)
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        let imports = GRDBImportRepository(database: database)
        var row = ParsedRow(bookedAt: Self.day, amount: hold.amount, description: "LU NA")
        let first = try await importRow(row, name: "Проведение")
        let posted = try #require(try await transactions.transactions(TransactionQuery()).first)
        let backup = folder.appendingPathComponent("холд.sqlite")
        try database.exportBackup(to: backup)
        let previous = try AppDatabase.inMemory()
        let service = GRDBBackupService(database: previous)
        let stale = GRDBImportRepository(database: previous)
        try #require(service.session.beginRestore())
        try await service.restoreBackup(from: backup)
        service.session.endRestore(replaced: true)
        let copy = previous.afterRestore()
        let restored = GRDBTransactionRepository(database: copy)
        // Прежний сеанс видит тот же ID партии, но не может отменить решение из копии.
        await #expect(throws: CancellationError.self) { try await stale.rollback(first.batchID) }
        let restoredEngine = RuleBasedTransactionCategorizer(repository: GRDBCategoryRuleRepository(database: copy))
        #expect(try await restored.transactions(TransactionQuery()) == [posted])
        #expect(try await restoredEngine.categorize([target]) == [target])

        try await imports.rollback(first.batchID)
        row.description = "L u nA"
        let second = try await importRow(row, name: "Повтор")
        let repeated = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(repeated.id == posted.id && repeated.merchantRaw == row.description)
        #expect(repeated.categoryID == category && repeated.categoryEvidence == hold.categoryEvidence)
        #expect(repeated.holdDecisionSource?.merchantRaw == hold.merchantRaw)
        #expect(try await engine.categorize([target]) == [target])

        try await imports.rollback(second.batchID)
        var cleared = try #require(try await transactions.transactions(TransactionQuery()).first)
        try #require(cleared.id == hold.id)
        cleared.categoryID = nil
        cleared.categoryLocked = true
        cleared.note = "Оставить пустой"
        try await transactions.save([cleared])
        row.description = "lun a"
        _ = try await importRow(row, name: "Без решения")
        let latest = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(latest.id == posted.id && latest.categoryLocked && latest.categoryID == nil)
        #expect(latest.categoryEvidence == nil && latest.confirmedHoldMCC == nil && latest.holdDecisionSource == nil)
        #expect(latest.note == cleared.note)
        #expect(try await engine.categorize([target]).first?.categoryID == category)
    }

    @Test("Старое решение для слитного канала остаётся личным, даже если его правило восстановлено")
    func restoredChannelChoice() async throws {
        let compact = "Оплатакартой INTERNET 123"
        let amount = Money(minorUnits: -700, currency: .byn)
        let pending = ParsedRow(bookedAt: Self.day, amount: amount, description: compact, mcc: 5812, isPending: true)
        let first = try await importRow(pending, name: "Холд")
        let query = TransactionQuery(accountID: first.account.id)
        let hold = try #require(try await transactions.transactions(query).first)
        let category = FinanceCategory.systemID(for: "gifts")
        let old = CategoryRule(conditions: [.merchantKey("оплатакартой internet")], categoryID: category, origin: .user)
        let answer = hold.applying(old.evidence(userConfirmed: true))
        try await transactions.saveReview([answer], replacing: [hold], rule: old)
        let row = ParsedRow(bookedAt: Self.day, amount: amount, description: "Оплата картой INTERNET 123")
        let plan = try await importRow(row, name: "Проведение")
        #expect(plan.replacedHolds.first?.id == hold.id)
        let saved = try #require(try await transactions.transactions(query).first)
        #expect(saved.categoryEvidence == answer.categoryEvidence && saved.categoryID == category)
        #expect(saved.holdDecisionSource?.merchantRaw == compact && saved.confirmedHoldMCC == 5812)
        #expect(AlwaysRule.merchantKey(for: saved) == nil)
        let next = FinanceTransaction(accountID: Account.ID(), bookedAt: Self.day, amount: amount,
                                      merchantRaw: "Оплатакартой INTERNET 456", source: .imported)
        let engine = RuleBasedTransactionCategorizer(repository: GRDBCategoryRuleRepository(database: database))
        #expect(try await engine.categorize([next]) == [next])
        #expect(try await engine.categorizeHistory([saved, next]) == [saved, next])
        #expect(UncategorizedReview.groups([next], rules: [old]).allSatisfy { !$0.canCreateRule })
    }

    @Test("Смена смысла описания не стирает ограничение под прежним ключом", arguments: [
        ("LUNAMARKET", "LUNA MARKET"), ("AT M LUNA", "ATM LUNA"),
        ("P2 P LUNA", "P2P LUNA"),
    ])
    func reinterpretedPosting(before: String, after: String) async throws {
        let hold = try await answerHold(before, code: 5812, always: true)
        let key = try #require(AlwaysRule.merchantKey(for: hold))
        let category = try #require(hold.categoryID)
        let rules = GRDBCategoryRuleRepository(database: database)
        let legacy = CategoryRule(conditions: [.merchantKey(key)], categoryID: category, origin: .user)
        try await rules.save(legacy)
        let target = FinanceTransaction(accountID: Account.ID(), bookedAt: Self.day, amount: hold.amount,
                                        merchantRaw: before, source: .imported)
        let row = ParsedRow(bookedAt: Self.day, amount: hold.amount, description: after)
        let plan = try await importRow(row, name: "Изменённое описание")
        try #require(plan.replacedHolds == [hold])
        #expect(plan.walletTransactions.isEmpty && plan.links.isEmpty)
        let posted = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(posted.categoryEvidence == hold.categoryEvidence && posted.kind == .expense)
        #expect(posted.mcc == nil && posted.holdDecisionSource?.merchantRaw == before)
        if before == "LUNAMARKET" {
            let other = try #require(AlwaysRule.merchantKey(for: posted))
            #expect(other != key)
            let history = try await rules.merchantHistory(for: [key, other])
            #expect(history.codes(for: other, side: .expense, onlyConfirmed: true) == [5812])
        } else {
            #expect(AlwaysRule.merchantKey(for: posted) == nil)
        }
        let engine = RuleBasedTransactionCategorizer(repository: rules)
        #expect(try await engine.categorize([target]) == [target])
        #expect(try await engine.categorizeHistory([target, posted]) == [target, posted])
        let group = try #require(UncategorizedReview.groups([posted, target], rules: [legacy]).first)
        #expect(group.conflict?.reason == .mcc && group.conflict?.conflictingMCC == 5812)
    }

    @Test("Значок и подпись VoiceOver отличают оба ручных решения от автоназначения", arguments: [false, true])
    func postedCategoryIndicator(always: Bool) async throws {
        let hold = try await answerHold("LUNA", code: 5812, always: always)
        let plan = try await importRow(ParsedRow(bookedAt: Self.day, amount: hold.amount, description: "LU NA"),
                                       name: "Проведение")
        let posted = try #require(plan.newTransactions.first)
        let confirmed = PreviewCategories.indicator(for: posted)
        #expect(confirmed.symbol == "lock.fill")
        #expect(confirmed.label == String(localized: "Категория выбрана вручную"))
        let row = FinanceTransaction(accountID: hold.accountID, bookedAt: Self.day,
                                     amount: hold.amount, merchantRaw: "LUNA", source: .imported)
        let auto = row.applying(CategoryEvidence(categoryID: try #require(hold.categoryID), reason: .user,
                                                 ruleID: CategoryRule.ID(), rulesVersion: nil, userConfirmed: false))
        let applied = PreviewCategories.indicator(for: auto)
        #expect(applied.symbol == nil)
        #expect(applied.label == String(localized: "Категория"))
    }

    @Test("После удаления правила анкета видит конфликт под исходным именем холда",
          arguments: ["LU NA", "l u n a", "lUna"])
    func reviewSourceConflict(name: String) async throws {
        let hold = try await answerHold("LUNA", code: 5812, always: true)
        let row = ParsedRow(bookedAt: Self.day, amount: hold.amount, description: name)
        _ = try await importRow(row, name: "Проведение")
        let posted = try #require(try await transactions.transactions(TransactionQuery()).first)
        let a = FinanceTransaction(accountID: Account.ID(), bookedAt: Self.day,
                                   amount: hold.amount, merchantRaw: "LUNA", source: .imported)
        var b = a
        b.id = FinanceTransaction.ID()
        b.accountID = Account.ID()
        let expected = Set([FinanceCategory.systemID(for: "gifts"), FinanceCategory.systemID(for: "cafes")])
        for rows in [[posted, a, b], [b, a, posted]] {
            let groups = UncategorizedReview.groups(rows)
            #expect(groups.count == 2)
            for group in groups {
                #expect(group.transactions.count == 1)
                #expect(group.conflict?.reason == .categories)
                #expect(Set(group.conflict?.categories ?? []) == expected)
            }
        }
    }

    @Test("Ответ анкеты по холду не становится переводом при импорте встречной суммы",
          arguments: [false, true])
    func protectedPosting(otherFirst: Bool) async throws {
        let hold = try await answerHold("P2 P LUNA", code: 9999, always: true)
        try #require(hold.categoryEvidence?.userConfirmed == true && !hold.categoryLocked)
        let debit = ParsedRow(bookedAt: Self.day, amount: hold.amount, description: "P2P LUNA")
        let credit = ParsedRow(bookedAt: Self.day, amount: hold.amount.absolute, description: "P2P")
        var other: ImportPlan?
        if otherFirst { other = try await importRow(credit, name: "Зачисление", other: true) }
        let plan = try await importRow(debit, name: "Проведение")
        try #require(plan.replacedHolds == [hold])
        if !otherFirst { other = try await importRow(credit, name: "Зачисление", other: true) }
        let otherPlan = try #require(other)
        try #require(otherPlan.account.id != plan.account.id)
        #expect(plan.links.isEmpty && otherPlan.links.isEmpty)
        let query = TransactionQuery(accountID: hold.accountID)
        let posted = try #require(try await transactions.transactions(query).first)
        #expect(posted.kind == .expense && posted.transferPairID == nil)
        #expect(posted.categoryEvidence == hold.categoryEvidence && posted.categoryID == hold.categoryID)
        #expect(posted.confirmedHoldMCC == 9999 && posted.mcc == nil)
        let released = try await GRDBImportRepository(database: database).rollback(otherPlan.batchID)
        #expect(released.isEmpty)
        let remaining = try #require(try await transactions.transactions(query).first)
        #expect(remaining == posted && remaining.categoryEvidence?.userConfirmed == true)
    }

    @Test("Старое превью не связывает подтверждённое решение и не оставляет второй половины пары",
          arguments: [false, true])
    func stalePairAfterChoice(withHold: Bool) async throws {
        let own = Account(name: "Первый", kind: .card, currency: .byn)
        let other = Account(name: "Второй", kind: .card, currency: .byn)
        let value = Money(minorUnits: -700, currency: .byn)
        let debit = FinanceTransaction(accountID: own.id, bookedAt: Self.day, amount: value,
                                       merchantRaw: "P2P LUNA", source: .imported)
        let batch = ImportBatch(id: UUID(), accountID: other.id, bankName: "Банк", fileName: "Другая",
                                fileHash: "late", transactionCount: 1)
        let credit = FinanceTransaction(accountID: other.id, bookedAt: Self.day, amount: value.absolute,
                                        merchantRaw: "P2P", source: .imported, importBatchID: batch.id)
        let pairs = TransferMatcher.pairs(in: [debit, credit])
        let pair = try #require(pairs.first)
        let stale = TransferMatcher.apply(pairs, to: [debit, credit])
        let link = TransferLink(transactionID: debit.id, pairID: pair.id)
        try await accounts.save(own)
        try await transactions.save([debit])
        let evidence = CategoryEvidence(categoryID: FinanceCategory.systemID(for: "gifts"), reason: .user,
                                        ruleID: CategoryRule.ID(), rulesVersion: nil, userConfirmed: true)
        var chosen = debit.applying(evidence)
        chosen.note = "Поздний ответ"
        if withHold { chosen.retainHoldMCC(9999) }
        try await transactions.save([chosen])
        let current = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(TransferMatcher.pairs(in: [current, credit]).isEmpty)
        #expect(TransferMatcher.apply(pairs, to: [current, credit]) == [current, credit])
        #expect(TransferMatcher.apply(pairs, to: [credit]) == [credit])
        let repo = GRDBImportRepository(database: database)
        await #expect(throws: ImportCommitError.transactionChanged) {
            try await repo.commitImport(batch: batch, accounts: [other], transactions: [stale[1]], links: [link])
        }
        #expect(try await transactions.transactions(TransactionQuery()) == [current])
        #expect(try await repo.batches(fileHash: "late").isEmpty)
    }

    @Test("Пересчёт после отката сохраняет более позднюю заметку и ответ пользователя",
          arguments: [false, true], [false, true])
    func editDuringRollback(confirmed: Bool, changeSign: Bool) async throws {
        let own = Account(name: "Первый", kind: .card, currency: .byn)
        let other = Account(name: "Второй", kind: .card, currency: .byn)
        let value = Money(minorUnits: -700, currency: .byn)
        let debit = FinanceTransaction(accountID: own.id, bookedAt: Self.day, amount: value,
                                       merchantRaw: "P2P LUNA", source: .imported)
        let batch = ImportBatch(id: UUID(), accountID: other.id, bankName: "Банк", fileName: "Вторая", transactionCount: 1)
        let pair = UUID()
        let credit = FinanceTransaction(accountID: other.id, bookedAt: Self.day, amount: value.absolute,
                                        merchantRaw: "P2P", kind: .transfer, transferPairID: pair,
                                        source: .imported, importBatchID: batch.id)
        try await accounts.save(own)
        try await transactions.save([debit])
        try await GRDBImportRepository(database: database).commitImport(
            batch: batch, accounts: [other], transactions: [credit],
            links: [TransferLink(transactionID: debit.id, pairID: pair)]
        )
        let categorizer = EditDuringRollback(repository: transactions, session: database.session,
                                              confirmed: confirmed, changeSign: changeSign)
        let model = makeModel(categorizer: categorizer)
        await model.rollback(batch)
        #expect(model.errorMessage == nil)
        #expect(database.session.canRestore)
        let saved = try #require(try await transactions.transactions(TransactionQuery()).first)
        #expect(saved.note == "Новая заметка")
        if changeSign && !confirmed {
            #expect(saved.categoryID == nil && saved.categoryEvidence == nil)
        } else {
            let expected = changeSign ? "salary" : (confirmed ? "gifts" : "groceries")
            #expect(saved.categoryID == FinanceCategory.systemID(for: expected))
            #expect(saved.categoryEvidence?.userConfirmed == confirmed)
        }
        let kind: FinanceTransaction.Kind = changeSign ? .income : .expense
        #expect(saved.kind == kind && saved.transferPairID == nil)
    }

    private struct EditDuringRollback: TransactionCategorizer {
        let repository: GRDBTransactionRepository
        let session: DatabaseSession
        let confirmed: Bool
        let changeSign: Bool

        func categorize(_ items: [FinanceTransaction]) async throws -> [FinanceTransaction] {
            // Допуск на откат действует и между двумя записями в базу.
            #expect(await !session.canRestore)
            var latest = try #require(items.first)
            latest.note = "Новая заметка"
            if changeSign {
                latest.amount = latest.amount.absolute
                latest.kind = .income
            }
            if confirmed {
                let key = changeSign ? "salary" : "gifts"
                latest = latest.applying(CategoryEvidence(
                    categoryID: FinanceCategory.systemID(for: key), reason: .user,
                    ruleID: CategoryRule.ID(), rulesVersion: nil, userConfirmed: true
                ))
            }
            try await repository.save([latest])
            return items.map { $0.applying(CategoryEvidence(
                categoryID: FinanceCategory.systemID(for: "groceries"), reason: .user,
                ruleID: CategoryRule.ID(), rulesVersion: nil, userConfirmed: false
            )) }
        }
    }
}
