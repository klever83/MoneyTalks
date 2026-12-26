import BankParsersBY
import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

@Suite("Категоризация синтетических PDF", .serialized)
struct CategoryImportTests {
    @Test("Семейства и ключи независимы, в матрице все парсеры")
    func inventory() {
        let dev = MerchantSet.development.merchants
        let check = MerchantSet.holdout.merchants
        #expect(Set(dev.compactMap(\.family)).isDisjoint(with: check.compactMap(\.family)))
        #expect(Set(dev.map { MerchantNormalizer.key($0.name) }).isDisjoint(with: check.map { MerchantNormalizer.key($0.name) }))
        #expect(Set(CategoryPDF.allCases.map(\.bank.id)) == Set(BankParsersBY.all.map(\.bank.id)))
        #expect(CategoryPDF.allCases.count == 8)
    }

    @Test("При конфликте ответа по LUNA с MCC покупка и возврат ждут уточнения, KAFE LUNA отдельно")
    @MainActor
    func explicitChoice() async throws {
        let run = try ImportRun()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Choice-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let observing = Task { await run.model.observeAccounts() }
        let histories = Task { await run.model.observeBatches() }
        defer { histories.cancel() }
        defer {
            observing.cancel()
            try? FileManager.default.removeItem(at: folder)
        }
        let first = CategoryStatement(format: .priorCard, currency: .byn, set: .development,
                                      includeMCC: false, afterReview: false)
        _ = try await run.load(first, in: folder)
        let prior = try await run.transactions.transactions(TransactionQuery())
        let queue = QuickReview.queue(UncategorizedReview.groups(prior))
        let luna = try #require(queue.first { $0.id == .merchant("luna") })
        let gifts = FinanceCategory.systemID(for: "gifts")
        let answer = UncategorizedReview.assign(luna, to: gifts, always: true, rules: [])
        let rule = try #require(answer.rule)
        try await run.transactions.save(answer.updated, with: rule)

        let next = CategoryStatement(format: .belarusbank, currency: .byn, set: .development,
                                     includeMCC: true, afterReview: false)
        let id = try await run.load(next, in: folder)
        let saved = try await run.transactions.transactions(TransactionQuery()).filter { $0.importBatchID == id }
        let bare = saved.filter { [-1284, 312].contains($0.amount.minorUnits) }
        let cafe = saved.filter { abs($0.amount.minorUnits) == 701 }
        #expect(bare.count == 2 && bare.allSatisfy { $0.mcc == 5812 && $0.categoryID == nil })
        let disputed = try #require(UncategorizedReview.groups(bare).first)
        #expect(disputed.id == .merchant("luna", mcc: 5812))
        #expect(disputed.transactions.count == 2)
        #expect(cafe.count == 3 && cafe.allSatisfy { $0.categoryID == FinanceCategory.systemID(for: "cafes") })
    }

    @Test("A→B и B→A до и после анкеты", arguments: MerchantSet.allCases, [true, false])
    @MainActor
    func matrix(set: MerchantSet, includeMCC: Bool) async throws {
        let forward = try await ImportRun().run(set: set, includeMCC: includeMCC, reverse: false)
        let backward = try await ImportRun().run(set: set, includeMCC: includeMCC, reverse: true)
        // Порядки — повтор одного опыта. В отчёт каждая операция входит лишь раз.
        try #require(forward.count == backward.count)
        for (lhs, rhs) in zip(forward, backward) {
            #expect(lhs == rhs, "Изменение результата при перестановке банков")
        }
        checkCategories(forward, set: set)
        print(categoryReport(forward, set: set, includeMCC: includeMCC))
    }
}

/// Отдельная база на каждый порядок, режим MCC и набор семейств.
@MainActor
struct ImportRun {
    let model: ImportModel
    let transactions: GRDBTransactionRepository
    let rules: GRDBCategoryRuleRepository
    let categories: GRDBCategoryRepository
    let categorizer: RuleBasedTransactionCategorizer

    init() throws {
        let db = try AppDatabase.inMemory()
        transactions = GRDBTransactionRepository(database: db)
        rules = GRDBCategoryRuleRepository(database: db)
        categories = GRDBCategoryRepository(database: db)
        categorizer = RuleBasedTransactionCategorizer(repository: rules, categories: categories)
        model = ImportModel(
            registry: ParserRegistry(parsers: BankParsersBY.all),
            accounts: GRDBAccountRepository(database: db),
            transactions: transactions,
            imports: GRDBImportRepository(database: db),
            categories: categories,
            categorizer: categorizer
        )
    }

    func run(set: MerchantSet, includeMCC: Bool, reverse: Bool) async throws -> [CategorySample] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("CategoryPDF-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let observing = Task { await model.observeAccounts() }
        let histories = Task { await model.observeBatches() }
        defer { histories.cancel() }
        defer {
            observing.cancel()
            try? FileManager.default.removeItem(at: folder)
        }

        let a = CategoryPDF.allCases.filter(\.hasMCC)
        let b = CategoryPDF.allCases.filter { !$0.hasMCC }
        let formats = reverse ? b + a : a + b
        let catalog = try await categories.categories()
        var samples: [CategorySample] = []
        var decisions: [FinanceTransaction] = []
        for after in [false, true] {
            var batches: [(statement: CategoryStatement, id: UUID)] = []
            for format in formats {
                for currency in format.currencies {
                    let statement = CategoryStatement(format: format, currency: currency, set: set,
                                                      includeMCC: includeMCC, afterReview: after)
                    let id = try await load(statement, in: folder)
                    batches.append((statement, id))
                }
            }

            // Обе стороны перевода видны только после второй загрузки. Читаем заново из GRDB.
            let all = try await transactions.transactions(TransactionQuery())
            try #require(all.count == samples.count + batches.reduce(0) { $0 + $1.statement.expected.count })
            for (statement, id) in batches {
                let saved = all.filter { $0.importBatchID == id }
                samples += try check(saved, against: statement, catalog: catalog)
            }
            if set == .development {
                let ids = Set(batches.map(\.id))
                let linked = all.filter { $0.transferPairID != nil && $0.importBatchID.map(ids.contains) == true }
                #expect(linked.map(\.amount.minorUnits).sorted() == [-4500, 4500])
                #expect(Set(linked.compactMap(\.transferPairID)).count == 1)
            }
            if !after {
                decisions = try await answer(set, all: all, catalog: catalog, includeMCC: includeMCC)
                try await checkSaved(decisions)
            }
        }

        try await CategoryBackfill.run(transactions: transactions, categorizer: categorizer)
        let final = try await transactions.transactions(TransactionQuery())
        #expect(final.count == samples.count)
        try await checkSaved(decisions)
        #expect(try await rules.rules().count == 1)
        return samples.sorted { $0.key < $1.key }
    }

    func load(
        _ statement: CategoryStatement, in folder: URL, pdf: Data? = nil, newAccount: Bool? = nil
    ) async throws -> UUID {
        let url = folder.appendingPathComponent(statement.fileName)
        try (pdf ?? statement.pdf().data()).write(to: url)
        await model.open(url)
        let file = statement.fileName
        try #require(model.phase == .preview, "\(file)")
        let plan = try #require(model.plan)
        let count = statement.expected.count
        #expect(plan.bank == statement.format.bank, "\(file)")
        #expect(plan.account.currency == statement.currency, "\(file)")
        #expect(plan.isNewAccount == (newAccount ?? !statement.afterReview), "\(file)")
        #expect(plan.statement.warnings.isEmpty, "\(file)")
        #expect(plan.statement.rows.count == count, "\(file)")
        #expect(plan.duplicates == 0, "\(file)")
        #expect(model.alreadyImported == nil, "\(file)")
        try #require(plan.newTransactions.count == count, "\(file)")
        // Обе выписки Приора в BYN охватывают один месяц. Контракт идёт первым
        // в обоих порядках. У остальных банков предупреждения быть не должно.
        let requiresConfirmation = statement.format == .priorAccount
        let waitUntil = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < waitUntil {
            if requiresConfirmation ? !model.overlaps.isEmpty : !model.overlapBlocksImport { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(model.overlaps.count == (requiresConfirmation ? 1 : 0), "\(file)")
        if requiresConfirmation {
            try #require(model.overlapBlocksImport, "\(file)")
            // Здесь действительно два разных счёта. Как и в превью, подтверждаем
            // создание второго только после загрузки сравнения с первым.
            let comparison = Task { await model.observePostingMatches() }
            defer { comparison.cancel() }
            while model.postingMatches == nil, ContinuousClock.now < waitUntil {
                try await Task.sleep(for: .milliseconds(5))
            }
            try #require(model.postingMatches?.groups.isEmpty == true)
            model.overlapAccepted = true
        }
        try #require(!model.overlapBlocksImport, "\(file)")
        await model.confirm()
        try #require(model.phase == .done(imported: count), "\(file)")

        let persisted = try await transactions.transactions(TransactionQuery(accountID: plan.account.id))
        let saved = persisted.filter { $0.importBatchID == plan.batchID }
        try #require(saved.count == count, "\(file)")
        for preview in plan.newTransactions {
            let item = try #require(saved.first { $0.id == preview.id })
            #expect(item.categoryID == preview.categoryID && item.kind == preview.kind, "\(file)")
        }

        // Дожидаемся публикации нового счёта перед проверкой автоподбора на повторе.
        let deadline = ContinuousClock.now + .seconds(5)
        while !model.accounts.contains(where: { $0.id == plan.account.id }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await model.open(url)
        try #require(model.phase == .preview, "\(file)")
        let repeatPlan = try #require(model.plan)
        #expect(model.alreadyImported?.id == plan.batchID, "\(file)")
        #expect(repeatPlan.account.id == plan.account.id, "\(file)")
        #expect(repeatPlan.duplicates == count, "\(file)")
        #expect(repeatPlan.transactionsToSave.isEmpty && repeatPlan.transferLinks.isEmpty, "\(file)")
        return plan.batchID
    }

    func check(_ saved: [FinanceTransaction], against statement: CategoryStatement,
               catalog: [FinanceCategory]) throws -> [CategorySample] {
        let file = statement.fileName
        var remaining = saved
        var samples: [CategorySample] = []
        #expect(Set(saved.compactMap(\.fingerprint)).count == statement.expected.count, "\(file)")
        for (index, row) in statement.expected.enumerated() {
            // Извлечение по одному учитывает кратность одинаковых покупок и обратный порядок строк.
            let position = try #require(remaining.firstIndex {
                $0.amount.minorUnits == row.minor && $0.merchantRaw.contains(row.name)
            }, "\(file) \(row.name) \(row.minor), осталось \(remaining.map(\.merchantRaw))")
            let item = remaining.remove(at: position)
            #expect(item.amount == Money(minorUnits: row.minor, currency: statement.currency), "\(file) \(row.name)")
            #expect(item.originalAmount == statement.original(row), "\(file) \(row.name)")
            #expect(item.bookedAt == statement.bookedAt(row), "\(file) \(row.name)")
            #expect(item.mcc == statement.mcc(row), "\(file) \(row.name)")
            #expect(item.kind == row.kind, "\(file) \(row.name)")
            #expect(!item.categoryLocked && !item.isPending && item.source == .imported)
            let actual = try item.categoryID.map { id in
                try #require(catalog.first { $0.id == id }?.systemKey, "\(file) \(row.name)")
            }
            samples.append(CategorySample(key: "\(file)/\(index)", bank: statement.format.bank.id,
                                          after: statement.afterReview, row: row, amount: item.amount,
                                          mcc: item.mcc, actual: actual))
        }
        #expect(remaining.isEmpty, "\(file)")
        return samples
    }

    /// До обратной раскладки видно, какие решения действительно записала анкета.
    func checkSaved(_ decisions: [FinanceTransaction]) async throws {
        let final = try await transactions.transactions(TransactionQuery())
        for choice in decisions {
            let item = try #require(final.first { $0.id == choice.id })
            #expect(item.kind == choice.kind)
            #expect(item.categoryID == choice.categoryID)
            #expect(item.categoryLocked == choice.categoryLocked)
        }
    }

    private func answer(_ set: MerchantSet, all: [FinanceTransaction], catalog: [FinanceCategory],
                        includeMCC: Bool) async throws -> [FinanceTransaction] {
        let queue = QuickReview.queue(UncategorizedReview.groups(all))
        let key = set.question.lowercased()
        let group = try #require(queue.first { $0.id == .merchant(key) })
        let category = FinanceCategory.systemID(for: set.answer)
        if includeMCC {
            let suggestions = QuickReview.suggestions(for: group, transactions: all, categories: catalog)
            #expect(suggestions.first == category)
        }
        let assignment = UncategorizedReview.assign(group, to: category, always: true, rules: try await rules.rules())
        let rule = try #require(assignment.rule)
        #expect(Set(assignment.updated.map(\.id)) == Set(group.transactions.map(\.id)))
        // #108: новое правило явно ограничено покупками и возвратами, даже если у мерчанта ещё нет доходов.
        #expect(rule.conditions == [.merchantKey(key), .merchantSide(.expense)])
        #expect(rule.categoryID == category)
        #expect(assignment.updated.allSatisfy { $0.categoryID == category && !$0.categoryLocked })
        try await transactions.save(assignment.updated, with: rule)
        guard set == .development else { return assignment.updated }

        let channel = try #require(QuickReview.channelGroups(all).first { $0.id == "mobile" })
        #expect(channel.transactions.count == 3)
        #expect(channel.transactions.allSatisfy { AlwaysRule.merchantKey(for: $0) == nil })
        func select(_ minor: Int64) throws -> QuickReview.ChannelGroup {
            let item = try #require(channel.transactions.first { $0.amount.minorUnits == minor })
            let selected = try #require(channel.selecting([item.id]))
            #expect(selected.transactions.map(\.id) == [item.id])
            return selected
        }
        let telecom = FinanceCategory.systemID(for: "telecom")
        let paid = QuickReview.assign(try select(-811), to: telecom)
        let transfer = QuickReview.markAsTransfers(try select(-812))
        #expect(paid.count == 1 && paid.first?.categoryLocked == true && paid.first?.categoryID == telecom)
        #expect(transfer.count == 1 && transfer.first?.kind == .transfer && transfer.first?.categoryID == nil)
        #expect(paid.first?.amount.minorUnits == -811 && transfer.first?.amount.minorUnits == -812)
        let unknown = try select(-813)

        // Две одинаковые покупки. На одной меняем категорию, у второй снимаем её вручную.
        var purchases = all.filter {
            $0.amount == Money(minorUnits: -701, currency: .byn) && $0.merchantRaw == "Retail BLR MINSK KAFE LUNA"
        }
        try #require(purchases.count == 2)
        purchases[0].categoryID = FinanceCategory.systemID(for: "gifts")
        purchases[1].categoryID = nil
        purchases[0].categoryLocked = true
        purchases[1].categoryLocked = true
        try await transactions.save(purchases + paid + transfer)
        return assignment.updated + purchases + paid + transfer + unknown.transactions
    }
}
