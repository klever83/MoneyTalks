import BankParsersBY
import Domain
import Foundation
import Persistence
@testable import StatementImport
import Testing

@Suite("Беларусбанк · центрированное «Место» на границе листов")
struct CenteredPlaceTests {
    typealias Fixture = BelarusbankParserTests
    static let place = ["LUNA", "CITY-NORTH", "SECTOR-R"]
    static let rows = [
        Fixture.Row(performed: ("11.10.2026", "12:18"), posted: ("12.10.2026", "11:00"),
                    place: place, amount: "12.00", accountAmount: "12.00", balance: "88.00"),
        Fixture.Row(performed: ("13.10.2026", "10:14"), posted: ("14.10.2026", "11:00"),
                    place: place, amount: "17.00", accountAmount: "17.00", balance: "71.00"),
    ]

    /// Шаг строк «Места» 8 пт, дата и время симметричны относительно суммы.
    static func pdf(split: Bool, rows: [Fixture.Row] = rows, closing: String = "71.00") -> PDFFixture {
        var pdf = Fixture.statement(rows: rows, pageBreakAfter: split ? 0 : nil, opening: "100.00", closing: closing)
        for page in pdf.pages.indices {
            let start: CGFloat = page == 0 ? 360 : 100
            for index in pdf.pages[page].indices {
                let item = pdf.pages[page][index]
                guard item.y >= start - 6 else { continue }
                let original = start + ((item.y - start) / 30).rounded() * 30
                let center: CGFloat = page == 0 && split ? 793 : original
                let scale: CGFloat = item.x == 300 ? 4 : 2
                pdf.pages[page][index].y = center + (item.y - original) * scale / 3
            }
        }
        return pdf
    }

    let card = Account(name: "Тест", kind: .card, currency: .byn, bankID: BankParsersBY.belarusbank.id,
                       openingBalance: Money(minorUnits: 10_000, currency: .byn))

    func plan(
        _ statement: ParsedStatement, _ history: [FinanceTransaction] = [], account: Account? = nil
    ) -> ImportPlan {
        let card = account ?? self.card
        return ImportPlanner.plan(
            statement: statement, bank: BelarusbankParser().bank, account: card, isNewAccount: false,
            existingFingerprints: Set(history.compactMap(\.fingerprint)), existingAccounts: [card],
            earliestTransactionDate: history.map(\.bookedAt).min(), recentTransactions: history,
            accountTransactions: history, walletName: "Наличные"
        )
    }

    @Test("Повтор на одном и двух листах в обоих порядках сохраняет 71 BYN")
    func roundTrip() throws {
        let split = try Fixture.parse(Self.pdf(split: true))
        let joined = try Fixture.parse(Self.pdf(split: false))
        let full = "Оплата товаров и услуг LUNA CITY-NORTH SECTOR-R"
        for (first, next) in [(split, joined), (joined, split)] {
            #expect(first.rows.map(\.description) == [full, full])
            let saved = plan(first).newTransactions
            #expect(saved.count == 2)
            #expect(saved.map(\.amount.minorUnits) == [-1_200, -1_700])
            #expect(first.warnings.isEmpty)
            var history = saved
            for file in [next, first, next] {
                let repeated = plan(file, history)
                #expect(repeated.duplicates == 2)
                #expect(repeated.newTransactions.count == 0)
                #expect(repeated.statement.warnings.isEmpty)
                history += repeated.newTransactions
                let total = history.reduce(repeated.account.openingBalance.minorUnits) { $0 + $1.amount.minorUnits }
                #expect(total == 7_100)
            }
        }
    }

    /// Воспроизводим результат прежнего парсера реальным PDF без верхней строки.
    func legacy(rows: [Fixture.Row] = rows) throws -> ParsedStatement {
        var pdf = Self.pdf(split: true, rows: rows)
        pdf.pages[1].removeAll { $0.x == 300 && $0.y == 92 }
        let old = try Fixture.parse(pdf)
        try #require(old.rows.last?.description == "Оплата товаров и услуг CITY-NORTH SECTOR-R")
        return old
    }

    @Test("Старое укороченное описание требует сверки даже на одном листе")
    func legacyReplay() throws {
        let saved = plan(try legacy()).newTransactions
        for split in [false, true] {
            let current = try Fixture.parse(Self.pdf(split: split))
            let again = plan(current, saved)
            #expect(again.duplicates == 1)
            #expect(again.newTransactions.count == 0)
            #expect(again.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
            #expect(!again.hasChanges)
        }
    }

    @Test("После удаления и без истории файла одного старого ключа хватает только для отсрочки")
    func keysOnly() throws {
        var saved = plan(try legacy()).newTransactions
        try #require(saved.count == 2)
        saved[1].deletedAt = .now
        saved[1].importBatchID = nil
        let keys = Set(saved.compactMap(\.fingerprint))
        let file = try Fixture.parse(Self.pdf(split: false))
        for history in [saved, []] {
            let again = ImportPlanner.plan(
                statement: file, bank: BankParsersBY.belarusbank, account: card, isNewAccount: false,
                existingFingerprints: keys, existingAccounts: [card], earliestTransactionDate: saved[0].bookedAt,
                recentTransactions: [], accountTransactions: history, walletName: "Наличные"
            )
            #expect(again.duplicates == 1)
            #expect(again.newTransactions.count == 0)
            #expect(again.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
            #expect(again.proposedOpeningBalance == nil)
        }
    }

    @Test("Две разные исходные суммы при одной сумме в BYN различают покупки")
    func originalAmount() throws {
        var rows = Self.rows
        for i in rows.indices { rows[i].currency = "USD" }
        rows[1].amount = "5.00"
        let saved = plan(try legacy(rows: rows)).newTransactions
        rows[1].amount = "6.00"
        let current = try Fixture.parse(Self.pdf(split: true, rows: rows))
        let fresh = plan(current, saved)
        #expect(fresh.duplicates == 1)
        #expect(fresh.statement.warnings.isEmpty)
        #expect(fresh.newTransactions.map(\.amount.minorUnits) == [-1_700])
        #expect(fresh.newTransactions.first?.originalAmount == Money(minorUnits: -600, currency: .usd))
    }

    @Test("Сдвиг таблицы целиком и пробел в первой строке не меняют покупку")
    func shift() throws {
        var rows = Self.rows
        for i in rows.indices { rows[i].place[0] = "BLUE LUNA" }
        var pdf = Self.pdf(split: true, rows: rows)
        for i in pdf.pages[1].indices { pdf.pages[1][i].y += 23 }
        let fresh = try Fixture.parse(pdf)
        let full = "Оплата товаров и услуг BLUE LUNA CITY-NORTH SECTOR-R"
        #expect(fresh.rows.map(\.description) == [full, full])
        #expect(fresh.warnings.isEmpty)
        let again = plan(fresh, plan(try legacy(rows: rows)).newTransactions)
        #expect(again.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
        #expect(again.newTransactions.count == 0)
    }

    enum Difference: CaseIterable {
        case top, middle, bottom, order, type, currency, direction, mcc, noMCC, extraColumn
        case dateHeight, amountHeight, placeHeight, extraLine, missingBottom, missingPage, pageNumber
        case longerName, previousName, number
    }

    @Test("Неполное совпадение не доказывает принадлежность верхней строки", arguments: Difference.allCases)
    func ambiguous(_ difference: Difference) throws {
        var pdf = Self.pdf(split: true)
        func change(_ text: String, to replacement: String? = nil, shift: CGFloat = 0) throws {
            let i = try #require(pdf.pages[1].firstIndex { $0.text == text && $0.y >= 92 })
            if let replacement { pdf.pages[1][i].text = replacement }
            pdf.pages[1][i].y += shift
        }
        switch difference {
        case .top: try change("LUNA", to: "NOVA")
        case .middle: try change("CITY-NORTH", to: "CITY-SOUTH")
        case .bottom: try change("SECTOR-R", to: "SECTOR-S")
        case .order:
            try change("CITY-NORTH", shift: 8)
            try change("SECTOR-R", shift: -8)
        case .type: try change("Оплата товаров и услуг", to: "Покупка")
        case .currency: try change("BYN", to: "USD")
        case .direction: try change("Расход", to: "Приход")
        case .mcc: try change("5411", to: "5912")
        case .noMCC: pdf.pages[1].removeAll { $0.text == "5411" }
        case .extraColumn: pdf.text("Карта", x: 30, y: 92)
        case .dateHeight: try change("13.10.2026", shift: -1.5)
        case .amountHeight: try change("17.00", shift: 2)
        case .placeHeight: try change("LUNA", shift: -3)
        case .extraLine: pdf.text("EXTRA", x: 300, y: 116)
        case .missingBottom: pdf.pages[1].removeAll { $0.text == "SECTOR-R" }
        case .longerName: pdf.text("Другое", x: 181, y: 116)
        case .previousName: pdf.pages[0].append(.init(text: "Другое", x: 181, y: 777))
        case .number:
            try change("LUNA", to: "1234")
            let i = try #require(pdf.pages[0].firstIndex { $0.text == "LUNA" })
            pdf.pages[0][i].text = "1234"
        case .missingPage: pdf.pages.insert([], at: 1)
        case .pageNumber:
            pdf.pages[0].append(.init(text: "1/3", x: 24, y: 826))
            pdf.text("3/3", x: 24, y: 826)
        }
        let parsed = try Fixture.parse(pdf)
        try #require(parsed.rows.count == 2)
        let first = difference == .number ? "1234 CITY-NORTH SECTOR-R" : "LUNA CITY-NORTH SECTOR-R"
        #expect(parsed.rows[0].pageDetail == first)
        let detail = try #require(parsed.rows[1].pageDetail)
        #expect(!detail.contains("LUNA"))
        #expect(!detail.contains("NOVA"))
        #expect(!detail.contains("1234"))
        let warning = ParseWarning.Reason.unassignedFragment(page: pdf.pages.count)
        #expect(parsed.warnings.map(\.reason).contains(warning))
    }

    @Test("Отдельное продолжение над следующей двухстрочной покупкой остаётся у предыдущей")
    func continuation() throws {
        var rows = Self.rows
        rows[1].place = ["ORBIT", "EAST"]
        var pdf = Self.pdf(split: true, rows: rows)
        for i in pdf.pages[1].indices where pdf.pages[1][i].y >= 92 { pdf.pages[1][i].y += 36 }
        pdf.text("DEPT", x: 300, y: 92)
        let statement = try Fixture.parse(pdf)
        #expect(statement.rows.map(\.pageDetail) == ["LUNA CITY-NORTH SECTOR-R DEPT", "ORBIT EAST"])
        #expect(statement.warnings.isEmpty)
    }

    @Test("Неточные рамки с любой стороны стыка не подтверждают название", arguments: [0, 1])
    func uncertainCoordinates(_ page: Int) throws {
        var layout = try PDFStatementReader.layout(from: Self.pdf(split: true).data())
        layout.pages[page].uncertainWords = 1
        let file = StatementDocument(fileName: "Тест.pdf", format: .pdf, content: .layout(layout))
        let statement = try BelarusbankParser().parse(file)
        #expect(statement.rows.last?.pageDetail == "CITY-NORTH SECTOR-R")
        #expect(statement.warnings.map(\.reason).contains(.unassignedFragment(page: 2)))
    }

    @Test("Цифры над датой остаются спорной частью суммы")
    func mixedAmount() throws {
        var pdf = Self.pdf(split: true)
        pdf.text("4", x: 512, y: 92, .right)
        let parsed = try Fixture.parse(pdf)
        #expect(parsed.rows.isEmpty)
        #expect(parsed.warnings.map(\.reason).contains(.unassignedAmount(page: 2)))
    }

    @Test("Две одинаковые покупки и третья новая сохраняют разные номера", arguments: [false, true])
    func repeated(_ split: Bool) throws {
        var rows = [Self.rows[0], Self.rows[0], Self.rows[0]]
        rows[1].balance = "76.00"
        rows[2].balance = "64.00"
        let first = try Fixture.parse(Self.pdf(split: split, rows: Array(rows.prefix(2)), closing: "76.00"))
        let more = try Fixture.parse(Self.pdf(split: !split, rows: rows, closing: "64.00"))
        let saved = plan(first).newTransactions
        #expect(Set(saved.compactMap(\.fingerprint)).count == 2)
        let extended = plan(more, saved)
        #expect(extended.duplicates == 2)
        #expect(extended.newTransactions.count == 1)
        #expect(extended.statement.warnings.isEmpty)
        let history = saved + extended.newTransactions
        #expect(Set(history.compactMap(\.fingerprint)).count == 3)
        let repeated = plan(more, history)
        #expect(repeated.duplicates == 3)
        #expect(repeated.newTransactions.count == 0)
    }

    @Test("Выписка без верхней строки после полного импорта требует сверки")
    func lostTop() throws {
        let saved = plan(try Fixture.parse(Self.pdf(split: false))).newTransactions
        let again = plan(try legacy(), saved)
        #expect(again.duplicates == 1)
        #expect(again.newTransactions.count == 0)
        #expect(again.statement.warnings.map(\.reason).contains(.deferredTransactions(count: 1)))
    }

    @Test("Другое место, код, наименование, время или сумма отличают новую покупку")
    func independent() throws {
        let saved = plan(try legacy()).newTransactions
        let second = Self.rows[1]
        var candidates = Array(repeating: second, count: 6)
        candidates[0].place[1] = "CITY-SOUTH"
        candidates[1].place[2] = "SECTOR-P"
        candidates[2].mcc = "5912"
        candidates[3].name = ["Оплата"]
        candidates[4].performed.time = "10:15"
        candidates[5].amount = "18.00"
        candidates[5].accountAmount = "18.00"
        candidates[5].balance = "70.00"
        for row in candidates {
            let pdf = Self.pdf(split: false, rows: [Self.rows[0], row], closing: row.balance)
            let current = try Fixture.parse(pdf)
            let fresh = plan(current, saved)
            #expect(fresh.duplicates == 1)
            #expect(fresh.statement.warnings.isEmpty)
            #expect(fresh.newTransactions.map(\.merchantRaw) == [current.rows[1].description])
            #expect(fresh.newTransactions.map(\.amount) == [current.rows[1].amount])
            let repeated = plan(current, saved + fresh.newTransactions)
            #expect(repeated.duplicates == 2)
            #expect(repeated.newTransactions.count == 0)
        }
    }

    @Test("Изменённое описание не наследует вариант сверки прежнего места")
    func changedDescription() throws {
        let saved = plan(try legacy()).newTransactions
        var file = try Fixture.parse(Self.pdf(split: false))
        var another = try #require(file.rows.last)
        another.description = "Оплата товаров и услуг ORBIT EAST"
        another.pageDetail = "ORBIT EAST"
        file.rows.append(another)
        file.closingBalance = Money(minorUnits: 5_400, currency: .byn)
        let next = plan(file, saved)
        #expect(next.duplicates == 1)
        #expect(next.newTransactions.map(\.merchantRaw) == [another.description])
        #expect(next.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
    }

    @Test("Разные первые строки полного места различают две покупки с одинаковым окончанием")
    func distinctPrefixes() throws {
        let saved = plan(try Fixture.parse(Self.pdf(split: true))).newTransactions
        var rows = Self.rows
        rows[1].place[0] = "NOVA"
        let file = try Fixture.parse(Self.pdf(split: false, rows: rows))
        let next = plan(file, saved)
        #expect(next.duplicates == 1)
        #expect(next.newTransactions.map(\.merchantRaw) == ["Оплата товаров и услуг NOVA CITY-NORTH SECTOR-R"])
        #expect(next.statement.warnings.isEmpty)
    }

    @Test("Прямой повтор короткого названия занимает ровно один номер", arguments: [false, true])
    func occupiedShortName(_ anotherShort: Bool) throws {
        var short = Self.rows[1]
        short.place.removeFirst()
        var old = [Self.rows[0], short]
        if anotherShort {
            short.balance = "54.00"
            old.append(short)
        }
        let saved = plan(try Fixture.parse(Self.pdf(split: false, rows: old, closing: short.balance))).newTransactions
        short.balance = "54.00"
        let current = try Fixture.parse(Self.pdf(split: false, rows: Self.rows + [short], closing: "54.00"))
        let next = plan(current, saved)
        #expect(next.duplicates == 2)
        if anotherShort {
            #expect(next.newTransactions.count == 0)
            #expect(next.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
        } else {
            #expect(next.newTransactions.map(\.merchantRaw) == [current.rows[1].description])
            #expect(next.statement.warnings.isEmpty)
        }
    }

    @Test("Другой MCC при тех же сумме и названии не занимает спорный повтор", arguments: [false, true])
    func repeatedCodes(short: Bool) throws {
        let saved = plan(try legacy()).newTransactions
        var extra = Self.rows[1]
        if short { extra.place.removeFirst() }
        extra.mcc = "5912"
        extra.balance = "54.00"
        let file = try Fixture.parse(Self.pdf(split: false, rows: Self.rows + [extra], closing: extra.balance))
        let next = plan(file, saved)
        #expect(next.duplicates == 1)
        #expect(next.newTransactions.map(\.mcc) == [5912])
        #expect(next.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
        var reversed = file
        reversed.rows.reverse()
        let after = saved + next.newTransactions
        let again = plan(reversed, after)
        #expect(again.duplicates == 2)
        #expect(again.newTransactions.count == 0)
        #expect(again.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
        extra.balance = "83.00"
        let separate = try Fixture.parse(Self.pdf(split: false, rows: [extra], closing: extra.balance))
        let single = plan(separate, after)
        #expect(single.duplicates == 1)
        #expect(single.newTransactions.count == 0)
    }

    @Test("При записи и откате меняется только новая независимая покупка", arguments: [false, true])
    func storage(truncated: Bool) async throws {
        let database = try AppDatabase.inMemory()
        let accounts = GRDBAccountRepository(database: database)
        let transactions = GRDBTransactionRepository(database: database)
        let imports = GRDBImportRepository(database: database)
        try await accounts.save(card)
        var stream = accounts.observeAccounts().makeAsyncIterator()
        let account = try #require(try await stream.next()?.first)

        func save(_ plan: ImportPlan) async throws {
            let batch = ImportBatch(
                id: plan.batchID, accountID: account.id, bankName: plan.bank.name, fileName: "Тест.pdf",
                period: plan.statement.period, transactionCount: plan.newTransactions.count, duplicateCount: plan.duplicates
            )
            try await imports.commitImport(
                batch: batch, accounts: plan.accountsToSave, transactions: plan.transactionsToSave,
                links: plan.transferLinks, supersededHolds: plan.supersededHolds, snapshot: plan.snapshot
            )
        }
        func history() async throws -> [FinanceTransaction] {
            try await transactions.transactions(TransactionQuery(accountID: account.id))
        }
        func balance() async throws -> Int64? {
            var stream = accounts.observeBalances().makeAsyncIterator()
            return try await stream.next()?[account.id]?.minorUnits
        }

        let first = try truncated ? legacy() : Fixture.parse(Self.pdf(split: true))
        try await save(plan(first, account: account))
        let initial = try await history()
        var purchase = try #require(initial.first { $0.amount.minorUnits == -1_700 })
        purchase.note = "Вручную"
        purchase.categoryLocked = true
        purchase.transferDeclined = true
        try await transactions.save([purchase])
        let saved = try await history()
        let keys = try await transactions.fingerprints(accountID: account.id)
        let initialBalance = try await balance()
        #expect(initialBalance == 7_100)

        var extra = Self.rows[1]
        extra.place = ["ORBIT", "CITY-SOUTH", "SECTOR-R"]
        extra.balance = "54.00"
        let file = try Fixture.parse(Self.pdf(split: false, rows: Self.rows + [extra], closing: extra.balance))
        let next = plan(file, saved, account: account)
        let duplicates = truncated ? 1 : 2
        let warnings: [ParseWarning.Reason] = truncated ? [.deferredTransactions(count: 1)] : []
        #expect(next.duplicates == duplicates)
        #expect(next.statement.warnings.map(\.reason) == warnings)
        #expect(next.newTransactions.map(\.merchantRaw) == ["Оплата товаров и услуг ORBIT CITY-SOUTH SECTOR-R"])
        #expect(next.newTransactions.first?.note == "")
        #expect(next.newTransactions.first?.transferDeclined == false)
        #expect(next.newTransactions.first?.categoryLocked == false)
        #expect(next.proposedOpeningBalance == nil)
        #expect(next.updatedTransactions.isEmpty)
        try await save(next)

        let after = try await history()
        #expect(after.count == 3)
        #expect(Set(saved).isSubset(of: Set(after)))
        let newBalance = try await balance()
        #expect(newBalance == 5_400)
        let repeated = plan(file, after, account: account)
        #expect(repeated.duplicates == duplicates + 1)
        #expect(repeated.newTransactions.count == 0)
        #expect(repeated.statement.warnings.map(\.reason) == warnings)

        try await imports.rollback(next.batchID)
        let restored = try await history()
        let restoredKeys = try await transactions.fingerprints(accountID: account.id)
        #expect(restoredKeys == keys)
        #expect(Set(restored) == Set(saved))
        let finalBalance = try await balance()
        #expect(finalBalance == 7_100)
        let reloaded = plan(file, restored, account: account)
        #expect(reloaded.newTransactions.map(\.id) == next.newTransactions.map(\.id))
        #expect(reloaded.statement.warnings.map(\.reason) == warnings)
    }
}
