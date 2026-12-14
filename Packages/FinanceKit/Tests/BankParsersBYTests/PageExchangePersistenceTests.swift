import BankParsersBY
import Domain
import Foundation
import Persistence
import StatementImport
import Testing

@Suite("БНБ • обновление формата на сохранённой истории")
struct PageExchangePersistenceTests {
    @Test("Смена курса, два холда и повторная выписка без валютной суммы", arguments: [0, 60], [false, true])
    func previousHolds(offset: Int, reverse: Bool) async throws {
        // Для покупки в BYN курс не меняется. Для валютной проверяем
        // переоценку ни одной, одной из двух и обеих покупок.
        let euro = Currency(code: "EUR")
        let cases: [(Currency?, Bool, Bool)] = [
            (nil, false, false), (euro, false, false), (euro, true, false),
            (euro, false, true), (euro, true, true),
        ]
        for missing in [0, 1, 2] {
            for (currency, first, second) in cases {
                // Порядок в промежуточной выписке может отличаться от итоговой.
                for (waiting, reorder) in [(0, false), (1, false), (2, false), (1, true), (2, true)] {
                    for (inverted, delayed) in [(false, 0), (true, 0), (false, 1), (true, 2)] {
                        for legacy in [true, false] {
                            try await checkHolds(offset: offset, reverse: reverse, currency: currency,
                                                 changedFirst: first, changedSecond: second, missing: missing,
                                                 waiting: waiting, reorder: reorder, inverted: inverted,
                                                 delayed: delayed, legacy: legacy)
                        }
                    }
                }
            }
        }
    }

    @Test("После частичного проведения банк дополнил либо убрал MCC", arguments: [1, 2], [false, true])
    func alternateCodes(waiting: Int, legacy: Bool) async throws {
        for inverted in [true, false] {
            for reverse in [true, false] {
                for missing in [0, 1, 2] {
                    try await checkHolds(offset: 0, reverse: reverse, currency: nil,
                                         changedFirst: false, changedSecond: false, missing: missing,
                                         waiting: waiting, reorder: true, inverted: inverted,
                                         delayed: 0, legacy: legacy, changeCode: true)
                }
            }
        }
    }

    @Test("Чужой холд, проведённый той же партией, не мешает восстановить MCC", arguments: [1, 2], [false, true])
    func unrelatedHold(waiting: Int, reverse: Bool) async throws {
        for missing in [0, 1, 2] {
            try await checkHolds(offset: 0, reverse: reverse, currency: nil,
                                 changedFirst: false, changedSecond: false, missing: missing,
                                 waiting: waiting, reorder: true, inverted: true,
                                 delayed: 0, legacy: false, changeCode: true, extra: true)
        }
    }

    @Test("Повтор проведённых покупок не снимает отдельный холд следующего дня")
    func exactBeforeFutureHold() {
        let bank = BankParsersBY.bnb
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        let amount = Money(minorUnits: -1200, currency: .byn)
        let earlier = ParsedRow(bookedAt: date.addingTimeInterval(-3600), amount: amount, description: "SHOP", mcc: 5411)
        let last = ParsedRow(bookedAt: date, amount: amount, description: "SHOP", mcc: 5411)
        let neighbor = ParsedRow(bookedAt: date, amount: Money(5, currency: .byn), description: "TEST STORE")
        let future = ParsedRow(bookedAt: date.addingTimeInterval(43200), amount: amount, description: "SHOP",
                               mcc: 5411, isPending: true)
        var file = ParsedStatement(accountHint: AccountHint(currency: .byn), rows: [earlier, last, neighbor])
        let account = ImportPlanner.proposedAccount(for: file, bank: bank, now: date)
        var history = file
        history.rows.append(future)
        let old = ImportPlanner.plan(
            statement: history, bank: bank, account: account, isNewAccount: true, existingFingerprints: [],
            existingAccounts: [], earliestTransactionDate: nil, recentTransactions: [], walletName: "Наличные"
        ).newTransactions
        file.rows[1].previousPageDescription = "SHOP"
        file.rows[1].previousPageBreaks = [1]
        file.rows[1].description = "SHOP TEST"
        file.rows[2].previousPageDescription = "TEST STORE"
        file.rows[2].previousPageBreaks = [1]
        file.rows[2].description = "STORE"
        let replay = ImportPlanner.plan(
            statement: file, bank: bank, account: account, isNewAccount: false,
            existingFingerprints: Set(old.compactMap(\.fingerprint)), existingAccounts: [account],
            earliestTransactionDate: earlier.bookedAt, recentTransactions: [], accountTransactions: old,
            walletName: "Наличные"
        )
        #expect(replay.duplicates == file.rows.count)
        #expect(!replay.hasChanges)
        #expect(replay.supersededHolds.isEmpty)
    }

    private func checkHolds(
        offset: Int, reverse: Bool, currency: Currency?, changedFirst: Bool, changedSecond: Bool,
        missing: Int, waiting: Int, reorder: Bool, inverted: Bool, delayed: Int, legacy: Bool, changeCode: Bool = false, extra: Bool = false
    ) async throws {
        let scenario = "\(offset) \(reverse) \(currency?.code ?? "BYN") \(changedFirst) \(changedSecond) MCC \(missing) ожидание \(waiting) перестановка \(reorder) история \(inverted) сдвиг \(delayed) прежний \(legacy)"
        let database = try AppDatabase.inMemory()
        let transactions = GRDBTransactionRepository(database: database)
        let imports = GRDBImportRepository(database: database)
        let bank = BankParsersBY.bnb
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        let original = currency.map { Money(minorUnits: -1000, currency: $0) }
        let oldAmount = Money(minorUnits: -3510, currency: .byn)
        let newAmount = Money(minorUnits: -3498, currency: .byn)
        let credit = ParsedRow(bookedAt: date, amount: Money(minorUnits: 1234, currency: .byn), description: "EAST")
        let first = ParsedRow(bookedAt: date, amount: oldAmount, originalAmount: original,
                              description: "SHOP SOUTH", mcc: 5411, isPending: true)
        var second = first
        second.bookedAt.addTimeInterval(Double(offset))
        second.mcc = 5912
        if !legacy { second.description = "SOUTH" }
        let old = ParsedStatement(accountHint: AccountHint(currency: .byn), rows: [credit, first, second])
        let account = ImportPlanner.proposedAccount(for: old, bank: bank, now: date)
        var imported = old
        if inverted { imported.rows = [second, credit, first] }
        var separate = ParsedRow(bookedAt: date, amount: Money(-1, currency: .byn),
                                 description: "OTHER", mcc: 5812, isPending: true)
        if extra { imported.rows.append(separate) }
        var initial = ImportPlanner.plan(
            statement: imported, bank: bank, account: account, isNewAccount: true, existingFingerprints: [],
            existingAccounts: [], earliestTransactionDate: nil, recentTransactions: [], walletName: "Наличные", now: date
        )
        for index in initial.newTransactions.indices {
            switch initial.newTransactions[index].mcc {
            case 5411: initial.newTransactions[index].note = "Один"
            case 5912: initial.newTransactions[index].note = "Два"
            default: break
            }
        }
        func commit(_ plan: ImportPlan) async throws {
            let batch = ImportBatch(
                id: plan.batchID, accountID: account.id, bankName: bank.name, fileName: "sample.pdf",
                transactionCount: plan.newTransactions.count, duplicateCount: plan.duplicates,
                createdAccount: plan.isNewAccount
            )
            try await imports.commitImport(
                batch: batch, accounts: plan.accountsToSave, transactions: plan.transactionsToSave,
                links: plan.transferLinks, supersededHolds: plan.supersededHolds, snapshot: plan.snapshot
            )
        }
        try await commit(initial)
        var current = old
        current.rows[0].previousPageDescription = credit.description
        current.rows[0].previousPageBreaks = [1]
        current.rows[0].description = "EAST SHOP"
        current.rows[1].previousPageDescription = first.description
        current.rows[1].previousPageBreaks = [1]
        current.rows[1].description = "SOUTH"
        current.rows[1].isPending = false
        current.rows[2].isPending = false
        if changedFirst { current.rows[1].amount = newAmount }
        if changedSecond { current.rows[2].amount = newAmount }
        // У одного проведения банк может не указать MCC. У второго он
        // различает исходные холды, даже при обратном порядке строк.
        if missing > 0 { current.rows[missing].mcc = nil }
        if delayed != 0 { current.rows[delayed].bookedAt.addTimeInterval(60) }
        if reverse { current.rows.reverse() }
        func replan(_ statement: ParsedStatement) async throws -> ImportPlan {
            var query = TransactionQuery(accountID: account.id)
            query.includeSupersededHolds = true
            let history = try await transactions.transactions(query)
            var accounts = GRDBAccountRepository(database: database).observeAccounts().makeAsyncIterator()
            let account = try #require(try await accounts.next()?.first)
            return ImportPlanner.plan(
                statement: statement, bank: bank, account: account, isNewAccount: false,
                existingFingerprints: try await transactions.fingerprints(accountID: account.id),
                existingAccounts: [account], earliestTransactionDate: try await transactions.earliestBookedAt(accountID: account.id),
                recentTransactions: [], accountTransactions: history, walletName: "Наличные"
            )
        }
        if waiting != 0 {
            var partial = current
            let position = reverse ? 2 - waiting : waiting
            partial.rows[position].amount = oldAmount
            partial.rows[position].bookedAt = old.rows[waiting].bookedAt
            partial.rows[position].isPending = true
            if changeCode {
                // На обоих этапах хотя бы один MCC различает покупки.
                partial.rows[position].mcc = old.rows[waiting].mcc
                let posted = reverse ? waiting - 1 : 3 - waiting
                partial.rows[posted].mcc = partial.rows[posted].mcc == nil ? old.rows[3 - waiting].mcc : nil
            }
            if reorder { partial.rows.reverse() }
            if extra {
                separate.isPending = false
                partial.rows.append(separate)
            }
            let half = try await replan(partial)
            let note = waiting == 1 ? "Два" : "Один"
            guard half.duplicates == 2, half.replacedHolds.count == (extra ? 2 : 1),
                  half.newTransactions.map(\.note) == (extra ? [note, ""] : [note]) else {
                Issue.record("Частично \(scenario) дубли \(half.duplicates), замены \(half.replacedHolds.count), заметки \(half.newTransactions.map(\.note))")
                return
            }
            try await commit(half)
            let again = try await replan(partial)
            #expect(again.duplicates == partial.rows.count && !again.hasChanges, "Повтор \(scenario)")
        }
        let posted = try await replan(current)
        let count = waiting == 0 ? 2 : 1
        guard posted.duplicates == 3 - count, posted.replacedHolds.count == count else {
            Issue.record("Финал \(scenario) дубли \(posted.duplicates), замены \(posted.replacedHolds.count)")
            return
        }
        try await commit(posted)
        for index in current.rows.indices { current.rows[index].originalAmount = nil }
        if reorder { current.rows.reverse() }
        let repeated = try await replan(current)
        #expect(repeated.duplicates == 3 && !repeated.hasChanges && repeated.statement.warnings.isEmpty,
                "Проверка \(scenario) новые \(repeated.newTransactions.map(\.merchantRaw))")
        let history = try await transactions.transactions(TransactionQuery())
        #expect(history.count == (extra ? 4 : 3) && history.allSatisfy { !$0.isPending })
        let firstResult = history.first { $0.note == "Один" }
        let secondResult = history.first { $0.note == "Два" }
        let firstNil = (missing == 1) != (changeCode && waiting == 2)
        let secondNil = (missing == 2) != (changeCode && waiting == 1)
        #expect(firstResult?.merchantRaw == "SOUTH" && firstResult?.mcc == (firstNil ? nil : 5411), "\(scenario)")
        #expect(secondResult?.merchantRaw == second.description && secondResult?.mcc == (secondNil ? nil : 5912), "\(scenario)")
        let expected = credit.amount.minorUnits + (changedFirst ? newAmount : oldAmount).minorUnits
            + (changedSecond ? newAmount : oldAmount).minorUnits
        let actual = history.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(actual == expected + (extra ? separate.amount.minorUnits : 0), "\(scenario)")

        try await imports.rollback(posted.batchID)
        let restored = try await transactions.transactions(TransactionQuery())
        #expect(Set(restored.filter(\.isPending).map(\.id)) == Set(posted.supersededHolds))
        for index in current.rows.indices where current.rows[index].amount.isNegative {
            current.rows[index].originalAmount = original
        }
        let retry = try await replan(current)
        #expect(retry.replacedHolds.count == count)
        try await commit(retry)
        #expect(try await replan(current).duplicates == 3, "После отката \(scenario)")
    }
}
