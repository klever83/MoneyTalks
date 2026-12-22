import BankParsersBY
import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

/// Повторный импорт после изменения границ страниц в вымышленных выписках.
extension StatementWrapTests {
    private func oldBNBLayout() throws -> ParsedStatement {
        var old = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        try #require(old.rows.count == 3)
        for index in [1, 2] {
            old.rows[index].description = try #require(old.rows[index].previousPageDescription)
        }
        return old
    }

    private func firstImport(_ file: ParsedStatement, bank: BankInfo = BankParsersBY.bnb) throws -> ImportPlan {
        let plan = ImportPlanner.plan(
            statement: file, bank: bank, account: ImportPlanner.proposedAccount(for: file, bank: bank),
            isNewAccount: true, existingFingerprints: [], existingAccounts: [],
            earliestTransactionDate: nil, recentTransactions: [], walletName: "Наличные"
        )
        try #require(plan.newTransactions.count == file.rows.count)
        return plan
    }

    private func replay(
        _ file: ParsedStatement, on account: Account, history: [FinanceTransaction], bank: BankInfo = BankParsersBY.bnb
    ) -> ImportPlan {
        ImportPlanner.plan(
            statement: file, bank: bank, account: account, isNewAccount: false,
            existingFingerprints: Set(history.compactMap(\.fingerprint)), existingAccounts: [account],
            earliestTransactionDate: history.filter { $0.deletedAt == nil }.map(\.bookedAt).min(),
            recentTransactions: [], accountTransactions: history, walletName: "Наличные"
        )
    }

    private func balance(after plan: ImportPlan, history: [FinanceTransaction]) -> Int64 {
        let active = history.filter { $0.deletedAt == nil && !plan.supersededHolds.contains($0.id) }
        return (active + plan.newTransactions).reduce(plan.account.openingBalance.minorUnits) {
            $0 + $1.amount.minorUnits
        }
    }

    private func saveImport(_ plan: ImportPlan, in database: AppDatabase) async throws {
        let batch = ImportBatch(
            id: plan.batchID, accountID: plan.account.id, bankName: plan.bank.name, fileName: "Проверка.pdf",
            period: plan.statement.period, transactionCount: plan.newTransactions.count,
            duplicateCount: plan.duplicates, createdAccount: plan.isNewAccount
        )
        try await GRDBImportRepository(database: database).commitImport(
            batch: batch, accounts: plan.accountsToSave, transactions: plan.transactionsToSave,
            links: plan.transferLinks, supersededHolds: plan.supersededHolds, snapshot: plan.snapshot
        )
    }

    private func purchase(_ label: String, _ amount: Int64, at date: Date, mcc: Int? = nil) -> ParsedRow {
        var row = ParsedRow(
            bookedAt: date, amount: Money(minorUnits: amount, currency: .byn), description: label, mcc: mcc
        )
        row.pageDetail = label
        return row
    }

    @Test("Одно прямое совпадение оставляет обе спорные строки на проверку", arguments: [false, true])
    func previousLayoutPartialDirect(withBoundary: Bool) throws {
        let bank = BankParsersBY.alfabank
        var old = try parse(fixture(.alfabank, .comma), bank: .alfabank)
        let date = try #require(old.rows.first?.bookedAt)
        old.rows = [purchase("CAFE", -500, at: date), purchase("CENTRAL MARKET", -700, at: date)]
        old.openingBalance = Money(minorUnits: 10_000, currency: .byn)
        old.closingBalance = Money(minorUnits: 8_800, currency: .byn)
        let first = try firstImport(old, bank: bank)
        var current = old
        current.rows = [purchase("CAFE CENTRAL", -500, at: date), purchase("MARKET", -700, at: date), old.rows[0]]
        if withBoundary {
            for index in 0...1 {
                current.rows[index].previousPageDescription = old.rows[index].description
                current.rows[index].previousPageBreaks = [1]
            }
        }
        current.closingBalance = Money(minorUnits: 8_300, currency: .byn)

        let plan = replay(current, on: first.account, history: first.newTransactions, bank: bank)
        #expect(plan.duplicates == 1)
        #expect(plan.newTransactions.isEmpty)
        #expect(plan.statement.warnings.contains { !$0.isInformational && $0.reason == .deferredTransactions(count: 2) })
        // Пока пара не сверена, оставляем остаток после старого импорта.
        #expect(balance(after: plan, history: first.newTransactions) == 8_800)
    }

    @Test("Прямые совпадения с верным MCC сохраняют все четыре новые покупки при любом порядке",
          arguments: [false, true])
    func previousLayoutDirectMCC(reverse: Bool) throws {
        var old = try parse(fixture(.bnb, .comma), bank: .bnb)
        let date = try #require(old.rows.first?.bookedAt)
        old.rows = [purchase("CAFE", -500, at: date, mcc: 5411), purchase("CENTRAL MARKET", -700, at: date, mcc: 5411)]
        old.closingBalance = Money(minorUnits: 8_800, currency: .byn)
        let first = try firstImport(old)
        var current = old
        current.rows = [
            purchase("CAFE CENTRAL", -500, at: date, mcc: 5411), purchase("MARKET", -700, at: date, mcc: 5411),
            purchase("CAFE", -500, at: date, mcc: 5912), purchase("CENTRAL MARKET", -700, at: date, mcc: 5912),
        ] + old.rows
        if reverse { current.rows.reverse() }
        current.closingBalance = Money(minorUnits: 6_400, currency: .byn)

        let plan = replay(current, on: first.account, history: first.newTransactions)
        let added = plan.newTransactions
        #expect(plan.duplicates == 2 && added.count == 4)
        #expect(added.filter { $0.mcc == 5411 }.map(\.merchantRaw).sorted() == ["CAFE CENTRAL", "MARKET"])
        #expect(added.filter { $0.mcc == 5912 }.map(\.merchantRaw).sorted() == ["CAFE", "CENTRAL MARKET"])
        #expect(plan.statement.warnings.isEmpty)
        #expect(balance(after: plan, history: first.newTransactions) == 6_400)
    }

    @Test("При двух отложенных проведениях на разных листах порядок строк не решает судьбу заметки",
          arguments: [false, true], [false, true])
    func previousLayoutTwoPostings(reverse: Bool, intervening: Bool) throws {
        var old = try oldBNBLayout()
        old.rows[2].isPending = true
        var first = try firstImport(old)
        first.newTransactions[2].note = "Бронь"
        var current = try parse(fixture(.bnb, .comma), bank: .bnb)
        current.rows[2].bookedAt.addTimeInterval(60)
        var another = current.rows[2]
        another.bookedAt.addTimeInterval(60)
        if intervening {
            let time = another.bookedAt.addingTimeInterval(-15)
            current.rows.insert(purchase("LUNA", -100, at: time), at: 2)
        }
        current.rows.append(another)
        if reverse { current.rows.reverse() }
        current.closingBalance = Money(minorUnits: intervening ? 11_131 : 11_231, currency: .byn)
        let plan = replay(current, on: first.account, history: first.newTransactions)
        #expect(plan.supersededHolds.isEmpty)
        #expect(plan.newTransactions.allSatisfy { $0.note.isEmpty && $0.merchantRaw == "LUNA" })
        #expect(plan.newTransactions.count == (intervening ? 1 : 0))
        #expect(plan.statement.warnings.contains { !$0.isInformational })
    }

    @Test("Сентябрьское списание в BYN не скрывает октябрьский холд в EUR при изменении курса")
    func previousLayoutForeignWithUnrelatedPosting() throws {
        var old = try oldBNBLayout()
        var current = try parse(fixture(.bnb, .comma), bank: .bnb)
        let foreign = Money(minorUnits: -1_000, currency: .eur)
        old.rows[2].isPending = true
        old.rows[2].amount = Money(minorUnits: -3_510, currency: .byn)
        old.rows[2].originalAmount = foreign
        old.closingBalance = Money(minorUnits: 7_723, currency: .byn)
        current.rows[2].amount = Money(minorUnits: -3_498, currency: .byn)
        current.rows[2].originalAmount = foreign
        current.closingBalance = Money(minorUnits: 7_735, currency: .byn)

        // В истории на день больше. После списания 30 сентября на начало октября ровно 100 BYN.
        let october = try #require(current.period)
        let september = october.start.addingTimeInterval(-86_400)
        old.period = DateInterval(start: september, end: october.end)
        old.openingBalance = Money(minorUnits: 13_498, currency: .byn)
        old.rows.insert(purchase("PART-EAST SOUTH PART-SOUTH", -3_498, at: september, mcc: 5411), at: 0)
        let first = try firstImport(old)
        let hold = try #require(first.newTransactions.first { $0.isPending })
        let plan = replay(current, on: first.account, history: first.newTransactions)

        if plan.newTransactions.isEmpty {
            // При недоказанной связи допустима явная отсрочка проведения или всей пары.
            let count = current.rows.count - plan.duplicates
            #expect(count == 1 || count == 2)
            #expect(plan.statement.warnings.contains {
                !$0.isInformational && ($0.reason == .deferredTransactions(count: count)
                    || $0.reason == .deferredHolds(count: count))
            })
            #expect(plan.supersededHolds.isEmpty)
            #expect(balance(after: plan, history: first.newTransactions) == 7_723)
        } else {
            #expect(plan.duplicates == 2)
            #expect(plan.replacedHolds.map(\.id) == [hold.id])
            #expect(plan.cancelledHolds.isEmpty)
            #expect(plan.newTransactions.map(\.amount) == [current.rows[2].amount])
            #expect(plan.newTransactions.first?.originalAmount == foreign)
            #expect(plan.newTransactions.first?.isPending == false)
            #expect(balance(after: plan, history: first.newTransactions) == 7_735)
        }
    }

    @Test("Заметка остаётся на прежнем холде, когда за секунду до него есть отдельное списание")
    func previousLayoutPendingNote() async throws {
        var old = try oldBNBLayout()
        old.rows[2].isPending = true
        var first = try firstImport(old)
        let note = "Заметка о бронировании"
        first.newTransactions[2].note = note
        let db = try AppDatabase.inMemory()
        try await saveImport(first, in: db)
        let transactions = GRDBTransactionRepository(database: db)
        let query = TransactionQuery(accountID: first.account.id)
        let history = try await transactions.transactions(query)
        let hold = try #require(history.first { $0.isPending && $0.note == note })
        var accounts = GRDBAccountRepository(database: db).observeAccounts().makeAsyncIterator()
        let account = try #require(try await accounts.next()?.first)

        var current = try parse(fixture(.bnb, .comma), bank: .bnb)
        var posted = current.rows[2]
        posted.bookedAt.addTimeInterval(-1)
        current.rows[2].isPending = true
        current.rows.insert(posted, at: 2)
        current.closingBalance = Money(minorUnits: 11_231, currency: .byn)
        let plan = replay(current, on: account, history: history)
        #expect(plan.supersededHolds.isEmpty)
        #expect(plan.duplicates == 3)
        #expect(plan.newTransactions.map(\.bookedAt) == [posted.bookedAt])
        if plan.hasChanges { try await saveImport(plan, in: db) }

        let live = try await transactions.transactions(query)
        #expect(live.filter(\.isPending).map(\.id) == [hold.id])
        #expect(live.filter { $0.note == note }.map(\.id) == [hold.id])
        let debit = try #require(live.first { !$0.isPending && $0.bookedAt == posted.bookedAt })
        #expect(debit.note.isEmpty)
        #expect(debit.merchantRaw == posted.description && debit.amount == posted.amount)
    }

    @MainActor
    @Test("После ручного удаления SOUTH сохранённая партия защищает обе строки старого переноса")
    func previousLayoutManualDeletion() async throws {
        let first = try firstImport(oldBNBLayout())
        let db = try AppDatabase.inMemory()
        try await saveImport(first, in: db)
        let transactions = GRDBTransactionRepository(database: db)
        let account = first.account
        let query = TransactionQuery(accountID: account.id)
        let saved = try await transactions.transactions(query)
        var south = try #require(saved.first { $0.merchantRaw == "PART-EAST SOUTH PART-SOUTH" })
        try await transactions.delete(south.id)
        let live = try await transactions.transactions(query)
        let keys = try await transactions.fingerprints(accountID: account.id)
        try #require(live.count == 2 && !live.contains { $0.id == south.id })
        try #require(keys.count == 3 && keys == Set(saved.compactMap(\.fingerprint)))
        let accounts = GRDBAccountRepository(database: db)
        var balances = accounts.observeBalances().makeAsyncIterator()
        try #require(try await balances.next()?[account.id]?.minorUnits == 11_233)

        // Выборку истории для повторного импорта выполняет сама модель.
        let model = ImportModel(
            registry: ParserRegistry(parsers: [BNBBankParser()]), accounts: accounts, transactions: transactions,
            imports: GRDBImportRepository(database: db), categories: GRDBCategoryRepository(database: db),
            categorizer: RuleBasedTransactionCategorizer(repository: GRDBCategoryRuleRepository(database: db))
        )
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try fixture(.bnb, .comma).data().write(to: url)
        await model.open(url)
        await model.setTarget(.existing(account.id))
        let plan = try #require(model.plan)
        try #require(!plan.isNewAccount && plan.account.id == account.id)
        #expect(plan.newTransactions.map(\.merchantRaw) == [])
        #expect(balance(after: plan, history: live) == 11_233)

        // Проверяем отдельно сверку, если запись о ручном удалении уже дошла до планировщика.
        south.deletedAt = .now
        try #require(south.supersededByBatchID == nil)
        let current = try parse(fixture(.bnb, .comma), bank: .bnb)
        let direct = replay(current, on: account, history: live + [south])
        #expect(direct.newTransactions.map(\.merchantRaw) == [])
        #expect(balance(after: direct, history: live) == 11_233)
    }

    @Test("Две старые границы с общей средней строкой подтверждаются вместе", arguments: [false, true])
    func previousLayoutConsecutiveBreaks(reverse: Bool) throws {
        let current = try parse(fixture(.bnb, .comma), bank: .bnb)
        var old = current
        old.rows[0].description = "NORTH"
        old.rows[1].description = "PART-NORTH EAST"
        old.rows[2].description = "PART-EAST SOUTH PART-SOUTH"
        let first = try firstImport(old)
        var next = current
        if reverse { next.rows.reverse() }
        let plan = replay(next, on: first.account, history: first.newTransactions)

        #expect(!plan.hasChanges && plan.newTransactions.isEmpty)
        #expect(balance(after: plan, history: first.newTransactions) == 11_232)
        #expect(plan.duplicates == 3 && plan.statement.warnings.isEmpty)
    }

    @Test("Пробел после дефиса не отменяет повтор, доказанный двумя старыми отпечатками")
    func previousLayoutSpaceInsideDetail() throws {
        let first = try firstImport(oldBNBLayout())
        var current = try parse(fixture(.bnb, .comma), bank: .bnb)
        current.rows[2].description = "SOUTH PART- SOUTH"
        current.rows[2].pageDetail = current.rows[2].description

        // До запуска сверки проверяем оба старых ключа с пробелом из нового документа.
        var pair = Array(current.rows.suffix(2))
        pair[0].description = "EAST"
        pair[1].description = "PART-EAST " + pair[1].description
        let keys = ImportDeduplicator.fingerprints(for: pair, accountID: first.account.id)
        try #require(keys == first.newTransactions.suffix(2).compactMap(\.fingerprint))

        let plan = replay(current, on: first.account, history: first.newTransactions)
        #expect(plan.duplicates == 3)
        #expect(!plan.hasChanges && plan.newTransactions.isEmpty)
        #expect(plan.statement.warnings.isEmpty)
        #expect(balance(after: plan, history: first.newTransactions) == 11_232)
    }
}
