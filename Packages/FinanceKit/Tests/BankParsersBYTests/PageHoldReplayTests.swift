import BankParsersBY
import Categorization
import Domain
import Foundation
import Persistence
@testable import StatementImport
import Testing

extension StatementWrapTests {
    /// Каждая загрузка заново читает и активные строки, и архив. Удалённый
    /// холд остаётся в списке отпечатков, но не может быть заменён второй раз.
    private struct History {
        let database: AppDatabase
        let account: Account
        let bank = BankParsersBY.bnb

        init(_ file: ParsedStatement) throws {
            database = try AppDatabase.inMemory()
            account = ImportPlanner.proposedAccount(for: file, bank: bank)
        }

        func plan(_ file: ParsedStatement) async throws -> ImportPlan {
            let transactions = GRDBTransactionRepository(database: database)
            var query = TransactionQuery(accountID: account.id)
            query.includeSupersededHolds = true
            let history = try await transactions.transactions(query)
            var accounts = GRDBAccountRepository(database: database).observeAccounts().makeAsyncIterator()
            let saved = try await accounts.next() ?? []
            return ImportPlanner.plan(
                statement: file, bank: bank, account: saved.first ?? account, isNewAccount: saved.isEmpty,
                existingFingerprints: try await transactions.fingerprints(accountID: account.id),
                existingAccounts: saved, earliestTransactionDate: try await transactions.earliestBookedAt(accountID: account.id),
                recentTransactions: [], accountTransactions: history, walletName: "Наличные"
            )
        }

        func commit(_ plan: ImportPlan) async throws {
            let batch = ImportBatch(
                id: plan.batchID, accountID: account.id, bankName: bank.name, fileName: "sample.pdf",
                transactionCount: plan.newTransactions.count, duplicateCount: plan.duplicates,
                createdAccount: plan.isNewAccount
            )
            try await GRDBImportRepository(database: database).commitImport(
                batch: batch, accounts: plan.accountsToSave, transactions: plan.transactionsToSave,
                links: plan.transferLinks, supersededHolds: plan.supersededHolds, snapshot: plan.snapshot
            )
        }
    }

    /// На третьей странице «BANK» завершает зачисление EAST. В прежнем
    /// разборе оно давало следующей покупке имя её настоящего соседа.
    private func bankAndShop(incomingHold: Bool) throws -> ParsedStatement {
        var pdf = fixture(.bnb, .pageWrap)
        for i in pdf.pages[0].indices where pdf.pages[0][i].text == "112.32 BYN" {
            pdf.pages[0][i].text = "42.37 BYN"
        }
        let template = pdf.pages[2].filter { $0.y >= 120 && $0.y < 150 }
        pdf.pages[2].removeAll { $0.y >= 90 }
        pdf.text("BANK", x: 263, y: 90)
        for bank in [false, true] {
            for var item in template {
                switch item.x {
                case 55 where incomingHold: item.text = "В обработке"
                case 82 where incomingHold: continue
                case 263 where item.y == 130: continue
                case 263: item.text = bank ? "BANK LUNA" : "LUNA"
                case 325: item.text = "-34.98"
                case 379: item.text = "- 34.98"
                case 416: item.text = bank ? "42.37" : "77.35"
                case 513: item.text = bank ? "5999" : "-"
                default: break
                }
                if bank { item.y += 40 }
                pdf.pages[2].append(item)
            }
        }
        pdf.text("3/3", x: 538, y: 826)
        let file = try parse(pdf, bank: .bnb)
        try #require(file.rows.count == 4)
        let shop = file.rows[2]
        let bank = file.rows[3]
        try #require(file.rows[1].description == "EAST BANK")
        try #require(shop.description == "LUNA" && shop.previousPageDescription == bank.description)
        try #require(bank.description == "BANK LUNA" && bank.mcc == 5999 && shop.mcc == nil)
        try #require(bank.bookedAt == shop.bookedAt && bank.amount == shop.amount)
        try #require(bank.isPending == incomingHold && shop.isPending == incomingHold)
        return file
    }

    @Test("Слово со стыка страниц не забирает точную пару другого продавца в обоих порядках импорта",
          arguments: [false, true], [false, true])
    func pageMerchantCollision(incomingHold: Bool, reverse: Bool) async throws {
        var file = try bankAndShop(incomingHold: incomingHold)
        let history = try History(file)
        var credit = file.rows[1]
        credit.description = "EAST"
        var prior = file.rows[3]
        prior.isPending.toggle()
        let old = ParsedStatement(accountHint: file.accountHint, rows: [file.rows[0], credit, prior])
        var first = try await history.plan(old)
        let index = try #require(first.newTransactions.firstIndex { $0.merchantRaw == prior.description })
        let group = try #require(UncategorizedReview.groups([first.newTransactions[index]]).first)
        let gifts = FinanceCategory.systemID(for: "gifts")
        let answer = UncategorizedReview.assign(group, to: gifts, always: true, rules: [])
        first.newTransactions[index] = try #require(answer.updated.first)
        first.newTransactions[index].note = "Только банку"
        let bank = first.newTransactions[index]
        try #require(bank.categoryEvidence?.userConfirmed == true)
        try await history.commit(first)

        if reverse { file.rows.reverse() }
        let plan = try await history.plan(file)
        #expect(plan.statement.warnings == file.warnings)
        #expect(plan.duplicates == (incomingHold ? 3 : 2))
        let shop = try #require(plan.newTransactions.first { $0.merchantRaw == "LUNA" })
        #expect(shop.note.isEmpty)
        #expect(!shop.hasUserCategoryDecision && shop.historyMCC == nil)
        #expect(shop.isPending == incomingHold)
        if incomingHold {
            #expect(plan.newTransactions.count == 1)
            #expect(plan.replacedHolds.isEmpty)
        } else {
            let exact = try #require(plan.newTransactions.first { $0.merchantRaw == bank.merchantRaw })
            #expect(plan.replacedHolds.map(\.id) == [bank.id])
            #expect(exact.note == bank.note)
            #expect(exact.categoryEvidence == bank.categoryEvidence && exact.historyMCC == 5999)
        }
        try await history.commit(plan)
        let repeated = try await history.plan(file)
        #expect(repeated.duplicates == 4)
        #expect(!repeated.hasChanges && repeated.statement.warnings == file.warnings)
    }

    @Test("Неизвестный MCC второго холда не подтверждает перенос решения на другого продавца",
          arguments: [false, true], [false, true])
    func pageMerchantWithoutSecondCode(reverse: Bool, unknownFirst: Bool) async throws {
        var file = try bankAndShop(incomingHold: false)
        let history = try History(file)
        var credit = file.rows[1]
        credit.description = "EAST"
        var bank = file.rows[3]
        bank.isPending = true
        var other = bank
        other.mcc = nil
        file.rows[2].mcc = 5999
        file.rows[3].mcc = nil
        let holds = unknownFirst ? [other, bank] : [bank, other]
        let previous = ParsedStatement(accountHint: file.accountHint, rows: [file.rows[0], credit] + holds)
        var old = try await history.plan(previous)
        let i = try #require(old.newTransactions.firstIndex { $0.mcc == 5999 && $0.isPending })
        let group = try #require(UncategorizedReview.groups([old.newTransactions[i]]).first)
        let gifts = FinanceCategory.systemID(for: "gifts")
        let answer = UncategorizedReview.assign(group, to: gifts, always: true, rules: [])
        old.newTransactions[i] = try #require(answer.updated.first)
        old.newTransactions[i].note = "Только банку"
        try #require(old.newTransactions[i].categoryEvidence?.userConfirmed == true)
        try await history.commit(old)

        if reverse { file.rows.reverse() }
        let plan = try await history.plan(file)
        let direct = try #require(plan.newTransactions.first { $0.merchantRaw == bank.description })
        #expect(plan.newTransactions.count == 1)
        #expect(plan.replacedHolds.map(\.id) == [old.newTransactions[2].id])
        #expect(direct.note == old.newTransactions[2].note)
        #expect(direct.categoryEvidence == old.newTransactions[2].categoryEvidence)
        #expect(plan.statement.warnings.last?.reason == .deferredTransactions(count: 1))
        try await history.commit(plan)
        let repeated = try await history.plan(file)
        #expect(repeated.duplicates == 3 && !repeated.hasChanges)
        let saved = try await GRDBTransactionRepository(database: history.database).transactions(TransactionQuery())
        let confirmed = saved.filter { $0.categoryEvidence?.userConfirmed == true }
        #expect(confirmed.count == 1 && confirmed.first?.merchantRaw == bank.description)
    }

    @Test("Серия прямых пар сохраняет свои заметки, лишняя покупка и чужой MCC не меняют соответствие",
          arguments: [false, true], [false, true])
    func pageMerchantSeries(incomingHold: Bool, reverse: Bool) async throws {
        for distinctTime in [false, true] {
            var file = try bankAndShop(incomingHold: incomingHold)
            let history = try History(file)
            var credit = file.rows[1]
            credit.description = "EAST"
            var first = file.rows[3]
            first.isPending.toggle()
            var second = first
            second.mcc = 5812
            if distinctTime { second.bookedAt.addTimeInterval(-480) }
            let old = ParsedStatement(accountHint: file.accountHint, rows: [file.rows[0], credit, first, second])
            var initial = try await history.plan(old)
            for i in initial.newTransactions.indices where initial.newTransactions[i].merchantRaw == first.description {
                initial.newTransactions[i].note = initial.newTransactions[i].mcc == 5999 ? "Банк" : "Сосед"
            }
            try await history.commit(initial)

            if distinctTime {
                // У старой покупки другой MCC и время, она не участвует в этой выписке.
                file.rows[2].mcc = 5411
            } else {
                second.isPending.toggle()
                file.rows.append(second)
                var third = second
                third.mcc = 5912
                file.rows.append(third)
            }
            if reverse { file.rows = Array(file.rows.dropFirst(3)) + file.rows.prefix(3) }
            let plan = try await history.plan(file)
            let shop = try #require(plan.newTransactions.first { $0.merchantRaw == "LUNA" })
            #expect(shop.note.isEmpty)
            #expect(plan.statement.warnings == file.warnings)
            let neighbors = plan.newTransactions.filter { $0.merchantRaw == first.description }
            if incomingHold {
                #expect(neighbors.count == (distinctTime ? 0 : 1))
            } else {
                #expect(neighbors.first { $0.mcc == 5999 }?.note == "Банк")
                #expect(plan.replacedHolds.count == (distinctTime ? 1 : 2))
                if !distinctTime { #expect(neighbors.first { $0.mcc == 5812 }?.note == "Сосед") }
            }
            if !distinctTime { #expect(neighbors.first { $0.mcc == 5912 }?.note == "") }
            try await history.commit(plan)
            let replay = try await history.plan(file)
            #expect(replay.duplicates == file.rows.count)
            #expect(replay.statement.warnings == file.warnings)
            #expect(!replay.hasChanges)
        }
    }

    @Test("Похожий платёж без отличительного MCC не освобождает занятую прямую пару",
          arguments: [false, true], [false, true])
    func pageMerchantAmbiguity(incomingHold: Bool, reverse: Bool) async throws {
        for ownMatch in [false, true] {
            try await checkAmbiguity(incomingHold: incomingHold, reverse: reverse, ownMatch: ownMatch)
        }
    }

    private func checkAmbiguity(incomingHold: Bool, reverse: Bool, ownMatch: Bool) async throws {
        var file = try bankAndShop(incomingHold: incomingHold)
        let history = try History(file)
        var credit = file.rows[1]
        credit.description = "EAST"
        var direct = file.rows[3]
        direct.isPending.toggle()
        var earlier = direct
        earlier.bookedAt.addTimeInterval(-480)
        var old = ParsedStatement(accountHint: file.accountHint, rows: [file.rows[0], credit, direct, earlier])
        if ownMatch {
            var shop = file.rows[2]
            shop.isPending.toggle()
            shop.mcc = 5411
            old.rows.append(shop)
        }
        var first = try await history.plan(old)
        let matches = first.newTransactions.indices.filter { first.newTransactions[$0].bookedAt == direct.bookedAt }
        for index in matches { first.newTransactions[index].note = first.newTransactions[index].merchantRaw }
        let exactIDs = Set(matches.map { first.newTransactions[$0].id })
        try await history.commit(first)
        if reverse { file.rows.reverse() }
        let plan = try await history.plan(file)
        if incomingHold {
            #expect(plan.newTransactions.isEmpty)
        } else {
            #expect(Set(plan.replacedHolds.map(\.id)) == exactIDs)
            #expect(plan.newTransactions.allSatisfy { $0.note == $0.merchantRaw })
        }
        if ownMatch {
            #expect(plan.statement.warnings == file.warnings)
        } else {
            #expect(plan.statement.warnings.last?.reason == .deferredTransactions(count: 1))
        }
        if plan.hasChanges { try await history.commit(plan) }
        let repeated = try await history.plan(file)
        #expect(repeated.statement.warnings == plan.statement.warnings)
        #expect(repeated.duplicates == (ownMatch ? 4 : 3))
        #expect(!repeated.hasChanges)
    }

    @Test("Повтор точного проведения с архивом не задерживает соседа или независимую покупку",
          arguments: [false, true], [nil, 5411] as [Int?])
    func pageDirectReplay(reverse: Bool, code: Int?) async throws {
        var file = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let history = try History(file)
        file.rows[2].amount = Money(minorUnits: -3498, currency: .byn)
        file.rows[2].originalAmount = nil
        var direct = file.rows[2]
        direct.isPending = true
        direct.mcc = code
        var earlier = direct
        earlier.description = try #require(direct.previousPageDescription)
        earlier.mcc = nil
        earlier.bookedAt.addTimeInterval(-3600)
        var credit = file.rows[1]
        credit.description = "EAST"
        var nova = ParsedRow(bookedAt: direct.bookedAt, amount: Money(minorUnits: -700, currency: .byn),
                             description: "NOVA", isPending: true)
        let old = ParsedStatement(accountHint: file.accountHint, rows: [file.rows[0], credit, earlier, direct, nova])
        let first = try await history.plan(old)
        try await history.commit(first)
        let exact = try #require(first.newTransactions.first { $0.merchantRaw == direct.description })
        let separate = try #require(first.newTransactions.first { $0.merchantRaw == nova.description })
        if reverse { file.rows.reverse() }
        let posted = try await history.plan(file)
        try #require(posted.replacedHolds.map(\.id) == [exact.id])
        try #require(posted.duplicates == 2 && posted.statement.warnings.isEmpty)
        try await history.commit(posted)

        let replay = try await history.plan(file)
        #expect(replay.duplicates == 3)
        #expect(replay.statement.warnings.isEmpty && !replay.hasChanges)
        nova.isPending = false
        nova.bookedAt.addTimeInterval(480)
        file.rows.append(nova)
        let extra = try await history.plan(file)
        #expect(extra.duplicates == 3)
        #expect(extra.statement.warnings.isEmpty)
        #expect(extra.newTransactions.map(\.merchantRaw) == [nova.description])
        #expect(extra.replacedHolds.map(\.id) == [separate.id])
    }
}
