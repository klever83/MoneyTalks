import BankParsersBY
import Domain
import Foundation
import Persistence
@testable import StatementImport
import Testing

/// История до исправления переноса, последующее изменение страниц и откат.
extension StatementWrapTests {
    @Test("Выписка может опустить валюту покупки на одной из сторон",
          arguments: [false, true], [false, true])
    func previousLayoutForeign(skipOld: Bool, reverse: Bool) throws {
        var old = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        var current = try parse(fixture(.bnb, .comma), bank: .bnb)
        for i in [1, 2] {
            old.rows[i].description = try #require(old.rows[i].previousPageDescription)
        }
        let price = Money(minorUnits: -3_498, currency: .byn)
        let foreign = Money(minorUnits: -1_000, currency: .eur)
        old.rows[2].amount = price
        current.rows[2].amount = price
        old.rows[2].originalAmount = skipOld ? nil : foreign
        current.rows[2].originalAmount = skipOld ? foreign : nil
        old.closingBalance = Money(minorUnits: 7_735, currency: .byn)
        current.closingBalance = old.closingBalance
        if reverse { current.rows.reverse() }
        let bank = BankParsersBY.bnb
        let card = ImportPlanner.proposedAccount(for: old, bank: bank)
        let first = ImportPlanner.plan(
            statement: old, bank: bank, account: card, isNewAccount: true, existingFingerprints: [],
            existingAccounts: [], earliestTransactionDate: nil, recentTransactions: [], walletName: "Наличные"
        )
        let saved = first.newTransactions
        let plan = ImportPlanner.plan(
            statement: current, bank: bank, account: first.account, isNewAccount: false,
            existingFingerprints: Set(saved.compactMap(\.fingerprint)), existingAccounts: [first.account],
            earliestTransactionDate: saved.map(\.bookedAt).min(), recentTransactions: [],
            accountTransactions: saved, walletName: "Наличные"
        )
        #expect(plan.duplicates == 3 && !plan.hasChanges)
        #expect(plan.statement.warnings.isEmpty)
        let balance = (saved + plan.newTransactions).reduce(plan.account.openingBalance.minorUnits) {
            $0 + $1.amount.minorUnits
        }
        #expect(balance == 7_735)
    }

    @Test("Точный повтор защищён от случайного совпадения слов на произвольном расстоянии",
          arguments: [false, true], [false, true])
    func previousLayoutDirect(adjacent: Bool, reverse: Bool) throws {
        let bank = BankParsersBY.alfabank
        var old = try parse(fixture(.alfabank, .comma), bank: .alfabank)
        let date = try #require(old.rows.first?.bookedAt)
        func purchase(_ label: String, _ amount: Int64) -> ParsedRow {
            var row = ParsedRow(bookedAt: date, amount: Money(minorUnits: amount, currency: .byn), description: label)
            row.pageDetail = label
            return row
        }
        old.rows = [purchase("CAFE", -500), purchase("CENTRAL MARKET", -700)]
        old.closingBalance = Money(minorUnits: 8_800, currency: .byn)
        var current = old
        let extra = [purchase("CAFE CENTRAL", -500), purchase("MARKET", -700)]
        current.rows = adjacent ? extra + old.rows : [extra[0], old.rows[0], extra[1], old.rows[1]]
        if reverse { current.rows.reverse() }
        current.closingBalance = Money(minorUnits: 7_600, currency: .byn)
        let account = ImportPlanner.proposedAccount(for: old, bank: bank)
        let first = ImportPlanner.plan(
            statement: old, bank: bank, account: account, isNewAccount: true, existingFingerprints: [],
            existingAccounts: [], earliestTransactionDate: nil, recentTransactions: [], walletName: "Наличные"
        )
        let saved = first.newTransactions
        let next = ImportPlanner.plan(
            statement: current, bank: bank, account: first.account, isNewAccount: false,
            existingFingerprints: Set(saved.compactMap(\.fingerprint)), existingAccounts: [first.account],
            earliestTransactionDate: date, recentTransactions: [], accountTransactions: saved, walletName: "Наличные"
        )
        #expect(next.duplicates == 2 && next.newTransactions.count == 2)
        #expect(Set(next.newTransactions.map(\.merchantRaw)) == Set(extra.map(\.description)))
        #expect(next.statement.warnings.isEmpty)
        let live = saved + next.newTransactions
        let last = ImportPlanner.plan(
            statement: current, bank: bank, account: first.account, isNewAccount: false,
            existingFingerprints: Set(live.compactMap(\.fingerprint)), existingAccounts: [first.account],
            earliestTransactionDate: date, recentTransactions: [], accountTransactions: live, walletName: "Наличные"
        )
        #expect(last.newTransactions.isEmpty && last.duplicates == 4)
    }

    @Test("Старая выписка с другой разбивкой по страницам учитывается только один раз",
          arguments: [Bank.alfabank, .bnb, .belarusbank])
    func previousLayout(_ bank: Bank) throws {
        var old = try parse(fixture(bank, .pageWrap), bank: bank)
        let current = try parse(fixture(bank, .comma), bank: bank)
        let info = try #require(BankParsersBY.all.first { $0.bank.id == "by." + bank.rawValue }?.bank)
        try #require(old.rows.count == 3 && current.rows.count == 3)
        for index in [1, 2] {
            old.rows[index].description = try #require(old.rows[index].previousPageDescription)
        }
        let card = ImportPlanner.proposedAccount(for: old, bank: info)
        let first = ImportPlanner.plan(
            statement: old, bank: info, account: card, isNewAccount: true, existingFingerprints: [],
            existingAccounts: [], earliestTransactionDate: nil, recentTransactions: [], walletName: "Наличные"
        )
        let saved = first.newTransactions
        try #require(saved.count == 3)
        let keys = Set(saved.compactMap(\.fingerprint))
        let account = first.account
        let balance = account.openingBalance.minorUnits + saved.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(balance == 11_232)

        func repeatFile(_ statement: ParsedStatement, history: [FinanceTransaction]) -> ImportPlan {
            ImportPlanner.plan(
                statement: statement, bank: info, account: account, isNewAccount: false, existingFingerprints: keys,
                existingAccounts: [account], earliestTransactionDate: history.map(\.bookedAt).min(),
                recentTransactions: [], accountTransactions: history, walletName: "Наличные"
            )
        }
        for reverse in [false, true] {
            var file = current
            if reverse { file.rows.reverse() }
            let again = repeatFile(file, history: saved)
            #expect(again.duplicates == 3)
            #expect(again.newTransactions.isEmpty)
            #expect(again.statement.warnings.isEmpty)
            #expect(!again.hasChanges && !again.onlyOpeningBalance)
            #expect(again.account.openingBalance == account.openingBalance)
            let direct = ImportDeduplicator.fingerprints(for: file.rows, accountID: account.id)
            #expect(again.statementFingerprints == Set(direct))
        }

        // Ещё одно списание в той же точке и в ту же секунду должно остаться новым.
        var extended = current
        extended.rows.append(current.rows[2])
        let extra = repeatFile(extended, history: saved)
        #expect(extra.duplicates == 3)
        try #require(extra.newTransactions.count == 1)
        let fresh = try #require(extra.newTransactions.first)
        #expect(fresh.merchantRaw == current.rows[2].description)
        #expect(fresh.amount.minorUnits == -1)
        let next = ImportPlanner.plan(
            statement: extended, bank: info, account: account, isNewAccount: false,
            existingFingerprints: keys.union(extra.newTransactions.compactMap(\.fingerprint)),
            existingAccounts: [account], earliestTransactionDate: saved.map(\.bookedAt).min(),
            recentTransactions: [], accountTransactions: saved + extra.newTransactions, walletName: "Наличные"
        )
        #expect(next.duplicates == 4 && next.newTransactions.isEmpty)

        // Одно совпадение, строка на другом счёте и совершенно другое слово
        // в старой детали не доказывают, что два разных платежа можно скрыть.
        var wrongAccount = saved
        wrongAccount[2].accountID = Account.ID()
        var unrelated = saved
        unrelated[2].merchantRaw = "NORTH SOUTH"
        for weak in [Array(saved.prefix(2)), wrongAccount, unrelated] {
            let plan = repeatFile(current, history: weak)
            #expect(plan.duplicates == 1 && plan.newTransactions.count == 2)
        }
        var separate = saved
        separate[2].importBatchID = UUID()
        var edited = saved
        edited[2].mcc = 9999
        for ambiguous in [separate, edited] {
            let plan = repeatFile(current, history: ambiguous)
            #expect(plan.duplicates == 1 && plan.newTransactions.isEmpty)
            #expect(plan.statement.warnings.contains { $0.reason == .deferredTransactions(count: 2) })
        }
    }

    @Test("Старый стык подтверждают обе строки при новой границе, проведении и другом MCC у соседа",
          arguments: [false, true])
    func previousLayoutEdges(reverse: Bool) throws {
        let bank = BankParsersBY.bnb
        var old = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let current = try parse(fixture(.bnb, .comma), bank: .bnb)
        let account = ImportPlanner.proposedAccount(for: old, bank: bank)
        for i in [1, 2] {
            old.rows[i].description = try #require(old.rows[i].previousPageDescription)
        }
        func compare(_ statement: ParsedStatement, with old: ParsedStatement, additional: [FinanceTransaction] = []) -> ImportPlan {
            let first = ImportPlanner.plan(
                statement: old, bank: bank, account: account, isNewAccount: true, existingFingerprints: [],
                existingAccounts: [], earliestTransactionDate: nil, recentTransactions: [], walletName: "Наличные"
            )
            let saved = first.newTransactions + additional
            var file = statement
            if reverse { file.rows.reverse() }
            return ImportPlanner.plan(
                statement: file, bank: bank, account: first.account, isNewAccount: false,
                existingFingerprints: Set(saved.compactMap(\.fingerprint)),
                existingAccounts: [first.account], earliestTransactionDate: saved.map(\.bookedAt).min(),
                recentTransactions: [], accountTransactions: saved, walletName: "Наличные"
            )
        }

        // PDF уже разделил другую пару. Прежняя граница была между EAST и SOUTH.
        var moved = current
        moved.rows[0].previousPageDescription = "NORTH"
        moved.rows[0].previousPageBreaks = [2]
        moved.rows[1].previousPageDescription = "PART-NORTH EAST PART-EAST"
        moved.rows[1].previousPageBreaks = [2]
        moved.rows[1].previouslySkippedAmount = true
        let same = compare(moved, with: old)
        #expect(same.duplicates == 3 && !same.hasChanges)
        #expect(same.statement.warnings.isEmpty)

        var held = old
        held.rows[2].isPending = true
        var changed = current
        changed.rows[2].bookedAt.addTimeInterval(60)
        let next = compare(changed, with: held)
        #expect(next.duplicates == 2 && next.newTransactions.count == 1)
        #expect(next.supersededHolds.count == 1)
        #expect(next.newTransactions.first?.bookedAt == changed.rows[2].bookedAt)

        // Изменился и код, и время. Этого недостаточно, чтобы снять холд,
        // но совпадающий фрагмент требует отложить платёж с предупреждением.
        var disputed = changed
        disputed.rows[2].mcc = 5912
        let paused = compare(disputed, with: held)
        #expect(paused.newTransactions.isEmpty && paused.supersededHolds.isEmpty)
        #expect(paused.statement.warnings.contains { $0.reason == .deferredTransactions(count: 2) })

        // Старый отпечаток не включает MCC. Не отдаём этот номер новой покупке.
        var extra = current.rows[2]
        extra.description = old.rows[2].description
        extra.pageDetail = extra.description
        extra.mcc = 5912
        var another = current
        another.rows.append(extra)
        another.closingBalance = Money(minorUnits: 11_231, currency: .byn)
        let extended = compare(another, with: old)
        #expect(extended.duplicates == 3 && extended.newTransactions.count == 1)
        #expect(extended.newTransactions.first?.mcc == 5912)
        #expect(extended.statement.warnings.isEmpty)
        let reloaded = compare(another, with: old, additional: extended.newTransactions)
        #expect(reloaded.duplicates == 4 && !reloaded.hasChanges)
        #expect(reloaded.statement.warnings.isEmpty)
    }

    @Test("Альфа после смены страниц сверяет необработанный маркер возврата с датой проведения")
    func previousLayoutCardDate() throws {
        func refund(_ variant: Variant) throws -> ParsedStatement {
            var pdf = fixture(.alfabank, variant)
            for page in pdf.pages.indices {
                for index in pdf.pages[page].indices {
                    switch pdf.pages[page][index].text {
                    case "EAST": pdf.pages[page][index].text = "20261001 MINSK Возврат"
                    case "PART-EAST": pdf.pages[page][index].text = "покупки EAST"
                    default: break
                    }
                }
            }
            return try parse(pdf, bank: .alfabank)
        }
        var old = try refund(.pageWrap)
        for i in [1, 2] {
            old.rows[i].description = try #require(old.rows[i].previousPageDescription)
            old.rows[i].bookedAt = try #require(old.rows[i].previousPageDate)
        }
        let current = try refund(.comma)
        try #require(old.rows[1].bookedAt != current.rows[1].bookedAt)
        let bank = BankParsersBY.alfabank
        let account = ImportPlanner.proposedAccount(for: old, bank: bank)
        let first = ImportPlanner.plan(
            statement: old, bank: bank, account: account, isNewAccount: true, existingFingerprints: [],
            existingAccounts: [], earliestTransactionDate: nil, recentTransactions: [], walletName: "Наличные"
        )
        let saved = first.newTransactions
        let plan = ImportPlanner.plan(
            statement: current, bank: bank, account: first.account, isNewAccount: false,
            existingFingerprints: Set(saved.compactMap(\.fingerprint)),
            existingAccounts: [first.account], earliestTransactionDate: saved.map(\.bookedAt).min(),
            recentTransactions: [], accountTransactions: saved, walletName: "Наличные"
        )
        #expect(plan.duplicates == 3 && !plan.hasChanges)
        #expect(plan.statement.warnings.isEmpty)
    }

    @Test("Смена листа в БНБ, проведение холда, ещё одна покупка, повтор и откат",
          arguments: [0, 1, 2], [false, true])
    func previousLayoutHistory(pending: Int, reverse: Bool) async throws {
        try await checkReflowHistory(pending: pending, reverse: reverse, shift: 0)
    }

    @Test("Сдвиг времени проведения на минуту не меняет результат повторного импорта или отката",
          arguments: [1, 2], [false, true])
    func previousLayoutWithTimeChange(pending: Int, reverse: Bool) async throws {
        try await checkReflowHistory(pending: pending, reverse: reverse, shift: 60)
    }

    @Test("Старая граница остаётся проверяемой после вставки нового платежа и смены времени",
          arguments: [false, true])
    func previousLayoutInserted(reverse: Bool) async throws {
        try await checkReflowHistory(pending: 2, reverse: reverse, shift: 60, insertBetween: true)
    }

    @Test("После проведения холда у повторов с разными MCC сохраняется порядок при повторной сверке",
          arguments: [false, true])
    func previousLayoutMCC(reverse: Bool) async throws {
        try await checkReflowHistory(pending: 2, reverse: reverse, shift: 0, sameName: true)
    }

    private func checkReflowHistory(
        pending: Int, reverse: Bool, shift: TimeInterval, insertBetween: Bool = false, sameName: Bool = false
    ) async throws {
        let bank = BankParsersBY.bnb
        var old = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        var current = try parse(fixture(.bnb, .comma), bank: .bnb)
        for index in [1, 2] {
            old.rows[index].description = try #require(old.rows[index].previousPageDescription)
            old.rows[index].isPending = index == pending
        }
        if sameName {
            var another = current.rows[2]
            another.mcc = 5912
            old.rows.append(another)
            old.closingBalance = Money(minorUnits: 11_231, currency: .byn)
            current.rows.append(another)
        }
        let card = ImportPlanner.proposedAccount(for: old, bank: bank)
        let database = try AppDatabase.inMemory()
        let transactions = GRDBTransactionRepository(database: database)
        let imports = GRDBImportRepository(database: database)
        let first = ImportPlanner.plan(
            statement: old, bank: bank, account: card, isNewAccount: true, existingFingerprints: [],
            existingAccounts: [], earliestTransactionDate: nil, recentTransactions: [], walletName: "Наличные"
        )
        func save(_ plan: ImportPlan) async throws {
            let batch = ImportBatch(
                id: plan.batchID, accountID: card.id, bankName: bank.name, fileName: "test.pdf",
                transactionCount: plan.newTransactions.count, duplicateCount: plan.duplicates,
                createdAccount: plan.isNewAccount
            )
            try await imports.commitImport(
                batch: batch, accounts: plan.accountsToSave, transactions: plan.transactionsToSave,
                links: plan.transferLinks, supersededHolds: plan.supersededHolds, snapshot: plan.snapshot
            )
        }
        func replan(_ file: ParsedStatement) async throws -> ImportPlan {
            var query = TransactionQuery(accountID: card.id)
            query.includeSupersededHolds = file.needsHoldHistory
            let history = try await transactions.transactions(query)
            var accounts = GRDBAccountRepository(database: database).observeAccounts().makeAsyncIterator()
            let account = try #require(try await accounts.next()?.first)
            return ImportPlanner.plan(
                statement: file, bank: bank, account: account, isNewAccount: false,
                existingFingerprints: try await transactions.fingerprints(accountID: account.id),
                existingAccounts: [account], earliestTransactionDate: try await transactions.earliestBookedAt(accountID: account.id),
                recentTransactions: [], accountTransactions: history, walletName: "Наличные"
            )
        }
        try await save(first)
        current.rows[pending].bookedAt.addTimeInterval(shift)
        if !sameName {
            var extra = current.rows[2]
            extra.description = "NEW"
            extra.pageDetail = "NEW"
            if insertBetween { extra.bookedAt.addTimeInterval(-30) }
            current.rows.insert(extra, at: insertBetween ? 2 : 3)
        }
        current.closingBalance = Money(minorUnits: 11_231, currency: .byn)
        if reverse { current.rows.reverse() }
        let second = try await replan(current)
        let holdCount = pending == 0 ? 0 : 1
        let additions = (sameName ? 0 : 1) + holdCount
        #expect(second.newTransactions.count == additions)
        #expect(second.supersededHolds.count == holdCount)
        try await save(second)
        let again = try await replan(current)
        #expect(again.duplicates == 4)
        #expect(again.newTransactions.isEmpty && !again.hasChanges)
        let live = try await transactions.transactions(TransactionQuery(accountID: card.id))
        #expect(live.count == 4 && !live.contains(where: \.isPending))
        let after = first.account.openingBalance.minorUnits + live.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(after == 11_231)
        try await imports.rollback(second.batchID)
        let restored = try await transactions.transactions(TransactionQuery(accountID: card.id))
        #expect(restored.count == old.rows.count && restored.filter(\.isPending).count == holdCount)
        let afterRollback = try await replan(current)
        #expect(afterRollback.newTransactions.count == additions)
        #expect(afterRollback.supersededHolds.count == holdCount)
    }

    @Test("Выписка без видимого переноса сверяет повторяемые строки с отменой")
    func reflowCancellation() throws {
        let bank = BankParsersBY.bnb
        var old = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let current = try parse(fixture(.bnb, .comma), bank: .bnb)
        let account = ImportPlanner.proposedAccount(for: old, bank: bank)
        for index in [1, 2] {
            old.rows[index].description = try #require(old.rows[index].previousPageDescription)
        }
        let first = ImportPlanner.plan(
            statement: old, bank: bank, account: account, isNewAccount: true, existingFingerprints: [],
            existingAccounts: [], earliestTransactionDate: nil, recentTransactions: [], walletName: "Наличные"
        )
        let keys = Set(first.newTransactions.compactMap(\.fingerprint))
        var repeated = current.rows
        repeated.append(contentsOf: Array(repeating: current.rows[2], count: 500))
        let initial = ImportDeduplicator.fingerprints(for: repeated, accountID: account.id)
        var calls = 0
        #expect(throws: CancellationError.self) {
            _ = try ImportDeduplicator.resolve(
                repeated, accountID: account.id, existing: keys, accountHistory: first.newTransactions,
                initial: initial, checkCancellation: {
                    calls += 1
                    if calls == 20 { throw CancellationError() }
                }
            )
        }
        let result = ImportDeduplicator.resolve(
            repeated, accountID: account.id, existing: keys, accountHistory: first.newTransactions, initial: initial
        )
        #expect(result.duplicates.count == 3)
        #expect(result.new.count == 500 && Set(result.new.map(\.fingerprint)).count == 500)
        #expect(result.deferredCount == 0)
    }
}
