import BankParsersBY
import Domain
import Foundation
import Persistence
import StatementImport
import Testing

@Suite("БНБ. Контрольный повтор и архивные отпечатки")
struct PartialClearingReplayTests {
    let day = Date(timeIntervalSince1970: 1790000000)
    let bank = BankParsersBY.bnb
    let card = Account(name: "Карта", kind: .card, currency: .byn, bankID: "by.bnb")

    func shop(_ code: Int, pending: Bool = false) -> ParsedRow {
        var row = ParsedRow(bookedAt: day, amount: Money(minorUnits: -500, currency: .byn),
                            description: "SHOP", mcc: code, isPending: pending)
        row.pageDetail = row.description
        row.pageOptionalPrefix = "Безналичная оплата"
        return row
    }

    private func run(
        _ steps: [[ParsedRow]], days: Int = 1, rollbackFirst: Bool = false,
        editTime: Bool = false, deleteLast: Bool = false, longLastOnly: Bool = false
    ) async throws -> ([ImportPlan], [FinanceTransaction]) {
        let db = try AppDatabase.inMemory()
        let tx = GRDBTransactionRepository(database: db)
        let repo = GRDBImportRepository(database: db)
        let accounts = GRDBAccountRepository(database: db)
        try await accounts.save(card)
        var plans: [ImportPlan] = []
        for (i, rows) in steps.enumerated() {
            if rollbackFirst && i == steps.count - 1 { try await repo.rollback(plans[0].batchID) }
            var query = TransactionQuery(accountID: card.id)
            query.includeSupersededHolds = true
            query.includeDeletedForPageComparison = true
            let history = try await tx.transactions(query)
            var observer = accounts.observeAccounts().makeAsyncIterator()
            let account = try #require(try await observer.next()?.first)
            let length = longLastOnly && i < steps.count - 1 ? 1 : days
            let input = ParsedStatement(accountHint: AccountHint(currency: .byn),
                        period: DateInterval(start: day, duration: TimeInterval(length * 86400)), rows: rows)
            let plan = ImportPlanner.plan(
                statement: input, bank: bank, account: account, isNewAccount: false,
                existingFingerprints: try await tx.fingerprints(accountID: card.id),
                existingAccounts: [account], earliestTransactionDate: try await tx.earliestBookedAt(accountID: card.id),
                recentTransactions: history.filter { $0.deletedAt == nil }, accountTransactions: history,
                walletName: "Наличные")
            plans.append(plan)
            guard plan.hasChanges else { continue }
            let batch = ImportBatch(id: plan.batchID, accountID: card.id, bankName: bank.name,
                                    fileName: "sample.pdf", transactionCount: plan.newTransactions.count,
                                    duplicateCount: plan.duplicates, createdAccount: false)
            try await repo.commitImport(batch: batch, accounts: plan.accountsToSave, transactions: plan.transactionsToSave,
                                        links: plan.transferLinks, supersededHolds: plan.supersededHolds, snapshot: plan.snapshot)
            if i == 0 && deleteLast {
                let item = try #require(plan.newTransactions.first { $0.mcc == 5541 })
                try await tx.delete(item.id)
            }
            if i == 1 && editTime {
                let stored = try await tx.transactions(TransactionQuery(accountID: card.id))
                let original = try #require(stored.first { $0.isPending && $0.mcc == 5812 })
                var edited = original
                edited.bookedAt.addTimeInterval(60)
                try await tx.saveFromForm(edited, replacing: original, in: account)
            }
        }
        let visible = try await tx.transactions(TransactionQuery(accountID: card.id))
        return (plans, visible)
    }

    @Test("Повтор той же выписки не отменяет явно показанный холд", arguments: [1, 31])
    func repeatedVisibleHold(days: Int) async throws {
        let initial = [shop(5411, pending: true), shop(5812, pending: true)]
        let file = [shop(5411), shop(5812, pending: true)]
        let (plans, active) = try await run([initial, file, file], days: days)
        let cancelled = plans[2].cancelledHolds.compactMap(\.mcc)
        #expect(cancelled.isEmpty)
        #expect(!plans[2].hasChanges)
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(balance == -1000)
    }

    @Test("После частичного проведения новый холд не должен получить архивный отпечаток", arguments: [false, true])
    func newHoldAfterClearing(reverse: Bool) async throws {
        let first = shop(5411, pending: true)
        let second = shop(5812, pending: true)
        let paid = reverse ? [shop(5812), shop(5411)] : [shop(5411), shop(5812)]
        let (plans, active) = try await run([[first, second], [shop(5812), first], paid + [shop(5999, pending: true)]])
        let pending = active.filter(\.isPending).compactMap(\.mcc)
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(plans[2].duplicates == 1)
        #expect(pending == [5999])
        #expect(balance == -1500)
    }

    @Test("Отсутствие валютной суммы у проведения при известных разных MCC", arguments: [false, true])
    func omittedCurrencyOnPosted(reverse: Bool) async throws {
        var first = shop(5411, pending: true)
        first.originalAmount = Money(minorUnits: -150, currency: Currency(code: "USD"))
        let second = shop(5812, pending: true)
        let old = reverse ? [second, first] : [first, second]
        let (plans, active) = try await run([old, [shop(5411), second]])
        let replaced = plans[1].replacedHolds.compactMap(\.mcc)
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(replaced == [5411])
        #expect(balance == -1000)
    }

    @Test("Порядок первых холдов не должен влиять на сохранение новой покупки", arguments: [false, true], [false, true])
    func archivePosition(reverse: Bool, paySecond: Bool) async throws {
        let a = shop(5411, pending: true)
        let b = shop(5812, pending: true)
        let old = reverse ? [b, a] : [a, b]
        let middle = [shop(5411), b]
        let recent = [shop(5411), paySecond ? shop(5812) : b, shop(5999, pending: true)]
        let (plans, active) = try await run([old, middle, recent, recent])
        let pending = active.filter(\.isPending).compactMap(\.mcc).sorted()
        let total = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        let expected = paySecond ? [5999] : [5812, 5999]
        let added = plans[2].newTransactions.filter(\.isPending).compactMap(\.mcc)
        #expect(added == [5999])
        #expect(pending == expected)
        #expect(total == -1500)
        #expect(!plans[3].hasChanges)
    }

    @Test("Выписка с новым холдом после полного проведения предыдущего")
    func newHoldOnly() async throws {
        let a = shop(5411, pending: true)
        let b = shop(5812, pending: true)
        let (_, active) = try await run([[a], [shop(5411)], [shop(5411), b]])
        let pending = active.filter(\.isPending).compactMap(\.mcc)
        let total = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(pending == [5812])
        #expect(total == -1000)
    }

    @Test("Повтор исходной выписки после отмены банком", arguments: [false, true])
    func cancelledHoldDoesNotReturn(reverse: Bool) async throws {
        let payment = shop(5411)
        let hold = shop(5812, pending: true)
        let initial = reverse ? [hold, payment] : [payment, hold]
        let (plans, active) = try await run([initial, [payment], initial], days: 31)
        try #require(plans[1].cancelledHolds.compactMap(\.mcc) == [5812])
        let repeated = plans[2].newTransactions.compactMap(\.mcc)
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(repeated.isEmpty)
        #expect(!plans[2].hasChanges)
        #expect(balance == -500)
    }

    @Test("Отменённая блокировка могла иметь другой номер повтора", arguments: [false, true], [5812, 5541])
    func shiftedArchive(reverse: Bool, code: Int) async throws {
        let a = shop(5411, pending: true)
        let b = shop(5812, pending: true)
        let paid = [shop(5411), shop(5999)]
        let old = reverse ? [b, a] : [a, b]
        let file = paid + [shop(code, pending: true)]
        let (plans, active) = try await run([old, paid, file, file], days: 31)
        try #require(plans[1].replacedHolds.compactMap(\.mcc) == [5411])
        try #require(plans[1].cancelledHolds.compactMap(\.mcc) == [5812])
        let repeated = plans[2].newTransactions.compactMap(\.mcc)
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        let expected = code == 5812 ? [] : [code]
        let amount: Int64 = code == 5812 ? -1000 : -1500
        #expect(repeated == expected)
        #expect(balance == amount)
        #expect(!plans[3].hasChanges)
    }

    @Test("Другой MCC после отмены остаётся новой покупкой")
    func differentAfterCancellation() async throws {
        let payment = shop(5411)
        let hold = shop(5812, pending: true)
        let other = shop(5999, pending: true)
        let (plans, active) = try await run([[payment, hold], [payment], [payment, other]], days: 31)
        try #require(plans[1].cancelledHolds.compactMap(\.mcc) == [5812])
        #expect(plans[2].newTransactions.compactMap(\.mcc) == [5999])
        #expect(active.compactMap(\.mcc).sorted() == [5411,5999])
    }

    @Test("Проведение на следующий день не порождает новый холд при повторе")
    func movedPayment() async throws {
        let payment = shop(5411)
        let hold = shop(5812, pending: true)
        var paid = shop(5812)
        paid.bookedAt.addTimeInterval(86400)
        let (plans, active) = try await run([[payment, hold], [payment, paid], [payment, hold]], days: 2)
        try #require(plans[1].replacedHolds.compactMap(\.mcc) == [5812])
        #expect(!plans[2].hasChanges)
        #expect(active.compactMap(\.mcc).sorted() == [5411,5812])
    }

    @Test("Отменённая и новая блокировки в одной выписке", arguments: [false, true], [false, true])
    func oldAndNew(reverse: Bool, flip: Bool) async throws {
        let a = shop(5411, pending: true)
        let b = shop(5812, pending: true)
        let d = shop(5541, pending: true)
        let paid = [shop(5411), shop(5999)]
        let old = reverse ? [b, a] : [a, b]
        let file = paid + (flip ? [d, b] : [b, d])
        let (plans, active) = try await run([old, paid, file, file], days: 31)
        try #require(plans[1].replacedHolds.compactMap(\.mcc) == [5411])
        try #require(plans[1].cancelledHolds.compactMap(\.mcc) == [5812])
        let added = plans[2].newTransactions.compactMap(\.mcc)
        let pending = active.filter(\.isPending).compactMap(\.mcc)
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(added == [5541])
        #expect(!plans[3].hasChanges)
        #expect(pending == [5541])
        #expect(balance == -1500)
    }

    @Test("Возврат к первому файлу после проведения и отмены разных блокировок", arguments: [false, true], [false, true])
    func replayFirst(reverse: Bool, flip: Bool) async throws {
        let a = shop(5411)
        let b = shop(5812, pending: true)
        let c = shop(5999, pending: true)
        let first = reverse ? [a, c, b] : [a, b, c]
        let paid = [a, shop(5812)]
        let replay = flip ? [a, c, b] : [a, b, c]
        let (plans, active) = try await run([first, paid, replay], days: 31)
        try #require(plans[1].replacedHolds.compactMap(\.mcc) == [5812])
        try #require(plans[1].cancelledHolds.compactMap(\.mcc) == [5999])
        let repeated = plans[2].newTransactions.compactMap(\.mcc)
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(!plans[2].hasChanges)
        #expect(repeated.isEmpty)
        #expect(balance == -1000)
    }

    @Test("Отдельная покупка после отмены и проведения без свободного номера", arguments: [false, true])
    func newAfterTwoArchived(reverse: Bool) async throws {
        let a = shop(5411, pending: true)
        let b = shop(5812, pending: true)
        let first = reverse ? [b, a] : [a, b]
        let paid = [shop(5411)]
        let file = paid + [shop(5541, pending: true)]
        let (plans, active) = try await run([first, paid, file, file], days: 31)
        try #require(plans[1].replacedHolds.compactMap(\.mcc) == [5411])
        try #require(plans[1].cancelledHolds.compactMap(\.mcc) == [5812])
        let added = plans[2].newTransactions.compactMap(\.mcc)
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(added == [5541])
        #expect(!plans[3].hasChanges)
        #expect(balance == -1000)
    }

    @Test("Откат первой партии не дублирует оставшийся холд при повторе второй",
          arguments: [false, true], [(false, 1), (true, 1), (false, 31), (true, 31)])
    func previousRollback(reverse: Bool, mode: (Bool, Int)) async throws {
        let (separate, days) = mode
        let a = shop(5411, pending: true)
        let b = shop(5812, pending: true)
        let first = reverse ? [b, a] : [a, b]
        let payment = shop(5411)
        let file = [payment, shop(5541, pending: true)]
        let steps = separate ? [first, [payment], file, file] : [first, file, file]
        let (plans, active) = try await run(steps, days: days, rollbackFirst: true)
        let again = try #require(plans.last)
        let pending = active.filter(\.isPending).compactMap(\.mcc)
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(!again.hasChanges)
        #expect(pending == [5541])
        #expect(balance == -1000)
    }

    @Test("Две новые покупки после отмены и проведения", arguments: [false, true])
    func twoFresh(reverse: Bool) async throws {
        let first = [shop(5411, pending: true), shop(5812, pending: true)]
        let payment = shop(5411)
        let c = shop(5541, pending: true)
        let d = shop(5999, pending: true)
        let file = reverse ? [payment, d, c] : [payment, c, d]
        let (plans, active) = try await run([first, [payment], file, file], days: 31)
        try #require(plans[1].replacedHolds.compactMap(\.mcc) == [5411])
        try #require(plans[1].cancelledHolds.compactMap(\.mcc) == [5812])
        let added = plans[2].newTransactions.compactMap(\.mcc).sorted()
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(added == [5541, 5999])
        #expect(!plans[3].hasChanges)
        #expect(balance == -1500)
    }

    @Test("Время холда исправлено на минуту перед повтором", arguments: [false, true], [false, true])
    func correctedTime(reverse: Bool, edit: Bool) async throws {
        let a = shop(5411, pending: true)
        let b = shop(5812, pending: true)
        let payment = shop(5411)
        let old = reverse ? [b, a] : [a, b]
        let (plans, active) = try await run([[payment], old, [payment, b]], editTime: edit)
        try #require(plans[1].newTransactions.compactMap(\.mcc) == [5812])
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        let minutes = active.filter(\.isPending).map { $0.bookedAt.timeIntervalSince(day) / 60 }.sorted()
        #expect(!plans[2].hasChanges)
        #expect(minutes == [edit ? 1.0 : 0.0])
        #expect(balance == -1000)
    }

    @Test("Правка времени не заменяет отдельную покупку через минуту")
    func newHoldAtEditedTime() async throws {
        let payment = shop(5411)
        let hold = shop(5812, pending: true)
        var another = hold
        another.bookedAt.addTimeInterval(60)
        let (plans, active) = try await run([[payment], [hold], [another]], editTime: true)
        #expect(plans[2].newTransactions.count == 1)
        #expect(active.count == 3)
    }

    @Test("Старая выписка с двумя холдами после отката ранней партии", arguments: [false, true])
    func reverseAfterRollback(reverse: Bool) async throws {
        let a = shop(5411, pending: true)
        let b = shop(5812, pending: true)
        let c = shop(5541, pending: true)
        let paid = [shop(5411), c]
        let old = reverse ? [c, a] : [a, c]
        let (plans, active) = try await run([[a, b], paid, old], rollbackFirst: true)
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(!plans[2].hasChanges)
        #expect(active.compactMap(\.mcc).sorted() == [5411, 5541])
        #expect(balance == -1000)
    }

    @Test("Проведение дополнительной покупки сохраняет её историю", arguments: [false, true])
    func settleAdditionalHold(reverse: Bool) async throws {
        let a = shop(5411)
        let d = shop(5541, pending: true)
        let first = [shop(5411, pending: true), shop(5812, pending: true)]
        let file = [a, d]
        let paid = reverse ? [shop(5541), a] : [a, shop(5541)]
        let (plans, active) = try await run([first, file, paid, file, paid], days: 31)
        let added = try #require(plans[1].newTransactions.first { $0.isPending && $0.mcc == 5541 })
        #expect(plans[2].supersededHolds == [added.id])
        #expect(!plans[3].hasChanges)
        #expect(!plans[4].hasChanges)
        #expect(active.compactMap(\.mcc).sorted() == [5411, 5541])
        let pending = active.filter(\.isPending)
        #expect(pending.isEmpty)
    }

    @Test("Повтор отменённого или удалённого холда", arguments: [1, 2, 3, 4], [false, true])
    func archive(slot: Int, byUser: Bool) async throws {
        let prefix = [5411, 5812, 5999, 5912].prefix(slot).map { shop($0, pending: true) }
        let d = shop(5541, pending: true)
        let payment = shop(5411)
        let (plans, active) = try await run([prefix + [d], [payment], [payment, d]], days: 31, deleteLast: byUser)
        try #require(plans[1].replacedHolds.compactMap(\.mcc) == [5411])
        if !byUser { try #require(plans[1].cancelledHolds.contains { $0.mcc == 5541 }) }
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(!plans[2].hasChanges)
        #expect(balance == -500)
    }

    @Test("После отката оставшийся холд учитывается ровно один раз", arguments: [1, 2, 3, 4], [0, 1, 2])
    func rollback(slot: Int, earlier: Int) async throws {
        let first = [5411, 5812, 5999, 5912].prefix(slot).map { shop($0, pending: true) }
        let d = shop(5541, pending: true)
        let file = [shop(5411), d]
        let replay = earlier == 0 ? file : (earlier == 1 ? [d] : [first[0], d])
        let (_, active) = try await run([first, file, replay], rollbackFirst: true)
        let count = active.filter { $0.isPending && $0.mcc == 5541 }.count
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(count == 1)
        #expect(balance == -1000)
    }

    @Test("Выписка с проведением покупки, требующей точного отпечатка", arguments: ["SHOP", "MOBILE BANK", "12345", "Оплата услуг"], [false, true])
    func settle(name: String, reverse: Bool) async throws {
        func row(_ mcc: Int, pending: Bool = false) -> ParsedRow {
            var r = shop(mcc, pending: pending)
            r.description = name
            r.pageDetail = name
            return r
        }
        let a = row(5411)
        let b = row(5812)
        let mixed = [a, row(5812, pending: true)]
        let file = reverse ? [b, a] : [a, b]
        let (plans, active) = try await run([[row(5411, pending: true)], [a], mixed, file, file])
        try #require(plans[1].replacedHolds.compactMap(\.mcc) == [5411])
        let first = plans[2].newTransactions.filter(\.isPending)
        let pending = active.filter(\.isPending).compactMap(\.mcc)
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(first.count == (name == "SHOP" ? 1 : 0))
        #expect(pending.isEmpty)
        #expect(balance == -1000)
        #expect(!plans[4].hasChanges)
    }

    @Test("В трёх ранних выписках нет пробелов в названии канала", arguments: [
        "MOBILE BANK", "INTERNET BANK", "SMS BANK", "Мобильный банк", "SHOP 123", "Оплата услуг",
        "MOBILE BANK 123", "MOBILE BANK BY", "MOBILE BANK MINSK BY", "Retail MOBILE BANK",
        "SMS BANK 1", "Мобильный банк 12", MerchantNormalizer.bsbDescription
    ], [false, true])
    func allCompact(name: String, reverse: Bool) async throws {
        func row(_ mcc: Int, pending: Bool = false, compact: Bool = true) -> ParsedRow {
            var r = shop(mcc, pending: pending)
            r.description = compact ? name.filter { !$0.isWhitespace } : name
            r.pageDetail = r.description
            return r
        }
        let a = row(5411)
        let mixed = [a, row(5812, pending: true)]
        let file = (reverse ? [5812, 5411] : [5411, 5812]).map { row($0, compact: false) }
        let (plans, active) = try await run([[row(5411, pending: true)], [a], mixed, file, file])
        try #require(plans[1].replacedHolds.compactMap(\.mcc) == [5411])
        let pending = active.filter(\.isPending).compactMap(\.mcc)
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(pending.isEmpty)
        #expect(balance == -1000)
        #expect(!plans[4].hasChanges)
    }

    @Test("После обратного импорта для отдельной покупки остался свободный номер", arguments: ["MOBILE BANK", "12345", "SHOP"], [false, true])
    func freeSlot(name: String, reverse: Bool) async throws {
        func row(_ mcc: Int, pending: Bool = false) -> ParsedRow {
            var r = shop(mcc, pending: pending)
            r.description = name
            r.pageDetail = name
            return r
        }
        let a = row(5411, pending: true)
        let b = row(5812, pending: true)
        let c = row(5999, pending: true)
        let d = row(5541, pending: true)
        let paid = [row(5411), row(5812)]
        let file = paid + (reverse ? [d, c] : [c, d])
        let (plans, active) = try await run([[a], paid, [a, b, c], file, file])
        let pending = active.filter(\.isPending).compactMap(\.mcc).sorted()
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(pending == [5541, 5999])
        #expect(balance == -2000)
        #expect(!plans[4].hasChanges)
    }

    @Test("Сокращение числа проведений при обратной загрузке", arguments: [0, 1, 2], [false, true])
    func previousMixed(mode: Int, reverse: Bool) async throws {
        let a = shop(5411, pending: true)
        let b = shop(5812, pending: true)
        let c = shop(5999, pending: true)
        let payA = shop(5411)
        let payB = shop(5812)
        let payC = shop(5999)
        let steps: [[ParsedRow]]
        switch mode {
        case 0:
            let newer = [payA, payB, c]
            let older = reverse ? [a, payB] : [payB, a]
            steps = [newer, older, older]
        case 1:
            let newer = reverse ? [payC, payB, a] : [payB, payC, a]
            let older = [payB, a, c]
            steps = [[a, b], newer, older, older]
        default:
            let paid = reverse ? [payC, payB, payA] : [payA, payB, payC]
            let older = [payA, payB, c]
            steps = [[payA, b], paid, older, older]
        }
        let (plans, active) = try await run(steps)
        let pending = active.filter(\.isPending).compactMap(\.mcc).sorted()
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(!plans[plans.count - 2].hasChanges)
        #expect(!plans[plans.count - 1].hasChanges)
        let expected = [[5999], [5411], []][mode]
        #expect(pending == expected)
        #expect(balance == -1500)
    }

    @Test("Старое проведение и видимый холд в длинной выписке", arguments: ["без кода в архиве", "без кода у остатка", "без пропусков"], [false, true])
    func visible(mode: String, reverse: Bool) async throws {
        let a = shop(5411, pending: true)
        let b = shop(5812, pending: true)
        let payment = shop(5411)
        var first = a
        var shown = b
        if mode == "без кода в архиве" { first.mcc = nil }
        if mode == "без кода у остатка" { shown.mcc = nil }
        let other = shop(5999)
        let file = reverse ? [shown, other, payment] : [payment, other, shown]
        let (plans, active) = try await run([[first, b], [payment], file], days: 31, longLastOnly: true)
        try #require(plans[1].replacedHolds.count == 1)
        let removed = plans[2].cancelledHolds.compactMap(\.mcc)
        let pending = active.filter(\.isPending).compactMap(\.mcc)
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(removed.isEmpty)
        #expect(pending == [5812])
        #expect(balance == -1500)
    }
}
