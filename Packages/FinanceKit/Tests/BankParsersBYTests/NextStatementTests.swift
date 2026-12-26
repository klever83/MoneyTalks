import Categorization
import Domain
@testable import FeatureImport
@testable import FeatureTransactions
import Foundation
import Persistence
import Testing

extension CategoryImportTests {
    @Test("BRAVO без кода и одноимённое кафе в другой выписке требуют разных ответов")
    @MainActor
    func differentMerchantCode() async throws {
        let run = try ImportRun()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MCC-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let observing = Task { await run.model.observeAccounts() }
        let histories = Task { await run.model.observeBatches() }
        defer {
            observing.cancel()
            histories.cancel()
            try? FileManager.default.removeItem(at: folder)
        }
        let defaults = try #require(UserDefaults(suiteName: "ReviewMCC-\(UUID())"))
        let review = UncategorizedViewModel(transactions: run.transactions, rules: run.rules, defaults: defaults)
        _ = try await run.answerFirstMonth(in: folder, review: review)
        var file = CategoryStatement(format: .belarusbank, currency: .byn, set: .development,
                                     includeMCC: true, afterReview: true)
        file.reviewRows = [
            .init("BRAVO", -1550, "cafes", 5812), .init("BRAVO", -300, "groceries", 5411),
            .init("BRAVO", -200, "groceries")
        ]
        let batch = try await run.load(file, in: folder, newAccount: true)
        let rows = try await run.transactions.transactions(TransactionQuery()).filter { $0.importBatchID == batch }
        let groceries = FinanceCategory.systemID(for: "groceries")
        let cafes = FinanceCategory.systemID(for: "cafes")
        let disputed = try #require(rows.first { $0.mcc == 5812 })
        #expect(disputed.categoryID == nil)
        #expect(rows.count == 3)
        #expect(rows.filter { $0.id != disputed.id }.allSatisfy { $0.categoryID == groceries })
        let session = try #require(await review.startSession())
        let question = try #require(session.current)
        guard case .merchant(let group) = question else {
            Issue.record("Ожидался вопрос о кафе")
            return
        }
        #expect(group.transactions.map(\.id) == [disputed.id])
        let catalog = try await run.categories.categories()
        let hints = review.suggestions(for: group, categories: catalog)
        let restored = QuickReview.suggestions(
            for: group, index: .init([]), categories: catalog,
            rules: RuleCategorizer(rules: try await run.rules.rules())
        )
        #expect(Set(restored.prefix(2)) == [groceries, cafes])
        #expect(Set(hints.prefix(2)) == [groceries, cafes])
        await session.answerMerchant(question.id, categoryID: cafes)
        #expect(session.current == nil)
        let saved = try await run.transactions.transactions(TransactionQuery())
        #expect(saved.first { $0.id == disputed.id }?.categoryID == cafes)
        // Повторяем только подбор правил на новых покупках, без дедупликации файлов.
        let again = try await run.categorizer.categorize(rows.map { row in
            var next = row
            next.categoryID = nil
            return next
        })
        #expect(again.allSatisfy { $0.categoryID == ($0.mcc == 5812 ? cafes : groceries) })
    }

    /// В каждой паре вторая выписка побайтно одинакова. Отличие — есть ли в базе
    /// октябрьская выписка с ответами из настоящей месячной анкеты.
    @Test("Следующая выписка после 3 + 2 и на чистой базе", arguments: [true, false])
    @MainActor
    func nextStatement(includeMCC: Bool) async throws {
        let formats = CategoryPDF.allCases
        let files = formats.map { format in
            var statement = CategoryStatement(format: format, currency: .byn, set: .development,
                                              includeMCC: includeMCC, afterReview: true)
            // Первые три магазина знакомы. NIMBUS встречается впервые и не имеет MCC.
            var rows: [CategoryRow] = [
                .init("LUNA", -701, "cafes", 5812, family: "luna"),
                .init("LUNA", -539, "cafes", 5812, family: "luna"),
                .init("ORBITA", -1427, "health", 5912, family: "orbita"),
                .init("BRAVO", -1550, "groceries", 5411, family: "bravo"),
                .init("NIMBUS", -320, "gifts", family: "nimbus")
            ]
            if format == .priorCard {
                // Суммы совпадают с октябрём, но ни одно из новых списаний не является переводом себе.
                rows += [.init("MOBILE BANK", -811, nil), .init("MOBILE BANK", -812, nil)]
            }
            if format == .bsb { rows.append(.init("Списание P2P", -1750, "transfers_people")) }
            statement.reviewRows = rows
            return (statement, statement.pdf().data())
        }
        let a = files.filter { $0.0.format.hasMCC }
        let b = files.filter { !$0.0.format.hasMCC }
        for learned in [false, true] {
            let forward = try await ImportRun().nextMonth(a + b, learned: learned)
            let backward = try await ImportRun().nextMonth(b + a, learned: learned)
            #expect(forward == backward)
            for item in forward {
                let known = ["LUNA", "ORBITA", "BRAVO"].contains(item.row.name)
                let automatic = item.mcc != nil || (known && learned) || item.row.name == "Списание P2P"
                #expect(item.actual == (automatic ? item.row.category : nil), "\(item.key) \(item.row.name)")
            }
            print("#204 BYN MCC=\(includeMCC) ответы=\(learned)\n" + BankScores(forward).report().joined(separator: "\n"))
        }
    }
}

@MainActor
private extension ImportRun {
    func nextMonth(_ files: [(CategoryStatement, Data)], learned: Bool) async throws -> [CategorySample] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Review-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let observing = Task { await model.observeAccounts() }
        let histories = Task { await model.observeBatches() }
        defer {
            observing.cancel()
            histories.cancel()
            try? FileManager.default.removeItem(at: folder)
        }
        let defaults = try #require(UserDefaults(suiteName: "NextStatement-\(UUID())"))
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let prior = learned ? try await answerFirstMonth(in: folder, review: review) : []
        let catalog = try await categories.categories()
        var samples: [CategorySample] = []
        for (statement, pdf) in files {
            let existing = learned && statement.format == .priorCard
            let id = try await load(statement, in: folder, pdf: pdf, newAccount: !existing)
            let rows = try await transactions.transactions(TransactionQuery()).filter { $0.importBatchID == id }
            samples += try check(rows, against: statement, catalog: catalog)
        }
        try await checkSaved(prior)
        #expect(try await rules.rules().count == (learned ? 3 : 0))
        let session = try #require(await review.startSession())
        let stores = session.questions.compactMap { question -> String? in
            guard case .merchant(let group) = question else { return nil }
            return group.merchantKey
        }
        // С MCC часть старых покупок распознана сразу. Новый магазин
        // встречается во всех восьми файлах и занимает второе место по частоте.
        let hasCodes = files.contains { $0.0.includeMCC }
        let cold = hasCodes ? ["luna", "nimbus", "bravo"] : ["luna", "bravo", "orbita"]
        #expect(stores == (learned ? ["nimbus"] : cold))
        #expect(session.questions.count == stores.count + 2)
        // В октябре всё разобрано. Для полного декабря считаем и четвёртый
        // магазин за пределами первых пяти карточек. Каждый платёж — отдельный ответ.
        let allStores = QuickReview.queue(review.groups, limit: .max)
        let payments = review.channels.flatMap(\.transactions)
        #expect(payments.count == 2)
        #expect(allStores.count + payments.count == (learned ? 3 : 6))
        // Подсказка по MCC из другого банка всё ещё требует нажатия.
        if !learned && hasCodes {
            for case .merchant(let group) in session.questions {
                let key = try #require(group.merchantKey)
                guard key != "nimbus" else { continue }
                let expected = try #require(samples.first { $0.row.family == key }?.row.category)
                let hints = review.suggestions(for: group, categories: catalog)
                #expect(hints.first == FinanceCategory.systemID(for: expected))
            }
        }
        return samples.sorted { $0.key < $1.key }
    }

    func answerFirstMonth(in folder: URL, review: UncategorizedViewModel) async throws -> [FinanceTransaction] {
        var first = CategoryStatement(format: .priorCard, currency: .byn, set: .development,
                                      includeMCC: false, afterReview: false)
        first.reviewRows = [
            .init("LUNA", -800, "cafes"), .init("BRAVO", -900, "groceries"),
            .init("ORBITA", -450, "health"), .init("MOBILE BANK", -811, nil), .init("MOBILE BANK", -812, nil)
        ]
        _ = try await load(first, in: folder)
        let session = try #require(await review.startSession())
        try #require(session.questions.count == 5)
        for question in session.questions {
            switch question {
            case .merchant(let group):
                let choice = try #require(first.rows.first { $0.name.lowercased() == group.merchantKey }?.category)
                await session.answerMerchant(question.id, categoryID: FinanceCategory.systemID(for: choice))
            case .payment(let group, let id):
                let people = FinanceCategory.systemID(for: "transfers_people")
                let own = group.transactions.first?.amount.minorUnits == -812
                await session.answerChannel(question.id, answers: [id: own ? .ownTransfer : .expense(people)])
            case .channel: Issue.record("В месяце нужен отдельный вопрос о платеже")
            }
        }
        try #require(session.current == nil && session.ownTransfers == 1)
        let saved = try await transactions.transactions(TransactionQuery())
        let people = FinanceCategory.systemID(for: "transfers_people")
        let outgoing = try #require(saved.first { $0.amount.minorUnits == -811 })
        #expect(outgoing.kind == .expense && outgoing.categoryID == people && outgoing.categoryLocked)
        #expect(saved.contains { $0.amount.minorUnits == -812 && $0.kind == .transfer })
        return saved
    }
}
