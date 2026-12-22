import Categorization
import Domain
@testable import FeatureImport
import Foundation
@testable import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    @Test("Слитный заголовок известного канала запрещает обучение до появления второй выписки и после",
          arguments: [false, true], [false, true])
    func postingFirstChannel(postedFirst: Bool, reverseRows: Bool) async throws {
        try await checkPostingChannel(postedFirst: postedFirst, reverseRows: reverseRows, suffix: "")
    }

    @Test("Место после номера не делает слитный заголовок канала продавцом в обоих порядках файлов",
          arguments: [false, true], [" BLR MINSK", " KAZ ALMATY", " GEO TBILISI"])
    func channelWithPlaceAfterNumber(postedFirst: Bool, place: String) async throws {
        try await checkPostingChannel(postedFirst: postedFirst, reverseRows: true, suffix: place)
    }

    private func checkPostingChannel(postedFirst: Bool, reverseRows: Bool, suffix place: String) async throws {
        let amount = Money(minorUnits: -700, currency: .byn)
        let payments = ["123", "456"].map { suffix in
            ParsedRow(bookedAt: Self.day, amount: amount, description: "Оплатакартой INTERNET " + suffix + place)
        }
        var pending = payments.map { row in
            var hold = row
            hold.description = row.description.replacingOccurrences(of: "Оплатакартой", with: "Оплата картой")
            hold.isPending = true
            return hold
        }
        if reverseRows { pending.reverse() }
        let first = makeModel(FakeParser(rows: postedFirst ? payments : pending))
        let second = makeModel(FakeParser(rows: postedFirst ? pending : payments))
        let gifts = FinanceCategory.systemID(for: "gifts")
        let old = CategoryRule(conditions: [.merchantKey("оплатакартой internet")], categoryID: gifts, origin: .user)
        try await GRDBCategoryRuleRepository(database: database).save(old)
        await first.open(try file("первая.csv", "Первая"))
        await first.confirm()
        try #require(first.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.allSatisfy { $0.categoryID == nil && AlwaysRule.merchantKey(for: $0) == nil })
        let observing = Task { await second.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { second.accounts.count == 1 }
        await second.open(try file("вторая.csv", "Вторая"))
        let plan = try #require(second.plan)
        if postedFirst {
            #expect(plan.duplicates == 2 && !plan.hasChanges)
        } else {
            #expect(plan.replacedHolds.count == 2)
            await second.confirm()
            try #require(second.phase == .done(imported: 2))
        }
        let result = try await transactions.transactions(TransactionQuery())
        #expect(result.count == 2 && result.allSatisfy { !$0.isPending && $0.categoryID == nil })
        #expect(result.allSatisfy { AlwaysRule.make(for: $0, categoryID: gifts, existing: []) == nil })
        #expect(QuickReview.channelGroups(result).first?.transactions.count == 2)
        if postedFirst { #expect(result == saved) }
    }

    @Test("Номер и служебная фраза без продавца не образуют правило или общую группу",
          arguments: ["Оплатакартой", "BANKCARDPAYMENT", "CARD PAYMENT", "PaymentByBankCard",
                      "ОплатаПоБанковскойКарте", "BANK CARDPAYMENT"])
    func paymentHeaderAlone(_ header: String) throws {
        let gifts = FinanceCategory.systemID(for: "gifts")
        let card = Account.ID()
        for suffix in ["", " BLR MINSK", " KAZ ALMATY"] {
            let items = ["123", "456"].map { number in
                FinanceTransaction(accountID: card, bookedAt: Self.day, amount: Money(minorUnits: -700, currency: .byn),
                                   merchantRaw: header + " " + number + suffix, source: .imported)
            }
            let key = MerchantNormalizer.key(items[0].merchantRaw)
            let old = CategoryRule(conditions: [.merchantKey(key)], categoryID: gifts, origin: .user)
            for item in items {
                #expect(AlwaysRule.merchantKey(for: item) == nil)
                #expect(AlwaysRule.make(for: item, categoryID: gifts, existing: []) == nil)
                #expect(RuleCategorizer(rules: [old]).suggest(for: item) == nil)
            }
            let groups = UncategorizedReview.groups(items, rules: [old])
            #expect(groups.allSatisfy { !$0.canCreateRule && $0.transactions.count == 1 })
        }
    }

    @Test("Служебное начало не усиливает общее слово, но сохраняет имя продавца",
          arguments: ["Оплатакартой", "BANKCARDPAYMENT", "CARD PAYMENT"])
    func headerWithoutDistinctName(_ header: String) {
        let gifts = FinanceCategory.systemID(for: "gifts")
        for name in ["SHOP", "Терминал", "LU", "LUNA", "LUNA BANK"] {
            let item = FinanceTransaction(accountID: Account.ID(), bookedAt: Self.day,
                                          amount: Money(minorUnits: -700, currency: .byn),
                                          merchantRaw: header + " " + name + " 123 KAZ ALMATY", source: .imported)
            let allowed = name.hasPrefix("LUNA")
            let rule = CategoryRule(conditions: [.merchantKey(MerchantNormalizer.key(item.merchantRaw))],
                                    categoryID: gifts, origin: .user)
            #expect((AlwaysRule.merchantKey(for: item) != nil) == allowed, "\(name)")
            if !allowed { #expect(RuleCategorizer(rules: [rule]).suggest(for: item) == nil) }
        }
    }

    @Test("Скрытый в проведении канал не обучается без ответа, после правки и восстановления",
          arguments: [false, true], [false, true])
    func preservedChannel(automatic: Bool, reverse: Bool) async throws {
        let amount = Money(minorUnits: -700, currency: .byn)
        let payments = ["123", "456"].map { suffix in
            ParsedRow(bookedAt: Self.day, amount: amount, description: "Оплата картой INTERNET " + suffix,
                      mcc: automatic ? 5812 : nil, isPending: true)
        }
        let first = makeModel(FakeParser(rows: payments))
        await first.open(try file("holds.csv", "Холды"))
        await first.confirm()
        try #require(first.phase == .done(imported: 2))
        let holds = try await transactions.transactions(TransactionQuery())
        #expect(holds.allSatisfy { !$0.hasUserCategoryDecision })
        #expect(holds.allSatisfy { ($0.categoryID != nil) == automatic })
        var rows = payments.map { row in
            var posted = row
            posted.description = row.description.replacingOccurrences(of: "Оплата картой", with: "Оплатакартой")
            posted.isPending = false
            posted.mcc = nil
            return posted
        }
        if reverse { rows.reverse() }
        let model = makeModel(FakeParser(rows: rows))
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        try await waitUntil { model.accounts.count == 1 }
        let url = try file("posted.csv", "Проведение")
        await model.open(url)
        let plan = try #require(model.plan)
        try #require(plan.replacedHolds.count == 2)
        let gifts = FinanceCategory.systemID(for: "gifts")
        let old = CategoryRule(conditions: [.merchantKey("оплатакартой internet")], categoryID: gifts, origin: .user)
        func verify(_ items: [FinanceTransaction]) throws {
            try #require(items.count == 2)
            for item in items {
                #expect(AlwaysRule.merchantKey(for: item) == nil)
                #expect(AlwaysRule.make(for: item, categoryID: gifts, existing: []) == nil)
                #expect(RuleCategorizer(rules: [old]).suggest(for: item) == nil)
                #expect(item.holdDecisionSource == nil && item.confirmedHoldMCC == nil)
            }
            #expect(UncategorizedReview.groups(items).allSatisfy { !$0.canCreateRule })
        }
        try verify(plan.newTransactions)
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        var posted = try await transactions.transactions(TransactionQuery())
        try verify(posted)
        for index in posted.indices {
            posted[index].categoryID = gifts
            posted[index].categoryLocked = true
        }
        try await transactions.save(posted)
        posted = try await transactions.transactions(TransactionQuery())
        try verify(posted)
        for index in posted.indices {
            posted[index].categoryID = nil
            posted[index].categoryLocked = false
        }
        try await transactions.save(posted)
        let backup = folder.appendingPathComponent("каналы.sqlite")
        try database.exportBackup(to: backup)
        let copy = try AppDatabase.inMemory()
        try copy.restoreBackup(from: backup)
        let saved = try await GRDBTransactionRepository(database: copy).transactions(TransactionQuery())
        try verify(saved)
        #expect(QuickReview.channelGroups(saved).first?.transactions.count == 2)
        await model.open(url)
        #expect(model.plan?.duplicates == 2 && model.plan?.newTransactions.isEmpty == true)
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        await model.open(url)
        try verify(try #require(model.plan?.newTransactions))
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        try verify(try await transactions.transactions(TransactionQuery()))
    }

    @Test("Снятие категории, перевод и его отмена не делают исходный канал продавцом")
    func channelAfterCategoryRemoval() async throws {
        let own = Account(name: "Первый", kind: .card, currency: .byn)
        let other = Account(name: "Второй", kind: .card, currency: .byn)
        try await accounts.save(own)
        let catalog = GRDBCategoryRepository(database: database)
        let custom = FinanceCategory(name: "Заказ", systemImage: "bag", colorHex: "#224466", kind: .expense)
        try await catalog.save(custom)
        var row = FinanceTransaction(accountID: own.id, bookedAt: Self.day, amount: Money(minorUnits: -700, currency: .byn),
                                     merchantRaw: "Оплатакартой INTERNET 123", source: .imported)
        // Ранее загруженное проведение уже содержит признак исходного канала,
        // хотя новая версия узнаёт его и по слитному описанию без подсказки.
        var record = TransactionRecord(row)
        record.categoryEvidence = #"{"holdChannel":{"key":"internet"}}"#
        row = record.domain
        try #require(row.holdChannel != nil)
        try await transactions.save([row])
        let query = TransactionQuery(accountID: own.id)
        func current() async throws -> FinanceTransaction {
            let item = try #require(try await transactions.transactions(query).first)
            #expect(AlwaysRule.merchantKey(for: item) == nil)
            #expect(item.holdChannel != nil)
            return item
        }
        let source = try await current()
        let suggestion = source.applying(CategoryEvidence(categoryID: custom.id, reason: .user, ruleID: CategoryRule.ID(),
                                                         rulesVersion: nil, userConfirmed: false))
        #expect(try await transactions.fillCategories([suggestion]) == 1)
        #expect(try await current().categoryID == custom.id)
        try await catalog.delete(custom.id)
        #expect(try await current().categoryID == nil)
        #expect(try await transactions.markTransfers([row.id]) == 1)
        let marked = try await current()
        let expense = try #require(QuickReview.undoTransfer(marked))
        try await transactions.save([expense])
        #expect(try await current().kind == .expense)

        // Отдельно проверяем точечное обновление уже сохранённой стороны пары.
        try await transactions.save([source])
        let batch = ImportBatch(id: UUID(), accountID: other.id, bankName: "Банк", fileName: "Вторая", transactionCount: 1)
        let pair = UUID()
        let credit = FinanceTransaction(accountID: other.id, bookedAt: Self.day, amount: row.amount.absolute,
                                        merchantRaw: "P2P", kind: .transfer, transferPairID: pair,
                                        source: .imported, importBatchID: batch.id)
        let repo = GRDBImportRepository(database: database)
        try await repo.commitImport(batch: batch, accounts: [other], transactions: [credit],
                                    links: [TransferLink(transactionID: source.id, pairID: pair)])
        #expect(try await current().transferPairID == pair)
        try await repo.rollback(batch.id)
        #expect(try await current().transferPairID == nil)
    }
}
