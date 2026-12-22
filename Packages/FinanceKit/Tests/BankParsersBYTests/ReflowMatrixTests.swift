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

/// Сравнение с сохранённой партией и повторная загрузка после записи результата.
extension StatementWrapTests {
    /// Для сверки стыков нужна история вместе с архивными холдами и удалёнными вручную строками.
    /// Остаток и начало истории по-прежнему определяют только действующие операции.
    private func storedReplay(
        _ file: ParsedStatement, in db: AppDatabase, bank: BankInfo = BankParsersBY.bnb
    ) async throws -> (plan: ImportPlan, history: [FinanceTransaction]) {
        var accounts = GRDBAccountRepository(database: db).observeAccounts().makeAsyncIterator()
        let account = try #require(try await accounts.next()?.first)
        let transactions = GRDBTransactionRepository(database: db)
        var query = TransactionQuery(accountID: account.id)
        query.includeSupersededHolds = file.needsHoldHistory
        query.includeDeletedForPageComparison = file.rows.contains { $0.pageDetail != nil }
        let history = try await transactions.transactions(query)
        let plan = ImportPlanner.plan(
            statement: file, bank: bank, account: account, isNewAccount: false,
            existingFingerprints: try await transactions.fingerprints(accountID: account.id),
            existingAccounts: [account], earliestTransactionDate: try await transactions.earliestBookedAt(accountID: account.id),
            recentTransactions: [], accountTransactions: history, walletName: "Наличные"
        )
        return (plan, history)
    }

    /// Прямые совпадения обязательны. Для спорного остатка группы проверяем число отложенных строк.
    private func checkOldRows(_ plan: ImportPlan, total: Int, direct: Int) {
        #expect((direct...total).contains(plan.duplicates))
        let count = total - plan.duplicates
        if count > 0 {
            #expect(plan.statement.warnings.contains {
                !$0.isInformational && ($0.reason == .deferredTransactions(count: count)
                    || $0.reason == .deferredHolds(count: count))
            })
        }
    }

    @Test("Второй экземпляр старой пары остаётся учтённым, когда первый занят прямым совпадением",
          arguments: [false, true])
    func previousLayoutSecondOccurrence(reverse: Bool) throws {
        let bank = BankParsersBY.alfabank
        var old = try parse(fixture(.alfabank, .comma), bank: .alfabank)
        let date = try #require(old.rows.first?.bookedAt)
        let pair = [purchase("CAFE", -500, at: date), purchase("CENTRAL MARKET", -700, at: date)]
        old.rows = pair + pair
        old.openingBalance = Money(minorUnits: 10_000, currency: .byn)
        old.closingBalance = Money(minorUnits: 7_600, currency: .byn)
        let first = try firstImport(old, bank: bank)
        let saved = first.newTransactions
        let secondKeys = pair.map { ImportDeduplicator.fingerprint(for: $0, accountID: first.account.id, occurrence: 1) }
        try #require(saved.suffix(2).compactMap(\.fingerprint) == secondKeys)
        try #require(Set(saved.compactMap(\.fingerprint)).count == 4)

        var current = old
        current.rows = [purchase("CAFE CENTRAL", -500, at: date), purchase("MARKET", -700, at: date)] + pair
        if reverse { current.rows.reverse() }
        let plan = replay(current, on: first.account, history: saved, bank: bank)
        #expect(plan.newTransactions.map(\.merchantRaw) == [])
        checkOldRows(plan, total: 4, direct: 2)
        #expect(balance(after: plan, history: saved) == 7_600)
    }

    @Test("Три покупки с разными MCC сохраняют названия и кратность при повторной загрузке",
          arguments: [false, true])
    func previousLayoutTripleMCC(reverse: Bool) async throws {
        var old = try parse(fixture(.bnb, .comma), bank: .bnb)
        let date = try #require(old.rows.first?.bookedAt)
        old.rows = [purchase("CAFE", -500, at: date, mcc: 5411), purchase("CENTRAL MARKET", -700, at: date, mcc: 5411)]
        old.closingBalance = Money(minorUnits: 8_800, currency: .byn)
        let db = try AppDatabase.inMemory()
        try await saveImport(firstImport(old), in: db)
        var current = old
        current.rows = [
            purchase("CAFE CENTRAL", -500, at: date, mcc: 5411), purchase("MARKET", -700, at: date, mcc: 5411),
            purchase("CAFE", -500, at: date, mcc: 5912), purchase("CENTRAL MARKET", -700, at: date, mcc: 5912),
        ] + old.rows + old.rows
        if reverse { current.rows.reverse() }
        current.closingBalance = Money(minorUnits: 5_200, currency: .byn)

        let (plan, history) = try await storedReplay(current, in: db)
        #expect(plan.duplicates == 2 && plan.newTransactions.count == 6)
        #expect(plan.statement.warnings.isEmpty)
        #expect(balance(after: plan, history: history) == 5_200)
        if plan.hasChanges { try await saveImport(plan, in: db) }

        let (again, saved) = try await storedReplay(current, in: db)
        let added = saved.filter { $0.importBatchID == plan.batchID && $0.deletedAt == nil }
        #expect(added.count == 6)
        #expect(added.filter { $0.mcc == 5411 }.map(\.merchantRaw).sorted() == [
            "CAFE", "CAFE CENTRAL", "CENTRAL MARKET", "MARKET",
        ])
        #expect(added.filter { $0.mcc == 5912 }.map(\.merchantRaw).sorted() == ["CAFE", "CENTRAL MARKET"])
        #expect(again.newTransactions.map(\.merchantRaw) == [])
        #expect(again.duplicates == 8 && !again.hasChanges)
        #expect(balance(after: again, history: saved) == 5_200)
    }

    /// Сначала сохраняем настоящее проведение и проверяем связь архивного холда с новой партией.
    private func postSouth(
        _ old: ParsedStatement, with file: ParsedStatement
    ) async throws -> (db: AppDatabase, posting: FinanceTransaction) {
        let db = try AppDatabase.inMemory()
        let first = try firstImport(old)
        let hold = try #require(first.newTransactions.first { $0.isPending })
        try await saveImport(first, in: db)
        let (plan, _) = try await storedReplay(file, in: db)
        try #require(plan.replacedHolds.map(\.id) == [hold.id])
        try #require(plan.duplicates == 2 && plan.newTransactions.count == 1)
        try await saveImport(plan, in: db)

        let (control, saved) = try await storedReplay(file, in: db)
        let posted = try #require(saved.first { $0.importBatchID == plan.batchID })
        try #require(!posted.isPending && posted.deletedAt == nil && posted.merchantRaw == file.rows[2].description)
        try #require(posted.amount == file.rows[2].amount && posted.originalAmount == file.rows[2].originalAmount)
        try #require(saved.contains { $0.id == hold.id && $0.deletedAt != nil && $0.supersededByBatchID == plan.batchID })
        #expect(control.duplicates == 3 && !control.hasChanges)
        return (db, posted)
    }

    private func foreignSouth() throws -> (old: ParsedStatement, current: ParsedStatement) {
        var old = try oldBNBLayout()
        var current = try parse(fixture(.bnb, .comma), bank: .bnb)
        old.rows[2].isPending = true
        old.rows[2].amount = Money(minorUnits: -3_510, currency: .byn)
        old.rows[2].originalAmount = Money(minorUnits: -1_000, currency: .eur)
        old.closingBalance = Money(minorUnits: 7_723, currency: .byn)
        current.rows[2].amount = Money(minorUnits: -3_498, currency: .byn)
        current.rows[2].originalAmount = old.rows[2].originalAmount
        current.closingBalance = Money(minorUnits: 7_735, currency: .byn)
        return (old, current)
    }

    @Test("После проведения валютного холда пропуск суммы в евро не возвращает соседнее зачисление")
    func previousLayoutPostedWithoutOriginal() async throws {
        let (old, posted) = try foreignSouth()
        let (db, payment) = try await postSouth(old, with: posted)
        var current = posted
        current.rows[2].originalAmount = nil
        let (plan, history) = try await storedReplay(current, in: db)
        try #require(history.contains { $0.id == payment.id && $0.deletedAt == nil })
        #expect(plan.newTransactions.map(\.merchantRaw) == [] && !plan.hasChanges)
        checkOldRows(plan, total: 3, direct: 2)
        #expect(balance(after: plan, history: history) == 7_735)
    }

    @Test("Ручное удаление проведения сохраняет защиту от повторного зачисления на старом стыке")
    func previousLayoutDeletedPosting() async throws {
        var old = try oldBNBLayout()
        old.rows[2].isPending = true
        let current = try parse(fixture(.bnb, .comma), bank: .bnb)
        let (db, payment) = try await postSouth(old, with: current)
        let transactions = GRDBTransactionRepository(database: db)
        try await transactions.delete(payment.id)
        let (plan, history) = try await storedReplay(current, in: db)
        try #require(history.contains { $0.id == payment.id && $0.deletedAt != nil && $0.supersededByBatchID == nil })
        let key = try #require(payment.fingerprint)
        try #require(try await transactions.fingerprints(accountID: payment.accountID).contains(key))
        #expect(plan.newTransactions.map(\.merchantRaw) == [] && !plan.hasChanges)
        checkOldRows(plan, total: 3, direct: 2)
        #expect(balance(after: plan, history: history) == 11_233)
    }

    @Test("Долларовый холд остаётся на месте при проведении еврового с таким же временем и суммой в BYN")
    func previousLayoutDifferentHoldCurrencies() async throws {
        var (old, current) = try foreignSouth()
        var dollar = current.rows[2]
        dollar.amount = old.rows[2].amount
        dollar.originalAmount = Money(minorUnits: -1_100, currency: .usd)
        dollar.isPending = true
        old.rows.append(dollar)
        old.closingBalance = Money(minorUnits: 4_213, currency: .byn)
        current.rows[2].bookedAt.addTimeInterval(60)
        current.rows.append(dollar)
        current.closingBalance = Money(minorUnits: 4_225, currency: .byn)
        let db = try AppDatabase.inMemory()
        try await saveImport(firstImport(old), in: db)
        let (plan, history) = try await storedReplay(current, in: db)
        let usd = try #require(history.first { $0.originalAmount == dollar.originalAmount && $0.isPending })
        let eur = try #require(history.first { $0.originalAmount == old.rows[2].originalAmount && $0.isPending })
        let deferred = plan.newTransactions.isEmpty
        let expectedBalance: Int64 = deferred ? 4_213 : 4_225
        #expect(balance(after: plan, history: history) == expectedBalance)
        if deferred {
            #expect(plan.duplicates < 4)
            checkOldRows(plan, total: 4, direct: 2)
            #expect(plan.supersededHolds.isEmpty)
        } else {
            #expect(plan.duplicates == 3)
            #expect(plan.replacedHolds.map(\.id) == [eur.id] && plan.cancelledHolds.isEmpty)
            #expect(plan.newTransactions.map(\.amount) == [current.rows[2].amount])
            #expect(plan.newTransactions.map(\.originalAmount) == [eur.originalAmount])
            #expect(plan.newTransactions.map(\.bookedAt) == [current.rows[2].bookedAt])
            try await saveImport(plan, in: db)
        }

        let (again, saved) = try await storedReplay(current, in: db)
        let active = saved.filter { $0.isPending && $0.deletedAt == nil }
        let expectedHolds: Set<FinanceTransaction.ID> = deferred ? [usd.id, eur.id] : [usd.id]
        #expect(Set(active.map(\.id)) == expectedHolds)
        #expect(again.newTransactions.map(\.merchantRaw) == [])
        #expect(again.supersededHolds.isEmpty)
        checkOldRows(again, total: 4, direct: deferred ? 2 : 3)
        #expect(balance(after: again, history: saved) == expectedBalance)
    }

    @Test("Вставка между двумя старыми переносами сохраняет только новую покупку LUNA",
          arguments: [false, true], [1, 2])
    func previousLayoutBreaksWithPurchase(reverse: Bool, position: Int) async throws {
        var current = try parse(fixture(.bnb, .comma), bank: .bnb)
        var old = current
        old.rows[0].description = "NORTH"
        old.rows[1].description = "PART-NORTH EAST"
        old.rows[2].description = "PART-EAST SOUTH PART-SOUTH"
        let db = try AppDatabase.inMemory()
        try await saveImport(firstImport(old), in: db)
        let luna = purchase("LUNA", -100, at: current.rows[2].bookedAt.addingTimeInterval(-30))
        current.rows.insert(luna, at: position)
        current.closingBalance = Money(minorUnits: 11_132, currency: .byn)
        if reverse { current.rows.reverse() }

        let (plan, history) = try await storedReplay(current, in: db)
        #expect(plan.newTransactions.map(\.merchantRaw) == ["LUNA"])
        checkOldRows(plan, total: 3, direct: 0)
        #expect(balance(after: plan, history: history) == 11_132)
        if plan.hasChanges { try await saveImport(plan, in: db) }

        let (again, saved) = try await storedReplay(current, in: db)
        let purchases = saved.filter { $0.merchantRaw == "LUNA" && $0.deletedAt == nil }
        #expect(purchases.map(\.amount) == [luna.amount])
        #expect(purchases.map(\.bookedAt) == [luna.bookedAt])
        #expect(purchases.first?.importBatchID == plan.batchID)
        #expect(again.newTransactions.map(\.merchantRaw) == [])
        checkOldRows(again, total: 4, direct: 1)
        #expect(balance(after: again, history: saved) == 11_132)
    }

    @MainActor
    @Test("Беларусбанк разрешает исправить остаток при полном повторе, в том числе после удаления строки другой партии",
          arguments: [false, true])
    func previousLayoutOpeningAfterDeletion(withDeletion: Bool) async throws {
        let pdf = fixture(.belarusbank, .comma)
        let file = try parse(pdf, bank: .belarusbank)
        let bank = BankParsersBY.belarusbank
        var old = file
        old.openingBalance = nil
        old.closingBalance = nil
        let first = try firstImport(old, bank: bank)
        let db = try AppDatabase.inMemory()
        try await saveImport(first, in: db)

        let transactions = GRDBTransactionRepository(database: db)
        let accounts = GRDBAccountRepository(database: db)
        let model = ImportModel(
            registry: ParserRegistry(parsers: [BelarusbankParser()]), accounts: accounts, transactions: transactions,
            imports: GRDBImportRepository(database: db), categories: GRDBCategoryRepository(database: db),
            categorizer: RuleBasedTransactionCategorizer(repository: GRDBCategoryRuleRepository(database: db))
        )
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try pdf.data().write(to: url)
        func preview() async throws -> ImportPlan {
            await model.open(url)
            await model.setTarget(.existing(first.account.id))
            let plan = try #require(model.plan)
            try #require(plan.account.id == first.account.id && plan.duplicates == 3 && plan.newTransactions.isEmpty)
            return plan
        }

        if withDeletion {
            // Пока лишняя строка активна, исправление запрещено.
            let before = try await preview()
            try #require(before.onlyOpeningBalance && before.proposedOpeningBalance == file.openingBalance)
            var other = old
            other.rows = [purchase("LUNA", -100, at: file.rows[1].bookedAt.addingTimeInterval(60))]
            let (extra, _) = try await storedReplay(other, in: db, bank: bank)
            try #require(extra.batchID != first.batchID && extra.newTransactions.count == 1)
            try await saveImport(extra, in: db)
            let active = try await preview()
            #expect(!active.onlyOpeningBalance && active.proposedOpeningBalance == nil)

            try await transactions.delete(extra.newTransactions[0].id)
        }
        let query = TransactionQuery(accountID: first.account.id)
        let live = try await transactions.transactions(query)
        try #require(Set(live.map(\.id)) == Set(first.newTransactions.map(\.id)))
        let plan = try await preview()
        #expect(!model.canConfirm && !plan.hasChanges)
        #expect(balance(after: plan, history: live) == 1_232)
        #expect(plan.proposedOpeningBalance?.minorUnits == 10_000 && plan.onlyOpeningBalance)
        model.setOpeningBalanceFromStatement(true)
        let selected = try #require(model.plan)
        #expect(balance(after: selected, history: live) == 11_232)
        try #require(model.canConfirm && selected.transactionsToSave.isEmpty)
        await model.confirm()
        #expect(model.phase == .done(imported: 0))
        var balances = accounts.observeBalances().makeAsyncIterator()
        #expect(try await balances.next()?[first.account.id]?.minorUnits == 11_232)
        #expect(try await transactions.transactions(query) == live)
        let again = try await preview()
        #expect(!again.hasChanges && !again.onlyOpeningBalance)
    }
}

/// Переносы после проведения холдов, изменения реквизитов и ручного удаления.
extension StatementWrapTests {
    @Test("Пропуск валютной суммы действующего холда не приводит к повторному списанию",
          arguments: [false, true], [false, true])
    func previousLayoutMissingHoldAmount(reverse: Bool, omitBoth: Bool) async throws {
        var (old, current) = try foreignSouth()
        var dollar = current.rows[2]
        dollar.amount = old.rows[2].amount
        dollar.originalAmount = Money(minorUnits: -1_100, currency: .usd)
        dollar.isPending = true
        old.rows.append(dollar)
        old.closingBalance = Money(minorUnits: 4_213, currency: .byn)
        current.rows[2].bookedAt.addTimeInterval(60)
        if omitBoth { current.rows[2].originalAmount = nil }
        let posting = current.rows[2]
        current.rows.append(dollar)
        current.rows[3].originalAmount = nil
        current.closingBalance = Money(minorUnits: 4_225, currency: .byn)
        if reverse { current.rows.reverse() }

        let db = try AppDatabase.inMemory()
        try await saveImport(firstImport(old), in: db)
        let (plan, history) = try await storedReplay(current, in: db)
        let usd = try #require(history.first { $0.isPending && $0.originalAmount == dollar.originalAmount })
        let eur = try #require(history.first { $0.isPending && $0.originalAmount == old.rows[2].originalAmount })
        if plan.newTransactions.isEmpty {
            #expect(plan.supersededHolds.isEmpty && plan.duplicates < 4)
            checkOldRows(plan, total: 4, direct: 2)
            #expect(balance(after: plan, history: history) == 4_213)
            return
        }

        #expect(plan.replacedHolds.map(\.id) == [eur.id] && plan.cancelledHolds.isEmpty)
        #expect(plan.duplicates == 3 && plan.newHoldCount == 0)
        #expect(plan.newTransactions.map(\.amount) == [posting.amount])
        #expect(plan.newTransactions.map(\.bookedAt) == [posting.bookedAt])
        #expect(plan.newTransactions.map(\.merchantRaw) == [posting.description])
        #expect(balance(after: plan, history: history) == 4_225)
        try await saveImport(plan, in: db)
        let (again, saved) = try await storedReplay(current, in: db)
        #expect(saved.filter { $0.isPending && $0.deletedAt == nil }.map(\.id) == [usd.id])
        #expect(again.newTransactions.map(\.merchantRaw) == [] && again.supersededHolds.isEmpty)
        checkOldRows(again, total: 4, direct: 3)
        #expect(balance(after: again, history: saved) == 4_225)
    }

    /// Прежняя средняя строка приняла хвост первой и отдала собственный хвост последней.
    private func chainHistory(_ current: ParsedStatement) -> ParsedStatement {
        var old = current
        old.rows[0].description = "NORTH"
        old.rows[1].description = "PART-NORTH EAST"
        old.rows[2].description = "PART-EAST SOUTH PART-SOUTH"
        return old
    }

    /// В вариантах со вставками оставляем свободные секунды между соседними операциями.
    private func postedChain(
        reverse: Bool, layout: ChainLayout? = nil
    ) async throws -> (AppDatabase, ParsedStatement) {
        var current = try parse(fixture(.bnb, .comma), bank: .bnb)
        for index in current.rows.indices {
            current.rows[index].amount = Money(minorUnits: -100 * Int64(index + 1), currency: .byn)
        }
        current.closingBalance = Money(minorUnits: 9_400, currency: .byn)
        if layout == .firstGap || layout == .bothGaps || layout == .shiftedPostings {
            current.rows[0].bookedAt.addTimeInterval(-120)
        }
        var old = chainHistory(current)
        old.rows[0].isPending = true
        old.rows[1].isPending = true
        if layout == .shiftedPostings {
            current.rows[0].bookedAt.addTimeInterval(60)
            current.rows[1].bookedAt.addTimeInterval(60)
        }
        let chronological = current
        if reverse { current.rows.reverse() }
        let db = try AppDatabase.inMemory()
        try await saveImport(firstImport(old), in: db)
        let (plan, history) = try await storedReplay(current, in: db)
        let holds = Set(history.filter(\.isPending).map(\.id))
        try #require(holds.count == 2 && Set(plan.replacedHolds.map(\.id)) == holds)
        try #require(plan.newTransactions.map(\.amount.minorUnits).sorted() == [-200, -100])
        try await saveImport(plan, in: db)
        var query = TransactionQuery(accountID: plan.account.id)
        query.includeSupersededHolds = true
        let archived = try await GRDBTransactionRepository(database: db).transactions(query)
        let replaced = archived.filter { $0.deletedAt != nil && $0.supersededByBatchID == plan.batchID }
        try #require(Set(replaced.map(\.id)) == holds)
        return (db, chronological)
    }

    @Test("После проведения первых двух холдов повтор всей цепочки не добавляет последнюю покупку",
          arguments: [false, true])
    func previousLayoutTwoSettledHolds(reverse: Bool) async throws {
        let (db, posted) = try await postedChain(reverse: reverse)
        var current = posted
        if reverse { current.rows.reverse() }
        let (again, saved) = try await storedReplay(current, in: db)
        let live = saved.filter { $0.deletedAt == nil }
        try #require(live.map(\.amount.minorUnits).sorted() == [-300, -200, -100])
        #expect(again.newTransactions.map(\.merchantRaw) == [])
        #expect(again.duplicates == 3 && !again.hasChanges && again.statement.warnings.isEmpty)
        #expect(balance(after: again, history: saved) == 9_400)
    }

    enum PostingChange: CaseIterable {
        case space, missingMCC, spaceAndMissingMCC, missingAmountAndMCC
    }

    @Test("Изменение пробела или пропуск реквизитов проведения не возвращает соседнее зачисление",
          arguments: [false, true], PostingChange.allCases)
    func previousLayoutPostingDetails(reverse: Bool, change: PostingChange) async throws {
        let old: ParsedStatement
        var current: ParsedStatement
        if change == .missingAmountAndMCC {
            (old, current) = try foreignSouth()
        } else {
            var held = try oldBNBLayout()
            held.rows[2].isPending = true
            old = held
            current = try parse(fixture(.bnb, .comma), bank: .bnb)
        }
        let (db, payment) = try await postSouth(old, with: current)
        if change == .space || change == .spaceAndMissingMCC {
            current.rows[2].description = "SOUTH PART- SOUTH"
            current.rows[2].pageDetail = current.rows[2].description
        }
        if change != .space { current.rows[2].mcc = nil }
        if change == .missingAmountAndMCC { current.rows[2].originalAmount = nil }
        let key = ImportDeduplicator.fingerprint(for: current.rows[2], accountID: payment.accountID, occurrence: 0)
        try #require(key == payment.fingerprint)
        if reverse { current.rows.reverse() }

        let (plan, history) = try await storedReplay(current, in: db)
        #expect(plan.newTransactions.map(\.merchantRaw) == [])
        #expect(plan.supersededHolds.isEmpty)
        checkOldRows(plan, total: 3, direct: change == .space ? 3 : 2)
        #expect(balance(after: plan, history: history) == (change == .missingAmountAndMCC ? 7_735 : 11_232))
    }

    @Test("После ручного удаления номер покупки с MCC 5411 не скроет покупку с MCC 5912",
          arguments: [false, true])
    func previousLayoutDeletedMCC(reverse: Bool) async throws {
        let old = try oldBNBLayout()
        let first = try firstImport(old)
        let db = try AppDatabase.inMemory()
        try await saveImport(first, in: db)
        let south = first.newTransactions[2]
        try #require(south.mcc == 5411)
        try await GRDBTransactionRepository(database: db).delete(south.id)

        var current = try parse(fixture(.bnb, .comma), bank: .bnb)
        var extra = current.rows[2]
        extra.description = south.merchantRaw
        extra.pageDetail = extra.description
        extra.mcc = 5912
        current.rows.append(extra)
        current.closingBalance = Money(minorUnits: 11_231, currency: .byn)
        if reverse { current.rows.reverse() }

        let (plan, history) = try await storedReplay(current, in: db)
        try #require(history.contains {
            $0.id == south.id && $0.deletedAt != nil && $0.supersededByBatchID == nil && $0.fingerprint == south.fingerprint
        })
        if plan.newTransactions.isEmpty {
            #expect(plan.duplicates < 4)
            checkOldRows(plan, total: 4, direct: 1)
            #expect(balance(after: plan, history: history) == 11_233)
            return
        }

        #expect(plan.duplicates == 3)
        #expect(plan.newTransactions.map(\.mcc) == [5912])
        #expect(plan.newTransactions.map(\.merchantRaw) == [extra.description])
        #expect(plan.newTransactions.first?.fingerprint != south.fingerprint)
        try await saveImport(plan, in: db)
        let (again, saved) = try await storedReplay(current, in: db)
        let purchases = saved.filter { $0.deletedAt == nil && $0.bookedAt == extra.bookedAt }
        #expect(purchases.map(\.mcc) == [5912])
        #expect(purchases.map(\.amount) == [extra.amount])
        #expect(saved.contains { $0.id == south.id && $0.deletedAt != nil })
        #expect(again.newTransactions.map(\.mcc) == [] && !again.hasChanges)
        checkOldRows(again, total: 4, direct: 2)
        // Выписка учитывает обе покупки, в приложении первая удалена вручную.
        #expect(balance(after: again, history: saved) == 11_232)
    }

    @Test("Две суммы одной валютной покупки подтверждают одно продолжение цепочки",
          arguments: [false, true], [false, true])
    func previousLayoutCurrencyContinuation(reverse: Bool, settleNorth: Bool) async throws {
        var current = try parse(fixture(.bnb, .comma), bank: .bnb)
        current.rows[2].amount = Money(minorUnits: -700, currency: .byn)
        current.rows[2].originalAmount = Money(minorUnits: -200, currency: .eur)
        current.closingBalance = Money(minorUnits: 10_533, currency: .byn)
        var old = chainHistory(current)
        if settleNorth {
            old.rows[0].isPending = true
            old.rows[0].amount = Money(minorUnits: -3_510, currency: .byn)
            old.rows[0].originalAmount = Money(minorUnits: -1_000, currency: .eur)
            old.closingBalance = Money(minorUnits: 7_024, currency: .byn)
            current.rows[0].amount = Money(minorUnits: -3_498, currency: .byn)
            current.rows[0].originalAmount = old.rows[0].originalAmount
            current.closingBalance = Money(minorUnits: 7_036, currency: .byn)
        }
        if reverse { current.rows.reverse() }
        let first = try firstImport(old)
        let db = try AppDatabase.inMemory()
        try await saveImport(first, in: db)
        let (plan, history) = try await storedReplay(current, in: db)
        #expect(plan.duplicates == (settleNorth ? 2 : 3))
        #expect(plan.statement.warnings.map(\.reason) == [])
        #expect(plan.replacedHolds.map(\.id) == first.newTransactions.filter(\.isPending).map(\.id))
        #expect(plan.cancelledHolds.isEmpty)
        #expect(plan.newTransactions.map(\.amount.minorUnits) == (settleNorth ? [-3_498] : []))
        let expected: Int64 = settleNorth ? 7_036 : 10_533
        #expect(balance(after: plan, history: history) == expected)
        if plan.hasChanges { try await saveImport(plan, in: db) }

        let (again, saved) = try await storedReplay(current, in: db)
        #expect(again.duplicates == 3 && !again.hasChanges && again.statement.warnings.isEmpty)
        #expect(balance(after: again, history: saved) == expected)
    }

    enum ChainLayout: CaseIterable {
        case firstBoundary, lastBoundary, bothBoundaries
        case firstGap, lastGap, bothGaps, shiftedPostings
    }

    @Test("Повтор проведённой цепочки учитывает обе границы листов и покупки между ними",
          arguments: [false, true], ChainLayout.allCases)
    func previousLayoutChainBoundaries(reverse: Bool, layout: ChainLayout) async throws {
        let (db, posted) = try await postedChain(reverse: reverse, layout: layout)
        var file = posted
        let old = chainHistory(posted)
        var added: [ParsedRow] = []
        switch layout {
        case .firstBoundary, .lastBoundary, .bothBoundaries:
            // Если виден только один стык, второй хвост остаётся на собственной строке.
            if layout != .lastBoundary {
                file.rows[0].previousPageDescription = old.rows[0].description
                file.rows[0].previousPageBreaks = [2]
                file.rows[1].previousPageDescription = "PART-NORTH EAST PART-EAST"
                file.rows[1].previousPageBreaks = [2]
            }
            if layout != .firstBoundary {
                file.rows[1].previousPageDescription = layout == .bothBoundaries ? old.rows[1].description : "EAST"
                file.rows[1].previousPageBreaks.append(3)
                file.rows[2].previousPageDescription = old.rows[2].description
                file.rows[2].previousPageBreaks = [3]
            }
        case .firstGap, .lastGap, .bothGaps, .shiftedPostings:
            if layout != .firstGap {
                let row = purchase("SOL", -150, at: posted.rows[2].bookedAt.addingTimeInterval(-30))
                file.rows.insert(row, at: 2)
                added.append(row)
            }
            if layout != .lastGap {
                let row = purchase("LUNA", -100, at: posted.rows[1].bookedAt.addingTimeInterval(-30))
                file.rows.insert(row, at: 1)
                added.append(row)
            }
        }
        let expected = added.reduce(Int64(9_400)) { $0 + $1.amount.minorUnits }
        file.closingBalance = Money(minorUnits: expected, currency: .byn)
        if reverse { file.rows.reverse() }
        let (plan, history) = try await storedReplay(file, in: db)
        #expect(plan.newTransactions.map(\.merchantRaw).sorted() == added.map(\.description).sorted())
        if layout == .firstBoundary || layout == .lastBoundary {
            // Один видимый стык не описывает всю прежнюю цепочку. Допустима явная отсрочка SOUTH.
            checkOldRows(plan, total: 3, direct: 2)
        } else {
            #expect(plan.duplicates == 3 && plan.statement.warnings.isEmpty)
        }
        #expect(balance(after: plan, history: history) == expected)
        guard !added.isEmpty else { return }
        if plan.hasChanges { try await saveImport(plan, in: db) }
        let (again, saved) = try await storedReplay(file, in: db)
        for row in added {
            let matches = saved.filter { $0.deletedAt == nil && $0.bookedAt == row.bookedAt }
            #expect(matches.map(\.merchantRaw) == [row.description])
            #expect(matches.map(\.amount) == [row.amount])
        }
        #expect(again.duplicates == file.rows.count && !again.hasChanges)
        #expect(balance(after: again, history: saved) == expected)
    }

    @Test("Прямое совпадение другой партии не подменяет проведение и не скрывает новую покупку",
          arguments: [false, true], [false, true])
    func previousLayoutIndependentMatch(reverse: Bool, changeDetails: Bool) async throws {
        var old = try oldBNBLayout()
        old.rows[2].isPending = true
        var file = try parse(fixture(.bnb, .comma), bank: .bnb)
        let (db, payment) = try await postSouth(old, with: file)

        // Одноимённая покупка за минуту до проведения уже сохранена отдельно.
        var other = file.rows[2]
        other.bookedAt.addTimeInterval(-60)
        let single = ParsedStatement(accountHint: file.accountHint, rows: [other])
        let (separate, _) = try await storedReplay(single, in: db)
        try #require(separate.newTransactions.count == 1 && separate.batchID != payment.importBatchID)
        try await saveImport(separate, in: db)

        let luna = purchase("LUNA", -100, at: payment.bookedAt.addingTimeInterval(-30))
        if changeDetails {
            file.rows[2].description = "SOUTH PART- SOUTH"
            file.rows[2].pageDetail = file.rows[2].description
            file.rows[2].mcc = nil
        }
        file.rows.insert(contentsOf: [other, luna], at: 2)
        file.closingBalance = Money(minorUnits: 11_131, currency: .byn)
        if reverse { file.rows.reverse() }
        let (plan, history) = try await storedReplay(file, in: db)
        #expect(plan.newTransactions.map(\.merchantRaw) == ["LUNA"])
        checkOldRows(plan, total: 4, direct: 3)
        #expect(balance(after: plan, history: history) == 11_131)
        if plan.hasChanges { try await saveImport(plan, in: db) }
        let (again, saved) = try await storedReplay(file, in: db)
        let live = saved.filter { $0.deletedAt == nil }
        let south = live.filter { $0.merchantRaw == other.description }
        let originalIDs: Set<FinanceTransaction.ID> = [payment.id, separate.newTransactions[0].id]
        #expect(Set(south.map(\.id)) == originalIDs)
        #expect(live.filter { $0.merchantRaw == "LUNA" }.map(\.amount) == [luna.amount])
        #expect(again.newTransactions.map(\.merchantRaw) == [] && !again.hasChanges)
        checkOldRows(again, total: 5, direct: 4)
        #expect(balance(after: again, history: saved) == 11_131)
    }

    @Test("В конце цепочки сумма в евро указана только с одной стороны или пропущена с обеих",
          arguments: [false, true], [CurrencyOmission.old, .current, .both])
    func previousLayoutSingleCurrencyKey(reverse: Bool, omission: CurrencyOmission) throws {
        var current = try parse(fixture(.bnb, .comma), bank: .bnb)
        current.rows[2].amount = Money(minorUnits: -700, currency: .byn)
        current.closingBalance = Money(minorUnits: 10_533, currency: .byn)
        var old = chainHistory(current)
        let foreign = Money(minorUnits: -200, currency: .eur)
        if omission == .old { current.rows[2].originalAmount = foreign }
        if omission == .current { old.rows[2].originalAmount = foreign }
        let first = try firstImport(old)
        if reverse { current.rows.reverse() }
        let plan = replay(current, on: first.account, history: first.newTransactions)
        #expect(plan.duplicates == 3 && !plan.hasChanges)
        #expect(plan.statement.warnings.map(\.reason) == [])
        #expect(balance(after: plan, history: first.newTransactions) == 10_533)
    }

    enum CurrencyOmission { case old, current, both }
}

/// Старый парсер мог прочитать меньше реквизитов, чем новый, и наоборот.
extension StatementWrapTests {
    @Test("Перенос перед прочерком БНБ сохраняет тип операции только там, где он входил в старое описание",
          arguments: [false, true], [false, true])
    func previousLayoutDashDetail(reverse: Bool, purchaseType: Bool) throws {
        try checkBNBDetail(reverse: reverse, purchaseType: purchaseType, blank: false)
    }

    @Test("Пустая колонка описания БНБ тоже могла принять окончание чужой покупки",
          arguments: [false, true], [false, true])
    func previousLayoutBlankDetail(reverse: Bool, purchaseType: Bool) throws {
        try checkBNBDetail(reverse: reverse, purchaseType: purchaseType, blank: true)
    }

    private func checkBNBDetail(reverse: Bool, purchaseType: Bool, blank: Bool) throws {
        var pdf = BNBBankParserTests.statement()
        if blank { pdf.pages[2].removeAll { $0.x == 263 && $0.text == "-" } }
        if purchaseType {
            let item = try #require(pdf.pages[2].firstIndex { $0.text == "Комиссионное" })
            let next = try #require(pdf.pages[2].firstIndex { $0.text == "вознаграждение" })
            pdf.pages[2][item].text = "Безналичная"
            pdf.pages[2][next].text = "оплата"
            pdf.pages[2].removeAll { $0.text == "(money-back)" }
        }
        var current = try BNBBankParserTests.parse(pdf)
        // Последнюю покупку оставляем внизу листа, а её вторую строку печатаем над первой датой.
        pdf.pages[1].removeAll { $0.text == "TESTFARM" }
        for i in pdf.pages[1].indices where (229...239).contains(pdf.pages[1][i].y) {
            pdf.pages[1][i].y += 540
        }
        for i in pdf.pages[2].indices where (90...800).contains(pdf.pages[2][i].y) {
            pdf.pages[2][i].y += 30
        }
        pdf.text("TESTFARM", x: 263, y: 90)
        var old = try BNBBankParserTests.parse(pdf)
        try #require(old.rows.count == 5 && current.rows.count == 5)
        for i in [2, 3] { old.rows[i].description = try #require(old.rows[i].previousPageDescription) }
        let type = "Комиссионное вознаграждение (money-back)"
        try #require(old.rows[2].description == "APTEKA" && current.rows[2].description == "APTEKA TESTFARM")
        let fragment = blank ? "TESTFARM" : "TESTFARM -"
        try #require(old.rows[3].description == (purchaseType ? fragment : type + " " + fragment))
        try #require(current.rows[3].description == (purchaseType ? "Безналичная оплата" : type))
        let first = try firstImport(old)
        if reverse { current.rows.reverse() }
        let plan = replay(current, on: first.account, history: first.newTransactions)
        #expect(plan.newTransactions.map(\.merchantRaw) == [])
        if blank && purchaseType {
            // От собственной детали и типа в старой подписи не осталось ни слова.
            #expect(!plan.hasChanges)
            checkOldRows(plan, total: 5, direct: 3)
        } else {
            #expect(plan.duplicates == 5 && !plan.hasChanges)
            #expect(plan.statement.warnings == current.warnings)
        }
        #expect(balance(after: plan, history: first.newTransactions) == 3_587)
    }

    @Test("При переоценке без исходной суммы с одной стороны спорная пара ждёт сверки",
          arguments: [false, true], [CurrencyOmission.old, .current])
    func previousLayoutMissingPriorCurrency(reverse: Bool, omission: CurrencyOmission) throws {
        var (old, current) = try foreignSouth()
        if omission == .old { old.rows[2].originalAmount = nil }
        if omission == .current { current.rows[2].originalAmount = nil }
        let first = try firstImport(old)
        if reverse { current.rows.reverse() }
        let plan = replay(current, on: first.account, history: first.newTransactions)
        #expect(plan.newTransactions.map(\.merchantRaw) == [])
        #expect(plan.supersededHolds.isEmpty && plan.duplicates < 3)
        checkOldRows(plan, total: 3, direct: 1)
        #expect(balance(after: plan, history: first.newTransactions) == 7_723)
    }

    @Test("MCC, впервые напечатанный после проведения, не возвращает соседнее зачисление",
          arguments: [false, true], [false, true])
    func previousLayoutPostedGainsMCC(reverse: Bool, intervening: Bool) async throws {
        var old = try oldBNBLayout()
        old.rows[2].isPending = true
        old.rows[2].mcc = nil
        var current = try parse(fixture(.bnb, .comma), bank: .bnb)
        current.rows[2].mcc = nil
        let (db, payment) = try await postSouth(old, with: current)
        current.rows[2].mcc = 5411
        if intervening {
            let other = purchase("LUNA", -100, at: payment.bookedAt.addingTimeInterval(-30))
            current.rows.insert(other, at: 2)
            current.closingBalance = Money(minorUnits: 11_132, currency: .byn)
        }
        if reverse { current.rows.reverse() }
        let (plan, history) = try await storedReplay(current, in: db)
        #expect(plan.newTransactions.map(\.merchantRaw) == (intervening ? ["LUNA"] : []))
        checkOldRows(plan, total: 3, direct: 2)
        #expect(balance(after: plan, history: history) == (intervening ? 11_132 : 11_232))
        if plan.hasChanges { try await saveImport(plan, in: db) }
        let (again, saved) = try await storedReplay(current, in: db)
        #expect(saved.contains { $0.id == payment.id && $0.deletedAt == nil && $0.mcc == nil })
        #expect(again.newTransactions.map(\.merchantRaw) == [] && !again.hasChanges)
        checkOldRows(again, total: current.rows.count, direct: current.rows.count - 1)
    }

    private func postedDollar() throws -> (old: ParsedStatement, current: ParsedStatement) {
        var (old, current) = try foreignSouth()
        var dollar = current.rows[2]
        dollar.amount = old.rows[2].amount
        dollar.originalAmount = Money(minorUnits: -1_100, currency: .usd)
        dollar.isPending = true
        old.rows.append(dollar)
        old.closingBalance = Money(minorUnits: 4_213, currency: .byn)
        current.rows[2].bookedAt.addTimeInterval(60)
        current.rows[2].originalAmount = dollar.originalAmount
        current.rows.append(dollar)
        current.rows[3].originalAmount = old.rows[2].originalAmount
        current.closingBalance = Money(minorUnits: 4_225, currency: .byn)
        return (old, current)
    }

    @Test("При проведении долларовой покупки евровый холд сохраняет свою заметку",
          arguments: [false, true], [false, true])
    func previousLayoutMirroredHolds(reverse: Bool, omitPending: Bool) async throws {
        let (old, posted) = try postedDollar()
        var current = posted
        if omitPending { current.rows[3].originalAmount = nil }
        if reverse { current.rows.reverse() }

        var first = try firstImport(old)
        first.newTransactions[2].note = "Бронь в евро"
        first.newTransactions[3].note = "Бронь в долларах"
        let eur = first.newTransactions[2]
        let usd = first.newTransactions[3]
        let db = try AppDatabase.inMemory()
        try await saveImport(first, in: db)
        let (plan, history) = try await storedReplay(current, in: db)
        if plan.newTransactions.isEmpty {
            #expect(omitPending && plan.duplicates < 4 && plan.supersededHolds.isEmpty)
            checkOldRows(plan, total: 4, direct: 1)
            #expect(balance(after: plan, history: history) == 4_213)
            return
        }
        #expect(plan.replacedHolds.map(\.id) == [usd.id] && plan.cancelledHolds.isEmpty)
        #expect(plan.newTransactions.map(\.note) == [usd.note])
        #expect(plan.newTransactions.map(\.originalAmount) == [usd.originalAmount])
        #expect(balance(after: plan, history: history) == 4_225)
        try await saveImport(plan, in: db)
        let (again, saved) = try await storedReplay(current, in: db)
        let pending = saved.filter { $0.isPending && $0.deletedAt == nil }
        #expect(pending.map(\.id) == [eur.id] && pending.first?.note == eur.note)
        #expect(again.newTransactions.map(\.merchantRaw) == [] && !again.hasChanges)
        checkOldRows(again, total: 4, direct: 2)
        #expect(balance(after: again, history: saved) == 4_225)
    }

    @Test("Смена курса у первой строки переноса не скрывает вставленную покупку в обоих порядках импорта",
          arguments: [false, true], [false, true])
    func previousLayoutMissingFirstAmount(reverse: Bool, olderPosting: Bool) async throws {
        var old = try oldBNBLayout()
        var file = try parse(fixture(.bnb, .comma), bank: .bnb)
        old.rows[1].amount = Money(minorUnits: -3_510, currency: .byn)
        old.rows[1].originalAmount = nil
        old.rows[1].isPending = !olderPosting
        old.closingBalance = Money(minorUnits: 6_488, currency: .byn)
        file.rows[1].amount = Money(minorUnits: -3_498, currency: .byn)
        file.rows[1].originalAmount = Money(minorUnits: -1_000, currency: .eur)
        file.rows[1].isPending = olderPosting
        if olderPosting { old.rows[1].bookedAt.addTimeInterval(60) }
        else { file.rows[1].bookedAt.addTimeInterval(60) }
        let luna = purchase("LUNA", -100, at: file.rows[1].bookedAt.addingTimeInterval(30))
        file.rows.insert(luna, at: 2)
        file.closingBalance = Money(minorUnits: 6_400, currency: .byn)
        if reverse { file.rows.reverse() }

        let db = try AppDatabase.inMemory()
        try await saveImport(firstImport(old), in: db)
        let (plan, history) = try await storedReplay(file, in: db)
        #expect(plan.newTransactions.map(\.merchantRaw) == ["LUNA"] && plan.supersededHolds.isEmpty)
        #expect(plan.duplicates < 3)
        checkOldRows(plan, total: 3, direct: 1)
        #expect(balance(after: plan, history: history) == 6_388)
        if plan.hasChanges { try await saveImport(plan, in: db) }
        let (again, saved) = try await storedReplay(file, in: db)
        #expect(!again.hasChanges && again.newTransactions.isEmpty)
        checkOldRows(again, total: 4, direct: 2)
        #expect(balance(after: again, history: saved) == 6_388)
    }

    @Test("Выписка по-прежнему показывает холд, одноимённая покупка с другой суммой самостоятельна",
          arguments: [false, true], [CurrencyOmission.old, .current])
    func previousLayoutIndependentCurrency(reverse: Bool, omission: CurrencyOmission) async throws {
        var (old, file) = try foreignSouth()
        if omission == .old { old.rows[2].originalAmount = nil }
        if omission == .current { file.rows[2].originalAmount = nil }
        var pending = file.rows[2]
        pending.isPending = true
        pending.amount = old.rows[2].amount
        pending.originalAmount = old.rows[2].originalAmount
        file.rows[2].bookedAt.addTimeInterval(60)
        let other = file.rows[2]
        file.rows.append(pending)
        file.closingBalance = Money(minorUnits: 4_225, currency: .byn)
        if reverse { file.rows.reverse() }

        var first = try firstImport(old)
        first.newTransactions[2].note = "Бронь"
        let hold = first.newTransactions[2]
        let db = try AppDatabase.inMemory()
        try await saveImport(first, in: db)
        let (plan, history) = try await storedReplay(file, in: db)
        #expect(plan.duplicates == 3 && plan.supersededHolds.isEmpty && plan.statement.warnings.isEmpty)
        #expect(plan.newTransactions.map(\.bookedAt) == [other.bookedAt])
        #expect(plan.newTransactions.map(\.amount) == [other.amount])
        #expect(plan.newTransactions.map(\.originalAmount) == [other.originalAmount])
        #expect(plan.newTransactions.map(\.note) == [""])
        #expect(balance(after: plan, history: history) == 4_225)
        if plan.hasChanges { try await saveImport(plan, in: db) }
        let (again, saved) = try await storedReplay(file, in: db)
        #expect(saved.filter { !$0.note.isEmpty && $0.deletedAt == nil }.map(\.id) == [hold.id])
        #expect(again.duplicates == 4 && !again.hasChanges)
    }

    enum HoldOmission: CaseIterable { case pendingCode, savedDollar, savedEuro, onlySavedDollar }

    @Test("Спор двух холдов с неполными реквизитами не затрагивает покупку с другим MCC",
          arguments: [false, true], HoldOmission.allCases)
    func previousLayoutCompetingCurrency(reverse: Bool, omission: HoldOmission) async throws {
        var (old, file) = try postedDollar()
        if omission != .onlySavedDollar { file.rows[3].originalAmount = nil }
        switch omission {
        case .pendingCode: file.rows[3].mcc = nil
        case .savedDollar, .onlySavedDollar: old.rows[3].originalAmount = nil
        case .savedEuro: old.rows[2].originalAmount = nil
        }
        var extra = file.rows[2]
        extra.mcc = 5912
        extra.bookedAt.addTimeInterval(-30)
        file.rows.insert(extra, at: 2)
        file.closingBalance = Money(minorUnits: 727, currency: .byn)
        if reverse { file.rows.reverse() }

        let first = try firstImport(old)
        let db = try AppDatabase.inMemory()
        try await saveImport(first, in: db)
        let (plan, history) = try await storedReplay(file, in: db)
        let separate = plan.newTransactions.filter { $0.mcc == 5912 }
        #expect(separate.map(\.bookedAt) == [extra.bookedAt] && separate.map(\.amount) == [extra.amount])
        if plan.replacedHolds.isEmpty {
            #expect(plan.newTransactions.count == 1 && plan.duplicates < 4 && plan.supersededHolds.isEmpty)
            checkOldRows(plan, total: 4, direct: 2)
            #expect(balance(after: plan, history: history) == 715)
        } else {
            #expect(old.rows[3].originalAmount != nil)
            #expect(plan.replacedHolds.map(\.id) == [first.newTransactions[3].id])
            #expect(plan.newTransactions.count == 2 && plan.cancelledHolds.isEmpty)
            #expect(balance(after: plan, history: history) == 727)
        }
        if plan.hasChanges { try await saveImport(plan, in: db) }
        let (again, saved) = try await storedReplay(file, in: db)
        #expect(saved.filter { $0.mcc == 5912 && $0.deletedAt == nil }.map(\.id) == separate.map(\.id))
        #expect(!again.hasChanges && again.newTransactions.isEmpty)
        checkOldRows(again, total: 5, direct: 3)
    }

    @Test("Подтверждённое проведение архивного холда не мешает отдельной покупке в том же магазине",
          arguments: [false, true], [false, true])
    func previousLayoutIndependentAfterPosting(reverse: Bool, before: Bool) async throws {
        let (old, posted) = try foreignSouth()
        let (db, payment) = try await postSouth(old, with: posted)
        var file = posted
        let date = payment.bookedAt.addingTimeInterval(before ? -60 : 60)
        let extra = purchase(payment.merchantRaw, -500, at: date, mcc: payment.mcc)
        file.rows.insert(extra, at: before ? 2 : 3)
        file.closingBalance = Money(minorUnits: 7_235, currency: .byn)
        if reverse { file.rows.reverse() }
        let (plan, history) = try await storedReplay(file, in: db)
        #expect(plan.duplicates == 3 && plan.supersededHolds.isEmpty && plan.statement.warnings.isEmpty)
        #expect(plan.newTransactions.map(\.bookedAt) == [extra.bookedAt])
        #expect(plan.newTransactions.map(\.amount) == [extra.amount])
        #expect(balance(after: plan, history: history) == 7_235)
        if plan.hasChanges { try await saveImport(plan, in: db) }
        let (again, saved) = try await storedReplay(file, in: db)
        #expect(saved.contains { $0.id == payment.id && $0.deletedAt == nil })
        #expect(again.duplicates == 4 && !again.hasChanges)
        #expect(balance(after: again, history: saved) == 7_235)
    }
}

/// Границы, на которых у следующей строки нет места операции или уже есть прямое проведение.
extension StatementWrapTests {
    private func salaryFiles(wholePlace: Bool = false) throws -> (old: ParsedStatement, current: ParsedStatement) {
        var rows = Array(BelarusbankParserTests.rows.prefix(2))
        if wholePlace { rows[0].place = ["MINSK"] }
        let current = try BelarusbankParserTests.parse(
            BelarusbankParserTests.statement(rows: rows, closing: "1 995.01")
        )
        var pdf = BelarusbankParserTests.statement(rows: rows, pageBreakAfter: 0, closing: "1 995.01")
        // Раньше текст перед первой датой попадал в пустую колонку «Место» у зарплаты.
        pdf.pages[0].removeAll { $0.text == "MINSK" }
        for i in pdf.pages[0].indices where pdf.pages[0][i].y >= 354 { pdf.pages[0][i].y += 420 }
        for i in pdf.pages[1].indices where pdf.pages[1][i].y >= 94 { pdf.pages[1][i].y += 30 }
        pdf.text("MINSK", x: 300, y: 94)
        var old = try BelarusbankParserTests.parse(pdf)
        try #require(old.rows.count == 2 && current.rows.count == 2)
        for i in old.rows.indices { old.rows[i].description = try #require(old.rows[i].previousPageDescription) }
        let erip = wholePlace ? "Оплата товаров и услуг" : "Оплата товаров и услуг ERIP/ BLR"
        let salary = "Зачисление зарплаты Тестовая организация"
        try #require(old.rows.map(\.description) == [erip, salary + " MINSK"])
        try #require(current.rows.map(\.description) == [erip + " MINSK", salary])
        try #require(current.rows[1].pageDetail == "" && current.warnings.isEmpty)
        return (old, current)
    }

    @Test("Пустое «Место» у зарплаты Беларусбанка принимает старый перенос, новая покупка остаётся",
          arguments: [false, true], [false, true])
    func previousLayoutEmptyPlace(reverse: Bool, intervening: Bool) async throws {
        try await checkSalary(reverse: reverse, intervening: intervening, wholePlace: false)
    }

    @Test("Перенос всего «Места» при пустой следующей ячейке требует сверки обеих строк",
          arguments: [false, true], [false, true])
    func previousLayoutWholePlace(reverse: Bool, intervening: Bool) async throws {
        try await checkSalary(reverse: reverse, intervening: intervening, wholePlace: true)
    }

    private func checkSalary(reverse: Bool, intervening: Bool, wholePlace: Bool) async throws {
        let bank = BankParsersBY.belarusbank
        let (old, current) = try salaryFiles(wholePlace: wholePlace)
        var file = current
        let db = try AppDatabase.inMemory()
        try await saveImport(firstImport(old, bank: bank), in: db)
        let expected: Int64 = intervening ? 199_401 : 199_501
        if intervening {
            let time = file.rows[0].bookedAt.addingTimeInterval(86_400)
            file.rows.insert(purchase("Оплата LUNA", -100, at: time, mcc: 5912), at: 1)
            file.closingBalance = Money(minorUnits: expected, currency: .byn)
        }
        if reverse { file.rows.reverse() }
        let (plan, history) = try await storedReplay(file, in: db, bank: bank)
        #expect(plan.newTransactions.map(\.merchantRaw) == (intervening ? ["Оплата LUNA"] : []))
        if wholePlace {
            #expect(plan.duplicates < 2)
            checkOldRows(plan, total: 2, direct: 0)
        } else {
            #expect(plan.duplicates == 2 && plan.statement.warnings.isEmpty)
        }
        #expect(balance(after: plan, history: history) == expected)
        if plan.hasChanges { try await saveImport(plan, in: db) }
        let (again, saved) = try await storedReplay(file, in: db, bank: bank)
        let salaries = saved.filter { $0.amount.minorUnits > 0 }
        #expect(salaries.map(\.id) == history.filter { $0.amount.minorUnits > 0 }.map(\.id))
        #expect(!again.hasChanges && again.newTransactions.isEmpty)
        checkOldRows(again, total: file.rows.count, direct: intervening ? 1 : 0)
        #expect(balance(after: again, history: saved) == expected)
    }

    @Test("Прямое совпадение без второго старого названия не скрывает новую строку Беларусбанка",
          arguments: [false, true], [0, 1])
    func previousLayoutPlaceDirect(reverse: Bool, direct: Int) throws {
        let bank = BankParsersBY.belarusbank
        var (old, file) = try salaryFiles()
        old.rows[direct] = file.rows[direct]
        let first = try firstImport(old, bank: bank)
        let extra = file.rows[1 - direct]
        if reverse { file.rows.reverse() }
        let plan = replay(file, on: first.account, history: first.newTransactions, bank: bank)
        #expect(plan.duplicates == 1 && plan.statement.warnings.isEmpty)
        #expect(plan.newTransactions.map(\.merchantRaw) == [extra.description])
        #expect(balance(after: plan, history: first.newTransactions) == 199_501 + extra.amount.minorUnits)
        let again = replay(file, on: first.account, history: first.newTransactions + plan.newTransactions, bank: bank)
        #expect(again.duplicates == 2 && !again.hasChanges)
    }

    /// Старый стык между двумя покупками БНБ. При зеркальном порядке холд стоит слева.
    private func cafeFiles(
        holdIndex: Int
    ) throws -> (old: ParsedStatement, current: ParsedStatement, next: ParsedStatement) {
        let zone = try #require(TimeZone(identifier: "Europe/Minsk"))
        let date = DateComponents(timeZone: zone, year: 2026, month: 10, day: 29)
        let start = try #require(Calendar(identifier: .gregorian).date(from: date))
        let first = start.addingTimeInterval(holdIndex == 1 ? 12 * 3_600 : 45 * 3_600)
        let last = start.addingTimeInterval(46 * 3_600)
        let hint = AccountHint(maskedNumber: "1234", currency: .byn)
        let current = ParsedStatement(
            accountHint: hint, period: DateInterval(start: start, duration: 2 * 86_400 - 1),
            openingBalance: Money(minorUnits: 10_000, currency: .byn),
            closingBalance: Money(minorUnits: 8_800, currency: .byn),
            rows: [purchase("CAFE CENTRAL", -500, at: first, mcc: 5411), purchase("MARKET", -700, at: last, mcc: 5411)]
        )
        var old = current
        old.rows = [purchase("CAFE", -500, at: first, mcc: 5411), purchase("CENTRAL MARKET", -700, at: last, mcc: 5411)]
        old.rows[holdIndex].isPending = true
        var hold = old.rows[holdIndex]
        hold.bookedAt = start.addingTimeInterval(57 * 3_600)
        let next = ParsedStatement(
            accountHint: hint, period: DateInterval(start: start.addingTimeInterval(2 * 86_400), duration: 86_399),
            openingBalance: current.closingBalance,
            closingBalance: Money(minorUnits: 8_800 + hold.amount.minorUnits, currency: .byn),
            rows: [hold]
        )
        return (old, current, next)
    }

    @Test("Холд следующего дня не оспаривает прямое проведение архивного холда на старом стыке",
          arguments: [false, true], [0, 1])
    func previousLayoutPostedOutsideHold(reverse: Bool, holdIndex: Int) async throws {
        try await checkPostedCafe(reverse: reverse, holdIndex: holdIndex, visible: false)
    }

    @Test("Отдельный холд с прямым ключом в том же файле не отменяет проверку архивного проведения",
          arguments: [false, true], [0, 1])
    func previousLayoutDirectAlongsideHold(reverse: Bool, holdIndex: Int) async throws {
        try await checkPostedCafe(reverse: reverse, holdIndex: holdIndex, visible: true)
    }

    private func checkPostedCafe(reverse: Bool, holdIndex: Int, visible: Bool) async throws {
        let (old, current, next) = try cafeFiles(holdIndex: holdIndex)
        let db = try AppDatabase.inMemory()
        let first = try firstImport(old)
        let archived = first.newTransactions[holdIndex]
        try await saveImport(first, in: db)
        let (posting, _) = try await storedReplay(current, in: db)
        try #require(posting.replacedHolds.map(\.id) == [archived.id] && posting.duplicates == 1)
        try #require(posting.newTransactions.map(\.merchantRaw) == [current.rows[holdIndex].description])
        try await saveImport(posting, in: db)
        let (control, _) = try await storedReplay(current, in: db)
        try #require(control.duplicates == 2 && !control.hasChanges)

        var file = current
        var separate = next
        if visible {
            // В короткой выписке банк одновременно показал проведение и новый
            // холд с той же суммой, секундой и описанием. Сохраняем оба ключа.
            let paid = current.rows[holdIndex]
            var pending = paid
            pending.isPending = true
            separate = ParsedStatement(accountHint: current.accountHint, rows: [paid, pending])
            file.rows.insert(pending, at: 1)
            file.closingBalance = next.closingBalance
        }
        var (later, _) = try await storedReplay(separate, in: db)
        try #require(later.newTransactions.count == 1 && later.newTransactions[0].isPending)
        later.newTransactions[0].note = "Самостоятельная бронь"
        let live = later.newTransactions[0]
        try #require(current.period?.contains(live.bookedAt) == visible)
        try await saveImport(later, in: db)

        if reverse { file.rows.reverse() }
        let (plan, history) = try await storedReplay(file, in: db)
        try #require(history.contains {
            $0.id == archived.id && $0.deletedAt != nil && $0.supersededByBatchID == posting.batchID
        })
        try #require(history.contains { $0.id == live.id && $0.deletedAt == nil && $0.note == live.note })
        #expect(plan.newTransactions.map(\.merchantRaw) == [])
        #expect(!plan.hasChanges && plan.supersededHolds.isEmpty)
        #expect(plan.duplicates == file.rows.count && plan.statement.warnings.isEmpty)
        #expect(balance(after: plan, history: history) == (holdIndex == 1 ? 8_100 : 8_300))
    }

    @Test("Самостоятельное проведение и активный холд следующего дня не доказывают повтор соседней покупки",
          arguments: [false, true], [0, 1])
    func previousLayoutDirectWithoutArchive(reverse: Bool, holdIndex: Int) async throws {
        try await checkIndependentNeighbor(reverse: reverse, index: holdIndex, pending: false)
    }

    @Test("При точном повторе самостоятельного холда чужое проведение не скрывает новую покупку",
          arguments: [false, true], [0, 1])
    func previousLayoutDirectPending(reverse: Bool, holdIndex: Int) async throws {
        try await checkIndependentNeighbor(reverse: reverse, index: holdIndex, pending: true)
    }

    private func checkIndependentNeighbor(reverse: Bool, index: Int, pending: Bool) async throws {
        let (initial, current, next) = try cafeFiles(holdIndex: index)
        var old = initial
        var file = current
        // Сходство названий случайно. Обе старые строки сохранились,
        // а операция с прямым ключом пришла отдельно и не снимала холд.
        old.rows[index] = next.rows[0]
        old.rows[index].isPending = !pending
        file.rows[index].isPending = pending
        old.period = DateInterval(start: try #require(file.period?.start), end: try #require(next.period?.end))
        let db = try AppDatabase.inMemory()
        let first = try firstImport(old)
        try await saveImport(first, in: db)
        let single = ParsedStatement(accountHint: file.accountHint, rows: [file.rows[index]])
        let (direct, _) = try await storedReplay(single, in: db)
        try #require(direct.newTransactions.count == 1 && direct.supersededHolds.isEmpty)
        try await saveImport(direct, in: db)

        let extra = file.rows[1 - index]
        if reverse { file.rows.reverse() }
        let (plan, history) = try await storedReplay(file, in: db)
        #expect(plan.duplicates == 1 && plan.supersededHolds.isEmpty && plan.statement.warnings.isEmpty)
        #expect(plan.newTransactions.map(\.merchantRaw) == [extra.description])
        #expect(plan.newTransactions.map(\.amount) == [extra.amount])
        #expect(balance(after: plan, history: history) == 7_600)
        if plan.hasChanges { try await saveImport(plan, in: db) }
        let (again, saved) = try await storedReplay(file, in: db)
        let live = pending ? direct.newTransactions[0] : first.newTransactions[index]
        #expect(saved.filter { $0.isPending && $0.deletedAt == nil }.map(\.id) == [live.id])
        #expect(!again.hasChanges && again.duplicates == 2)
    }

    @Test("Из двух одинаковых зачислений с пустым местом только одно входило в старую пару",
          arguments: [false, true], [false, true])
    func previousLayoutExtraSalary(reverse: Bool, sameMinute: Bool) async throws {
        let bank = BankParsersBY.belarusbank
        let (old, current) = try salaryFiles()
        let db = try AppDatabase.inMemory()
        try await saveImport(firstImport(old, bank: bank), in: db)
        var file = current
        var extra = file.rows[1]
        if !sameMinute { extra.bookedAt.addTimeInterval(-60) }
        file.rows.insert(extra, at: 1)
        file.closingBalance = Money(minorUnits: 359_002, currency: .byn)
        if reverse { file.rows.reverse() }

        let (plan, history) = try await storedReplay(file, in: db, bank: bank)
        #expect(plan.duplicates == 2 && plan.statement.warnings.isEmpty)
        #expect(plan.newTransactions.map(\.merchantRaw) == [extra.description])
        #expect(plan.newTransactions.map(\.bookedAt) == [extra.bookedAt])
        #expect(balance(after: plan, history: history) == 359_002)
        if plan.hasChanges { try await saveImport(plan, in: db) }
        let (again, saved) = try await storedReplay(file, in: db, bank: bank)
        #expect(saved.filter { $0.amount == extra.amount && $0.deletedAt == nil }.count == 2)
        #expect(!again.hasChanges && again.newTransactions.isEmpty)
        checkOldRows(again, total: 3, direct: 1)
        #expect(balance(after: again, history: saved) == 359_002)
    }

    @Test("При двух холдах из одной архивной партии соседняя покупка не возвращается",
          arguments: [false, true])
    func previousLayoutTwoArchivedCandidates(reverse: Bool) async throws {
        let (initial, current, _) = try cafeFiles(holdIndex: 1)
        var old = initial
        var other = old.rows[1]
        other.bookedAt.addTimeInterval(-3_600)
        old.rows.append(other)
        old.closingBalance = Money(minorUnits: 8_100, currency: .byn)
        let db = try AppDatabase.inMemory()
        let first = try firstImport(old)
        try await saveImport(first, in: db)

        var file = current
        other.isPending = false
        file.rows.append(other)
        file.closingBalance = old.closingBalance
        // Версия до поиска исчезнувших переносов уже умела провести оба
        // холда по точным ключам, когда граница листов видна в документе.
        var visible = file
        for index in visible.rows.indices { visible.rows[index].pageDetail = nil }
        for index in [0, 1] {
            visible.rows[index].previousPageDescription = old.rows[index].description
            visible.rows[index].previousPageBreaks = [1]
        }
        let (posting, _) = try await storedReplay(visible, in: db)
        let holds = Set(first.newTransactions.filter(\.isPending).map(\.id))
        try #require(Set(posting.replacedHolds.map(\.id)) == holds && posting.duplicates == 1)
        try await saveImport(posting, in: db)

        if reverse { file.rows.reverse() }
        let (plan, history) = try await storedReplay(file, in: db)
        let archived = history.filter { $0.supersededByBatchID == posting.batchID && $0.deletedAt != nil }
        try #require(Set(archived.map(\.id)) == holds)
        #expect(plan.newTransactions.map(\.merchantRaw) == [] && !plan.hasChanges)
        checkOldRows(plan, total: 3, direct: 2)
        #expect(balance(after: plan, history: history) == 8_100)
    }
}
