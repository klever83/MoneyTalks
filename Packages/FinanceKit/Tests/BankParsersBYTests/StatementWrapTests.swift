import BankParsersBY
import Categorization
import Domain
import Foundation
@testable import StatementImport
import Testing

@Suite("PDF банков • переносы описаний и сумм")
struct StatementWrapTests {
    enum Bank: String, CaseIterable {
        case alfabank, bnb, belarusbank, belinvestbank
    }

    enum Variant: CaseIterable {
        case pageWrap, comma, thousands, amountWrap
    }

    // В середине — зачисление, по краям — покупки. Белинвестбанк печатает их в обратном порядке.
    private func fixture(_ bank: Bank, _ variant: Variant) -> PDFFixture {
        let big = variant == .thousands
        let credit = big ? "1 234.56" : "12.34"
        let closing = big ? "1334.54" : "112.32"
        var pdf: PDFFixture
        var header: [PDFFixture.Item] = []
        switch bank {
        case .alfabank:
            pdf = AlfabankParserTests.statement(closing: closing)
            header = pdf.pages[1].filter { $0.y < 79 }
            pdf.pages = [pdf.pages[0].filter { $0.y < 616 }]
        case .bnb:
            pdf = BNBBankParserTests.statement(opening: "100.00", closing: closing)
            header = pdf.pages[2].filter { $0.y < 90 }
            pdf.pages = [pdf.pages[0], pdf.pages[1].filter { $0.y < 169 }]
        case .belarusbank:
            pdf = BelarusbankParserTests.statement(rows: [], opening: "100.00", closing: closing)
            header = pdf.pages[0].filter { $0.y >= 290 }
            for i in header.indices { header[i].y -= 260 }
        case .belinvestbank:
            pdf = BelinvestbankParserTests.card()
            pdf.pages = [pdf.pages[0].filter { $0.y < 236 }]
        }
        if variant == .comma, bank == .alfabank || bank == .belarusbank {
            for i in pdf.pages[0].indices where pdf.pages[0][i].text.contains("периода") {
                pdf.pages[0][i].text = pdf.pages[0][i].text.replacingOccurrences(of: ".", with: ",")
            }
        }

        for i in 0...2 {
            let index = bank == .belinvestbank ? 2 - i : i
            let debit = index != 1
            let split = !debit && variant == .pageWrap
            let wrap = !debit && variant == .amountWrap
            let day = ["01.10.2026", "02.10.2026", "03.10.2026"][index]
            let iso = ["2026-11-01", "2026-11-02", "2026-11-03"][index]
            let time = ["23:59:59", "00:00:00", "00:00:01"][index]
            let label = ["NORTH", "EAST", "SOUTH"][index]
            let tail = "PART-\(label)"
            let sign = debit ? "-" : ""
            let value = debit ? "0.01" : (variant == .comma ? "12,34" : credit)
            let balance = ["99.99", big ? "1334.55" : "112.33", closing][index]
            let page2 = i == 2
            let line = CGFloat(page2 ? 0 : i)
            if page2 {
                switch bank {
                case .bnb: pdf.text("2/3", x: 538, y: 826)
                case .alfabank: pdf.text("1 / 2", x: 36, y: 752)
                case .belinvestbank: pdf.text("Стр. 1", x: 545, y: 809)
                case .belarusbank: break
                }
                pdf.pages.append(header)
                if variant == .pageWrap {
                    switch bank {
                    case .bnb: pdf.text("PART-EAST", x: 263, y: 90)
                    case .alfabank: pdf.text("PART-EAST", x: 90, y: 79)
                    case .belarusbank: pdf.text("PART-EAST", x: 300, y: 94)
                    case .belinvestbank: pdf.text("PART-EAST", x: 286, y: 31)
                    }
                }
            }
            switch bank {
            case .bnb:
                let y: CGFloat = split ? 769 : (page2 ? 120 : 169) + line * 36
                pdf.text(day + " 12:00:", x: 55, y: y)
                pdf.text("00", x: 82, y: y + 10)
                pdf.text(day, x: 124, y: y)
                pdf.text(time, x: 129, y: y + 10)
                pdf.text("Безналичная оплата", x: 173, y: y)
                pdf.text(label, x: 263, y: y)
                if !split { pdf.text(tail, x: 263, y: y + 10) }
                pdf.text(sign + value, x: 325, y: y)
                pdf.text("BYN", x: 339, y: y + 10)
                pdf.text(wrap ? "12." : (debit ? "- " : "") + value, x: 379, y: y)
                if wrap { pdf.text("34", x: 379, y: y + 10) }
                pdf.text("BYN", x: 384, y: y + (wrap ? 20 : 10))
                pdf.text(balance, x: 416, y: y)
                pdf.text("BLR", x: 467, y: y)
                pdf.text("5411", x: 513, y: y)
            case .alfabank:
                let y: CGFloat = split ? 720 : (page2 ? 110 : 616) + line * 28
                pdf.text(day, x: 45, y: y)
                pdf.text(label, x: 90, y: y)
                if !split { pdf.text(tail, x: 90, y: y + 8) }
                pdf.text(wrap ? "12.34" : sign + value + " BYN", x: 461, y: y, .right)
                if wrap { pdf.text("BYN", x: 461, y: y + 8, .right) }
                pdf.text(sign + value + " BYN", x: 542, y: y, .right)
            case .belarusbank:
                let y: CGFloat = split ? 786 : (page2 ? 126 : 360) + line * 30
                pdf.text("1234 56** **** 4321", x: 12, y: y)
                pdf.text(day, x: 89, y: y - 6)
                pdf.text(String(time.prefix(5)), x: 99, y: y + 6)
                pdf.text(day, x: 137, y: y - 6)
                pdf.text("12:00", x: 147, y: y + 6)
                pdf.text(debit ? "Оплата" : "Возврат", x: 181, y: y)
                pdf.text(label, x: 300, y: y - 3)
                if !split { pdf.text(tail, x: 300, y: y + 3) }
                pdf.text("BYN", x: 371, y: y)
                pdf.text(debit ? "Расход" : "Приход", x: 400, y: y)
                pdf.text(value, x: 470, y: y, .right)
                pdf.text(wrap ? "12." : value, x: 512, y: y, .right)
                if wrap { pdf.text("34", x: 512, y: y + 6, .right) }
                pdf.text(balance, x: 556, y: y, .right)
                pdf.text("5411", x: 564, y: y)
            case .belinvestbank:
                let y: CGFloat = split ? 750 : (page2 ? 76 : 236) + line * 44
                pdf.text(iso, x: 31, y: y)
                pdf.text(time, x: 31, y: y + 14)
                pdf.text(iso, x: 70, y: y)
                pdf.text("**** 1234", x: 115, y: y)
                pdf.text("11111\(i)", x: 153, y: y)
                pdf.text("Покупка", x: 201, y: y)
                pdf.text("5411", x: 262, y: y)
                pdf.text(label, x: 286, y: y)
                if !split { pdf.text(tail, x: 286, y: y + 14) }
                pdf.text(sign + value + " BYN", x: 348, y: y)
                pdf.text(wrap ? "12.34/" : sign + value + "/0.00 BYN", x: 390, y: y)
                if wrap { pdf.text("0.00 BYN", x: 390, y: y + 14) }
                pdf.text(balance, x: 452, y: y)
                pdf.text("ПРОВЕДЕНО", x: 487, y: y)
            }
        }
        switch bank {
        case .bnb: pdf.text("3/3", x: 538, y: 826)
        case .alfabank: pdf.text("2 / 2", x: 36, y: 752)
        case .belinvestbank:
            pdf.text("Приход: \(credit) BYN", x: 31, y: 610)
            pdf.text("Расход: 0.02 BYN", x: 31, y: 625)
            pdf.text("Стр. 2", x: 545, y: 809)
        case .belarusbank: break
        }
        return pdf
    }

    private func parse(_ pdf: PDFFixture, bank: Bank) throws -> ParsedStatement {
        let document = try PDFStatementReader.document(from: pdf.data(), fileName: "test.pdf")
        let parser = try #require(ParserRegistry(parsers: BankParsersBY.all).bestMatch(for: document))
        #expect(parser.bank.id == "by." + bank.rawValue)
        return try parser.parse(document)
    }

    @Test("Отмена во время сверки прежних описаний не возвращает часть строк")
    func cancelPreviousVersion() throws {
        let rows = try parse(fixture(.bnb, .pageWrap), bank: .bnb).rows
        let account = Account.ID()
        let current = ImportDeduplicator.fingerprints(for: rows, accountID: account)
        let first = try #require(current.first)
        let existing: Set<String> = [first]
        var checks = 0
        // Даём вычислить все текущие отпечатки. Прерываем следующий проход
        // по прежним описаниям, пока результат ещё не сформирован.
        #expect(throws: CancellationError.self) {
            _ = try ImportDeduplicator.split(rows, accountID: account, existing: existing) {
                checks += 1
                if checks == rows.count + 2 { throw CancellationError() }
            }
        }
        let next = ImportDeduplicator.split(rows, accountID: account, existing: existing)
        #expect(next.duplicates.count == 1)
        #expect(next.new.map { $0.fingerprint } == Array(current.dropFirst()))
    }

    @Test("При переносе сверяем старые отпечатки только парой",
          arguments: [Bank.alfabank, .bnb, .belarusbank])
    func previousVersion(_ bank: Bank) throws {
        let statement = try parse(fixture(bank, .pageWrap), bank: bank)
        var old = statement.rows
        try #require(old.count == 3)
        old[1].description = bank == .belarusbank ? "Возврат EAST" : "EAST"
        old[2].description = bank == .belarusbank ? "Оплата PART-EAST SOUTH PART-SOUTH" : "PART-EAST SOUTH PART-SOUTH"
        let account = Account.ID()
        let previous = ImportDeduplicator.fingerprints(for: old, accountID: account)
        let updated = ImportDeduplicator.split(statement.rows, accountID: account, existing: Set(previous))
        #expect(updated.new.isEmpty && updated.duplicates.count == 3)
        let one = ImportDeduplicator.split(statement.rows, accountID: account, existing: [previous[1]])
        #expect(one.new.count == 3)
        let current = ImportDeduplicator.fingerprints(for: statement.rows, accountID: account)
        let unrelated = ImportDeduplicator.split(statement.rows, accountID: account, existing: [previous[1], current[2]])
        #expect(unrelated.new.count == 2)
        #expect(ImportDeduplicator.split(statement.rows, accountID: account, existing: Set(current)).new.isEmpty)
    }

    @Test("Беларусбанк: исправление остатка требует исходных отпечатков всех строк PDF",
          arguments: [Variant.comma, .pageWrap])
    func belarusbankOpeningRepeat(_ variant: Variant) throws {
        let file = try parse(fixture(.belarusbank, variant), bank: .belarusbank)
        try #require(file.warnings.isEmpty && file.rows.count == 3)
        let bank = BankParsersBY.belarusbank
        try #require(!bank.hasOverlappingFormats)
        // Прежний импорт прочитал операции, но пропустил остатки. При переносе
        // между страницами он также относил хвост описания к следующей строке.
        var old = file
        old.openingBalance = nil
        old.closingBalance = nil
        for index in old.rows.indices {
            if let previous = file.rows[index].previousPageDescription { old.rows[index].description = previous }
        }
        let card = ImportPlanner.proposedAccount(for: old, bank: bank)
        let saved = ImportPlanner.plan(
            statement: old, bank: bank, account: card, isNewAccount: true, existingFingerprints: [],
            existingAccounts: [], earliestTransactionDate: nil, recentTransactions: [], walletName: "Наличные"
        ).newTransactions
        let previous = Set(saved.compactMap(\.fingerprint))
        var plan = ImportPlanner.plan(
            statement: file, bank: bank, account: card, isNewAccount: false, existingFingerprints: previous,
            existingAccounts: [card], earliestTransactionDate: saved.map(\.bookedAt).min(),
            recentTransactions: [], accountTransactions: saved, walletName: "Наличные"
        )
        let keys = ImportDeduplicator.fingerprints(for: file.rows, accountID: card.id)
        #expect(plan.statementFingerprints == Set(keys) && keys.count == 3)
        #expect(plan.duplicates == 3 && !plan.hasChanges && plan.accountsToSave.isEmpty)
        let exact = variant == .comma
        #expect((previous == Set(keys)) == exact)
        #expect(plan.onlyOpeningBalance == exact)
        let turnover = saved.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(plan.account.openingBalance.minorUnits + turnover == 1_232)
        plan.useProposedOpeningBalance(true)
        #expect(plan.account.openingBalance.minorUnits + turnover == (exact ? 11_232 : 1_232))
        #expect(plan.hasChanges == exact && plan.transactionsToSave.isEmpty)
    }

    @Test("Альфа: разрыв маркера возврата меняет дату, но не создаёт дубли при обновлении")
    func previousVersionCardDate() throws {
        var pdf = fixture(.alfabank, .pageWrap)
        for i in pdf.pages[0].indices where pdf.pages[0][i].text == "EAST" {
            pdf.pages[0][i].text = "20261001 MINSK Возврат"
        }
        for i in pdf.pages[1].indices where pdf.pages[1][i].text == "PART-EAST" {
            pdf.pages[1][i].text = "покупки EAST"
        }
        let rows = try parse(pdf, bank: .alfabank).rows
        try #require(rows.count == 3)
        #expect(rows[1].bookedAt == rows[0].bookedAt)
        #expect(rows[1].description == "MINSK Возврат покупки EAST")
        var old = rows
        old[1].bookedAt = rows[0].bookedAt.addingTimeInterval(86_400)
        old[1].description = "20261001 MINSK Возврат"
        old[2].description = "покупки EAST SOUTH PART-SOUTH"
        let account = Account.ID()
        let previous = ImportDeduplicator.fingerprints(for: old, accountID: account)
        let updated = ImportDeduplicator.split(rows, accountID: account, existing: Set(previous))
        #expect(updated.new.isEmpty && updated.duplicates.count == 3)
        #expect(ImportDeduplicator.split(rows, accountID: account, existing: [previous[1]]).new.count == 3)
    }

    @Test("Единственная строка на промежуточной странице сохраняет обе пары старых отпечатков")
    func twoPageBreaks() throws {
        var pdf = fixture(.bnb, .pageWrap)
        var old = try parse(pdf, bank: .bnb).rows
        try #require(old.count == 3)
        old[1].description = "EAST"
        old[2].description = "PART-EAST SOUTH PART-SOUTH"
        let account = Account.ID()
        let previous = ImportDeduplicator.fingerprints(for: old, accountID: account)
        pdf.pages.append(pdf.pages[2])
        for page in 1...3 {
            for i in pdf.pages[page].indices {
                let text = pdf.pages[page][i].text
                if text == "2/3" || text == "3/3" {
                    pdf.pages[page][i].text = "\(page + 1)/4"
                } else if page == 3 {
                    pdf.pages[page][i].text = text.replacingOccurrences(of: "03.10.2026", with: "04.10.2026")
                        .replacingOccurrences(of: "PART-EAST", with: "SHOP")
                }
            }
        }
        let rows = try parse(pdf, bank: .bnb).rows
        try #require(rows.count == 4)
        #expect(rows[2].previousPageBreaks == [2, 3])
        let first = ImportDeduplicator.split(rows, accountID: account, existing: Set(previous))
        try #require(first.new.count == 1 && first.duplicates.count == 3)
        let saved = Set(previous + first.new.map(\.fingerprint))
        #expect(ImportDeduplicator.split(rows, accountID: account, existing: saved).new.isEmpty)
    }

    @Test("Старое и новое описания не занимают номер следующей одинаковой покупки")
    func previousVersionRepeated() throws {
        var rows = try parse(fixture(.alfabank, .pageWrap), bank: .alfabank).rows
        try #require(rows.count == 3)
        let repeated = ParsedRow(bookedAt: rows[2].bookedAt, amount: rows[2].amount, description: rows[2].description)
        rows.append(repeated)
        var old = rows
        old[1].description = "EAST"
        old[2].description = "PART-EAST SOUTH PART-SOUTH"
        let account = Account.ID()
        let previous = Set(ImportDeduplicator.fingerprints(for: old, accountID: account))
        let same = ImportDeduplicator.split(rows, accountID: account, existing: previous)
        #expect(same.new.isEmpty && same.duplicates.count == 4)
        let more = ImportDeduplicator.split(rows + [repeated], accountID: account, existing: previous)
        #expect(more.new.count == 1 && more.duplicates.count == 4)
        let saved = previous.union(more.new.map(\.fingerprint))
        #expect(ImportDeduplicator.split(rows + [repeated], accountID: account, existing: saved).new.isEmpty)
    }

    @Test("Холд со старым отпечатком остаётся в выписке и не заменяется соседней покупкой")
    func previousVersionHold() throws {
        var statement = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        try #require(statement.rows.count == 3)
        statement.rows[2].isPending = true
        var old = statement.rows
        old[1].description = "EAST"
        old[2].description = "PART-EAST SOUTH PART-SOUTH"
        let bank = try #require(BankParsersBY.banks.first { $0.id == "by.bnb" })
        let account = ImportPlanner.proposedAccount(for: statement, bank: bank)
        let previous = ImportDeduplicator.fingerprints(for: old, accountID: account.id)
        let hold = FinanceTransaction(accountID: account.id, bookedAt: old[2].bookedAt, amount: old[2].amount,
                                      merchantRaw: old[2].description, source: .imported, fingerprint: previous[2], isPending: true)
        statement.rows.append(ParsedRow(bookedAt: old[2].bookedAt.addingTimeInterval(86_400),
                                        amount: old[2].amount, description: "Новая покупка"))
        let plan = ImportPlanner.plan(
            statement: statement, bank: bank, account: account, isNewAccount: false,
            existingFingerprints: Set(previous), existingAccounts: [account], earliestTransactionDate: old[0].bookedAt,
            recentTransactions: [], accountTransactions: [hold], walletName: "Наличные"
        )
        #expect(plan.duplicates == 3)
        #expect(plan.newTransactions.map(\.merchantRaw) == ["Новая покупка"])
        #expect(plan.supersededHolds.isEmpty)
    }

    private func previousHold(in statement: ParsedStatement) throws -> (Account, Set<String>, FinanceTransaction) {
        var old = statement.rows
        try #require(old.count == 3)
        old[1].description = "EAST"
        old[2].description = "PART-EAST SOUTH PART-SOUTH"
        old[2].isPending = true
        let bank = BankParsersBY.bnb
        let account = ImportPlanner.proposedAccount(for: statement, bank: bank)
        let previous = ImportDeduplicator.fingerprints(for: old, accountID: account.id)
        let hold = FinanceTransaction(accountID: account.id, bookedAt: old[2].bookedAt, amount: old[2].amount,
                                      merchantRaw: old[2].description, source: .imported, fingerprint: previous[2], isPending: true)
        return (account, Set(previous), hold)
    }

    @Test("Альфа восстанавливает остаток после пропуска суммы с запятой с обеих сторон стыка",
          arguments: [1, 2])
    func previousSkippedAlfa(_ missing: Int) throws {
        var pdf = fixture(.alfabank, .pageWrap)
        for i in pdf.pages[0].indices where pdf.pages[0][i].text.contains("периода") {
            pdf.pages[0][i].text = pdf.pages[0][i].text.replacingOccurrences(of: ".", with: ",")
        }
        let page = missing - 1
        let amount = try #require(pdf.pages[page].firstIndex { $0.x == 461 && $0.y == (page == 0 ? 720 : 110) })
        pdf.pages[page][amount].text = pdf.pages[page][amount].text.replacingOccurrences(of: ".", with: ",")
        let file = try parse(pdf, bank: .alfabank)
        try #require(file.rows.count == 3 && file.warnings.isEmpty)
        let bank = AlfabankParser().bank
        var account = ImportPlanner.proposedAccount(for: file, bank: bank)
        // Прежний парсер не прочитал ни начальный, ни конечный остаток.
        account.openingBalance = .zero(.byn)
        var old = file.rows
        old[1].description = "EAST"
        old[2].description = "PART-EAST SOUTH PART-SOUTH"
        old.remove(at: missing)
        let history = zip(old, ImportDeduplicator.fingerprints(for: old, accountID: account.id)).map { row, key in
            FinanceTransaction(accountID: account.id, bookedAt: row.bookedAt, amount: row.amount,
                               merchantRaw: row.description, source: .imported, fingerprint: key)
        }
        func plan(_ saved: [FinanceTransaction]) -> ImportPlan {
            ImportPlanner.plan(
                statement: file, bank: bank, account: account, isNewAccount: false,
                existingFingerprints: Set(saved.compactMap(\.fingerprint)), existingAccounts: [account],
                earliestTransactionDate: saved.map(\.bookedAt).min(), recentTransactions: [],
                accountTransactions: saved, walletName: "Наличные"
            )
        }
        let updated = plan(history)
        #expect(updated.duplicates == 2 && updated.updatesOpeningBalance)
        #expect(updated.statement.warnings.isEmpty)
        #expect(updated.newTransactions.map(\.merchantRaw) == [file.rows[missing].description])
        account = updated.account
        let active = history + updated.transactionsToSave
        #expect(active.reduce(account.openingBalance.minorUnits) { $0 + $1.amount.minorUnits } == 11_232)
        let replay = plan(active)
        #expect(!replay.hasChanges && replay.duplicates == 3 && replay.statement.warnings.isEmpty)
    }

    @Test("Старое описание на стыке страниц не заменяет точный отпечаток банковского канала",
          arguments: ["PART-EAST", "MINSK"], [false, true])
    func previousChannel(_ prefix: String, exchanged: Bool) throws {
        for incomingHold in [false, true] {
            try checkChannel(prefix: prefix, incomingHold: incomingHold, exchanged: exchanged)
        }
    }

    @Test("При смене описания канал может быть виден только в одной из трёх строк", arguments: [
        ("PART-EAST", "Оплата  через   INTERNET BANK 123", nil),
        ("MINSK", "MOBILE   BANK", nil),
        ("PART-EAST", "BANK CARD PAYMENT KAZ ALMATY INTERNET 123", nil),
        ("PART-EAST", "BANK CARD PAYMENT KAZ ALMATY INTE RNET 123", nil),
        ("PART-EAST", "GEO TBILISI SMS 123", nil),
        ("Оплата через МОБИЛЬНЫЙ", "БАНК 456", nil),
        ("Комиссия: MOBILE", "BANK 456", nil),
        ("Commission: INTERNET", "BANK 456", nil),
        ("Fee: МОБИЛЬНЫЙ", "БАНК 456", nil),
        ("MINSK", "Комиссия: MOBILE BANK", nil),
        ("MINSK", "Оплата комиссии за KAZ ALMATY INTERNET 123", nil),
        ("Commission: BANK CARD PAYMENT", "KAZ ALMATY INTE RNET 123", nil),
        ("BANKCARDPAYMENT Commission:", "SMS 123", nil),
        ("BANKCARDPAYMENTCOMMISSION:", "SMS 123", nil),
        ("Оп лата кар тойКомис сия:", "INTERNET 123", nil),
        ("MINSK", "Оплатакартой KAZ ALMATY Комиссия: SMS 123", nil),
        ("MINSK", "MOB ILE BANK", "MINSK MOBILE BANK"),
        ("MINSK", "Оплатакартой INTERNET 123", "MINSK Оплата картой INTERNET 123"),
        ("MINSK", "MOBI  LE BANK", nil),
        ("PART-EAST", "Оплата через МОБИЛЬ НЫЙ БАН К 123", nil),
    ] as [(String, String, String?)], [false, true])
    func pageChannel(descriptions: (String, String, String?), exchanged: Bool) throws {
        for incomingHold in [false, true] {
            for code: Int? in [nil, 5411] {
                try checkChannel(prefix: descriptions.0, incomingHold: incomingHold, exchanged: exchanged,
                                 name: descriptions.1, savedName: descriptions.2, code: code, locked: true)
            }
        }
    }

    @Test("При переоценке даже прежняя пометка канала запрещает неточную замену", arguments: [false, true])
    func previousOnlyChannel(incomingHold: Bool) throws {
        for (prefix, name) in [("Оплата через МОБИЛЬНЫЙ", "БАНК 456"), ("Комиссия: MOBILE", "BANK 456")] {
            try checkChannel(prefix: prefix, incomingHold: incomingHold, exchanged: true,
                             name: name, savedName: name, code: nil, locked: true)
        }
    }

    @Test("Название услуги и часть банковского бренда не образуют платёжный канал", arguments: [
        "NOVA INTERNET", "BANK CARD PAYMENT KAZ ALMATY LUNA BANK", "MINSK MOBI LE BANKS",
    ])
    func merchantAfterBreak(_ name: String) {
        let row = ParsedRow(bookedAt: Date(timeIntervalSince1970: 1_780_000_000),
                            amount: Money(-10, currency: .byn), description: name)
        let item = row.holdCandidate(accountID: Account.ID())
        #expect(!HoldMatcher.isChannel(item))
        #expect(!HoldMatcher.isChannel(item, key: MerchantNormalizer.key(name)))
        #expect(AlwaysRule.merchantKey(for: item) != nil)
    }

    private func checkChannel(
        prefix: String, incomingHold: Bool, exchanged: Bool,
        name: String = "MOBILE BANK", savedName: String? = nil, code: Int? = 6011, locked: Bool = false
    ) throws {
        var pdf = fixture(.bnb, .pageWrap)
        let amount = try #require(pdf.pages[1].firstIndex { $0.x == 379 && $0.y == 769 })
        pdf.pages[1][amount].text = "12,34"
        var file = try parse(pdf, bank: .bnb)
        let bank = BankParsersBY.bnb
        let account = ImportPlanner.proposedAccount(for: file, bank: bank)
        file.rows[1].description = "EAST " + prefix
        file.rows[2].description = name
        file.rows[2].previousPageDescription = prefix + " " + name
        file.rows[2].mcc = code
        file.rows[2].isPending = incomingHold
        file.rows[2].amount = Money(minorUnits: -3498, currency: .byn)
        file.rows[2].originalAmount = Money(-10, currency: Currency(code: "EUR"))
        file.closingBalance = Money(minorUnits: 7735, currency: .byn)
        var old = file.rows[2]
        old.description = try #require(savedName ?? old.previousPageDescription)
        old.isPending.toggle()
        if exchanged { old.amount = Money(minorUnits: -3510, currency: .byn) }
        let rows = [file.rows[0], old]
        let saved = zip(rows, ImportDeduplicator.fingerprints(for: rows, accountID: account.id)).map { row, key in
            FinanceTransaction(accountID: account.id, bookedAt: row.bookedAt, amount: row.amount,
                               originalAmount: row.originalAmount, merchantRaw: row.description, mcc: row.mcc,
                               source: .imported, fingerprint: key, isPending: row.isPending)
        }
        var active = saved
        active[1].note = "Заметка только к исходному платежу"
        let current = file.rows[2].holdCandidate(accountID: account.id)
        var previous = current
        previous.merchantRaw = try #require(file.rows[2].previousPageDescription)
        let channels = [current, previous, active[1]].filter { HoldMatcher.isChannel($0) }
        #expect(!channels.isEmpty)
        #expect(channels.allSatisfy { AlwaysRule.merchantKey(for: $0) == nil })
        if locked {
            active[1].categoryID = FinanceCategory.systemID(for: "gifts")
            active[1].categoryLocked = true
        }
        for attempt in 0...1 {
            let plan = ImportPlanner.plan(
                statement: file, bank: bank, account: account, isNewAccount: false,
                existingFingerprints: Set(active.compactMap(\.fingerprint)), existingAccounts: [account],
                earliestTransactionDate: active[0].bookedAt, recentTransactions: [], accountTransactions: active,
                walletName: "Наличные"
            )
            #expect(plan.supersededHolds.isEmpty)
            #expect(plan.newTransactions.map(\.merchantRaw) == (attempt == 0 ? ["EAST " + prefix] : []))
            #expect(plan.newTransactions.allSatisfy { $0.note.isEmpty && !$0.hasUserCategoryDecision })
            #expect(plan.statement.warnings.contains { $0.reason == .deferredTransactions(count: 1) })
            #expect(plan.walletTransactions.isEmpty)
            active += plan.transactionsToSave
        }
    }

    @Test("Соседнее поручение канала не мешает проведению двух точно совпавших холдов",
          arguments: [0, 60], [false, true])
    func exactChannelTwins(seconds: Int, reverse: Bool) throws {
        for (incoming, saved) in [
            ("MOBILE BANK", "MOBILE BANK"),
            ("Оплата  через   INTERNET BANK 123", "Оплата через INTERNET BANK 123"),
            ("MOB ILE BANK", "MOBILE BANK"),
            ("Оплатакартой INTERNET 123", "Оплата картой INTERNET 123"),
        ] {
            try checkExactChannelTwins(seconds: seconds, reverse: reverse, incoming: incoming, saved: saved)
        }
    }

    @Test("Одинаковые комиссии с точными отпечатками сохраняют свои заметки без создания наличных",
          arguments: [0, 60], [false, true])
    func exactFeeTwins(seconds: Int, reverse: Bool) throws {
        for name in ["Комиссия: MOBILE BANK", "Commission: INTERNET BANK", "Fee: SMS BANK"] {
            try checkExactChannelTwins(seconds: seconds, reverse: reverse, incoming: name, saved: name, fee: true)
        }
    }

    private func checkExactChannelTwins(
        seconds: Int, reverse: Bool, incoming: String, saved: String, fee: Bool = false
    ) throws {
        var file = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let bank = BankParsersBY.bnb
        let account = ImportPlanner.proposedAccount(for: file, bank: bank)
        file.rows[1].description = "EAST MINSK"
        file.rows[2].description = incoming
        file.rows[2].previousPageDescription = "MINSK " + incoming
        file.rows[2].mcc = 6011
        file.rows[2].amount = Money(minorUnits: -3498, currency: .byn)
        file.rows[2].originalAmount = Money(-10, currency: Currency(code: "EUR"))
        file.rows[2].isPending = reverse
        var neighbor = file.rows[2]
        neighbor.previousPageDescription = nil
        neighbor.previousPageBreaks = []
        neighbor.bookedAt.addTimeInterval(TimeInterval(seconds))
        file.rows.append(neighbor)
        file.closingBalance = Money(minorUnits: 4237, currency: .byn)
        var old = file.rows
        for index in 2...3 {
            old[index].description = saved
            old[index].isPending.toggle()
        }
        let keys = ImportDeduplicator.fingerprints(for: old, accountID: account.id)
        let history = old.indices.map { index in
            let row = old[index]
            return FinanceTransaction(accountID: account.id, bookedAt: row.bookedAt, amount: row.amount,
                                      originalAmount: row.originalAmount, merchantRaw: row.description,
                                      mcc: row.mcc, note: "Запись \(index)",
                                      source: .imported, fingerprint: keys[index], isPending: row.isPending)
        }
        let plan = ImportPlanner.plan(
            statement: file, bank: bank, account: account, isNewAccount: false,
            existingFingerprints: Set(keys), existingAccounts: [account],
            earliestTransactionDate: history[0].bookedAt, recentTransactions: [], accountTransactions: history,
            walletName: "Наличные"
        )
        #expect(plan.statement.warnings.isEmpty)
        #expect(plan.newTransactions.map(\.note) == (reverse ? [] : ["Запись 2", "Запись 3"]))
        #expect(plan.replacedHolds.count == (reverse ? 0 : 2))
        let cash = Array(repeating: Money(10, currency: Currency(code: "EUR")), count: 2)
        #expect(plan.walletTransactions.map(\.amount) == (reverse || fee ? [] : cash))
    }

    @Test("Пропуск зачисления прежним парсером не мешает проведению соседнего холда",
          arguments: [false, true], [false, true])
    func previousSkippedCredit(_ comma: Bool, exchanged: Bool) throws {
        var pdf = fixture(.bnb, .pageWrap)
        if comma {
            let index = try #require(pdf.pages[1].firstIndex { $0.x == 379 && $0.y == 769 })
            pdf.pages[1][index].text = "12,34"
        }
        var file = try parse(pdf, bank: .bnb)
        if exchanged {
            file.rows[2].amount = Money(minorUnits: -3510, currency: .byn)
            file.rows[2].originalAmount = Money(-10, currency: Currency(code: "EUR"))
        }
        let (account, _, hold) = try previousHold(in: file)
        var pending = hold
        if exchanged {
            pending.originalAmount = file.rows[2].originalAmount
            file.rows[2].amount = Money(minorUnits: -3498, currency: .byn)
            file.closingBalance = Money(minorUnits: 7735, currency: .byn)
        }
        pending.note = "Сохранённая заметка"
        let hashes = ImportDeduplicator.fingerprints(for: file.rows, accountID: account.id)
        let north = FinanceTransaction(accountID: account.id, bookedAt: file.rows[0].bookedAt,
                                       amount: file.rows[0].amount, merchantRaw: file.rows[0].description,
                                       source: .imported, fingerprint: hashes[0])
        func plan(_ saved: [FinanceTransaction]) -> ImportPlan {
            ImportPlanner.plan(
                statement: file, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
                existingFingerprints: Set(saved.compactMap(\.fingerprint)), existingAccounts: [account],
                earliestTransactionDate: north.bookedAt, recentTransactions: [], accountTransactions: saved,
                walletName: "Наличные"
            )
        }
        var active = [north, pending]
        var result = plan(active)
        if !comma {
            // Отсутствие соседней покупки само по себе не подтверждает перенос.
            #expect(result.newTransactions.map(\.merchantRaw) == ["EAST PART-EAST"])
            #expect(result.statement.warnings.contains { $0.message.contains("Отложены") })
            active += result.newTransactions
            result = plan(active)
        }
        #expect(result.supersededHolds == [pending.id])
        #expect(result.newTransactions.last?.note == pending.note)
        active.removeAll { $0.id == pending.id }
        active += result.newTransactions
        #expect(active.count == 3)
        #expect(active.reduce(account.openingBalance.minorUnits) { $0 + $1.amount.minorUnits } == (exchanged ? 7735 : 11_232))
        #expect(!plan(active).hasChanges)
    }

    @Test("Смена статуса холда не дублирует соседнее зачисление со старым описанием")
    func previousVersionPosted() throws {
        let statement = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let (account, previous, hold) = try previousHold(in: statement)
        let comparison = ImportDeduplicator.resolve(statement.rows, accountID: account.id, existing: previous)
        #expect(comparison.previousStatus.values.first?.description == hold.merchantRaw)
        let plan = ImportPlanner.plan(
            statement: statement, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
            existingFingerprints: previous, existingAccounts: [account], earliestTransactionDate: statement.rows.first?.bookedAt,
            recentTransactions: [], accountTransactions: [hold], walletName: "Наличные"
        )
        #expect(plan.duplicates == 2)
        #expect(plan.newTransactions.map(\.merchantRaw) == ["SOUTH PART-SOUTH"])
        #expect(plan.supersededHolds == [hold.id])
    }

    @Test("Исправление переноса сохраняет ответ за холд и исходный отпечаток проведения",
          arguments: [false, true], [nil, 5812] as [Int?])
    func pageHoldDecision(always: Bool, code: Int?) throws {
        var file = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let (account, previous, original) = try previousHold(in: file)
        var pending = original
        pending.mcc = 5812
        let gifts = FinanceCategory.systemID(for: "gifts")
        let group = try #require(UncategorizedReview.groups([pending]).first)
        let answer = UncategorizedReview.assign(group, to: gifts, always: always, rules: [])
        let hold = try #require(answer.updated.first)
        file.rows[2].mcc = code
        let plan = ImportPlanner.plan(
            statement: file, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
            existingFingerprints: previous, existingAccounts: [account], earliestTransactionDate: file.rows[0].bookedAt,
            recentTransactions: [], accountTransactions: [hold], walletName: "Наличные"
        )
        let posted = try #require(plan.newTransactions.first)
        let key = ImportDeduplicator.fingerprint(for: file.rows[2], accountID: account.id, occurrence: 0)
        #expect(plan.duplicates == 2 && plan.supersededHolds == [hold.id])
        #expect(posted.fingerprint == key && posted.merchantRaw == file.rows[2].description)
        #expect(posted.mcc == code && posted.historyMCC == 5812)
        #expect(posted.categoryID == gifts && posted.categoryLocked == !always)
        #expect(posted.categoryEvidence == hold.categoryEvidence && posted.hasUserCategoryDecision)
        let next = FinanceTransaction(accountID: Account.ID(), bookedAt: posted.bookedAt, amount: posted.amount,
                                      merchantRaw: posted.merchantRaw, source: .imported)
        let merchant = try #require(AlwaysRule.merchantKey(for: posted))
        let old = CategoryRule(conditions: [.merchantKey(merchant)], categoryID: gifts, origin: .user)
        let question = try #require(UncategorizedReview.groups([posted, next], rules: [old]).first)
        #expect(question.conflict?.reason == .mcc && question.conflict?.conflictingMCC == 5812)
    }

    @Test("Точный отпечаток текущего описания важнее совпадения в группе прежних повторов",
          arguments: [false, true], [false, true])
    func previousGroupDirectMatch(incomingHold: Bool, otherFirst: Bool) throws {
        var file = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let euro = Money(minorUnits: -1000, currency: .eur)
        var row = file.rows[2]
        row.originalAmount = euro
        row.amount = Money(minorUnits: -3498, currency: .byn)
        row.isPending = incomingHold
        file.rows[2] = row
        let (account, _, old) = try previousHold(in: file)
        var history = file.rows
        history[1].description = "EAST"
        history[2].description = old.merchantRaw
        history[2].amount = Money(minorUnits: -3510, currency: .byn)
        history[2].bookedAt.addTimeInterval(incomingHold ? 86_400 : -86_400)
        history[2].isPending = !incomingHold
        var current = row
        current.isPending = !incomingHold
        history.append(current)
        let keys = ImportDeduplicator.fingerprints(for: history, accountID: account.id)
        var first = history[2].holdCandidate(accountID: account.id, fingerprint: keys[2])
        first.note = "Чужая заметка"
        first.categoryID = FinanceCategory.systemID(for: "gifts")
        first.categoryLocked = true
        var direct = current.holdCandidate(accountID: account.id, fingerprint: keys[3])
        direct.note = "Точная пара"
        let other = ParsedRow(
            bookedAt: row.bookedAt.addingTimeInterval(60), amount: row.amount,
            originalAmount: Money(minorUnits: -1200, currency: .eur), description: old.merchantRaw, isPending: incomingHold
        )
        file.rows.insert(other, at: otherFirst ? 0 : file.rows.endIndex)
        let third = FinanceTransaction(
            accountID: account.id, bookedAt: first.bookedAt.addingTimeInterval(-60), amount: first.amount,
            originalAmount: euro, merchantRaw: first.merchantRaw, mcc: 5912, source: .imported,
            fingerprint: incomingHold ? "h:third" : "ph:third", isPending: !incomingHold
        )
        // В этой выписке сдвиг на минуту назад пересекает срок отмены.
        // Отдельно проверяем третьего действующего и истёкшего кандидата.
        var active = third
        active.bookedAt = first.bookedAt.addingTimeInterval(60)
        for saved in [[first, direct], [direct, first], [third, direct, first], [first, active, direct]] {
            let existing = Set(keys).union(saved.compactMap(\.fingerprint))
            let result = ImportPlanner.plan(
                statement: file, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
                existingFingerprints: existing, existingAccounts: [account], earliestTransactionDate: history[0].bookedAt,
                recentTransactions: [], accountTransactions: saved, walletName: "Наличные"
            )
            let expired = !incomingHold && saved.contains(third)
            #expect(result.statement.warnings.isEmpty)
            #expect(result.cancelledHolds == (expired ? [third] : []))
            #expect(result.newTransactions.count == (incomingHold ? 1 : 2))
            let separate = try #require(result.newTransactions.first { $0.originalAmount == other.originalAmount })
            #expect(separate.note.isEmpty && !separate.hasUserCategoryDecision)
            if incomingHold {
                #expect(result.replacedHolds.isEmpty && result.duplicates == 3)
            } else {
                #expect(result.replacedHolds.map(\.id) == [direct.id])
                let posted = try #require(result.newTransactions.first { $0.originalAmount == euro })
                #expect(posted.note == direct.note && !posted.hasUserCategoryDecision)
                #expect(posted.amount == direct.amount)
            }
        }
    }

    @Test("В валюте счёта соседний платёж не подтверждает старое имя и не отменяет точное проведение",
          arguments: [false, true], [false, true])
    func previousGroupWithoutOriginal(incomingHold: Bool, exact: Bool) throws {
        let codes: [Int?] = exact ? [nil, 5411, 5812, 9998] : [nil]
        for code in codes {
            try checkGroupWithoutOriginal(incomingHold: incomingHold, exact: exact, code: code)
        }
    }

    private func checkGroupWithoutOriginal(incomingHold: Bool, exact: Bool, code: Int?) throws {
        var file = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let (account, _, old) = try previousHold(in: file)
        var row = file.rows[2]
        row.originalAmount = nil
        row.amount = Money(minorUnits: -3498, currency: .byn)
        row.mcc = 5411
        row.isPending = incomingHold
        file.rows[2] = row
        var earlier = row
        earlier.isPending.toggle()
        earlier.description = old.merchantRaw
        earlier.mcc = nil
        earlier.bookedAt.addTimeInterval(incomingHold ? 3600 : -3600)
        var direct = row
        direct.isPending.toggle()
        direct.mcc = code
        let compatible = exact && (code == nil || code == row.mcc)
        let history = exact ? [earlier, direct] : [earlier]
        let keys = ImportDeduplicator.fingerprints(for: history, accountID: account.id)
        var saved = history.indices.map { history[$0].holdCandidate(accountID: account.id, fingerprint: keys[$0]) }
        saved[0].note = "Только для старой покупки"
        saved[0].categoryID = FinanceCategory.systemID(for: "gifts")
        saved[0].categoryLocked = true
        if exact { saved[1].note = "Точная пара" }
        var credit = file.rows[1]
        credit.description = "EAST"
        let known = ImportDeduplicator.fingerprints(for: [file.rows[0], credit], accountID: account.id)
        let other = ParsedRow(
            bookedAt: row.bookedAt.addingTimeInterval(60), amount: Money(minorUnits: -700, currency: .byn),
            description: row.description, isPending: incomingHold
        )
        var priorName = other
        priorName.description = old.merchantRaw
        func plan(_ rows: [ParsedRow], peer: FinanceTransaction? = nil) -> ImportPlan {
            var input = file
            input.rows = rows
            let active = (peer.map { [$0] } ?? []) + saved
            return ImportPlanner.plan(
                statement: input, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
                existingFingerprints: Set(known + active.compactMap(\.fingerprint)), existingAccounts: [account],
                earliestTransactionDate: file.rows[0].bookedAt, recentTransactions: [],
                accountTransactions: active, walletName: "Наличные"
            )
        }
        let variations = [file.rows, file.rows + [other], [priorName] + file.rows, [other] + file.rows + [priorName]]
        for rows in variations {
            let result = plan(rows)
            let reasons = result.statement.warnings.map(\.reason)
            let details = "MCC \(String(describing: code)), строк \(rows.count), дубли \(result.duplicates)"
            let scenario = Comment(rawValue: "\(details), причины \(reasons)")
            let extra = result.newTransactions.filter { $0.amount == other.amount }
            #expect(extra.count == rows.count - file.rows.count)
            #expect(extra.allSatisfy { $0.note.isEmpty })
            #expect(result.cancelledHolds.isEmpty)
            #expect(result.newTransactions.allSatisfy { !$0.hasUserCategoryDecision })
            let postings = result.newTransactions.filter { $0.amount == row.amount }
            if compatible {
                #expect(reasons.isEmpty, scenario)
                if incomingHold {
                    #expect(result.duplicates == 3)
                    #expect(result.replacedHolds.isEmpty && postings.isEmpty)
                } else {
                    #expect(result.replacedHolds.map(\.id) == [saved[1].id])
                    #expect(postings.map(\.note) == ["Точная пара"])
                }
            } else {
                #expect(result.replacedHolds.isEmpty)
                #expect(postings.isEmpty)
                // Без доказательства соответствия обе части стыка остаются
                // спорными. Из трёх исходных строк подтверждена только первая.
                #expect(result.duplicates == 1)
                #expect(reasons == [.deferredTransactions(count: 2)], scenario)
            }
        }

        // Своя точная пара второго платежа тоже не доказывает перенос
        // первого. Различаться могут только сумма или время и MCC.
        guard !exact else { return }
        for sameAmount in [false, true] {
            var peer = other
            if sameAmount { peer.amount = row.amount } else { peer.bookedAt = row.bookedAt }
            peer.mcc = 5912
            var source = peer
            source.isPending.toggle()
            let key = ImportDeduplicator.fingerprint(for: source, accountID: account.id, occurrence: 0)
            var held = source.holdCandidate(accountID: account.id, fingerprint: key)
            held.note = "Соседняя покупка"
            let result = plan(file.rows + [peer], peer: held)
            let expected = incomingHold ? [] : [held.id]
            #expect(result.replacedHolds.map(\.id) == expected)
            #expect(result.duplicates == (incomingHold ? 2 : 1))
            let notes = incomingHold ? [] : [held.note]
            #expect(result.newTransactions.map(\.note) == notes)
            #expect(result.statement.warnings.last?.reason == .deferredTransactions(count: 2))
        }

        // Даже одновременный сосед не доказывает перенумерацию, когда
        // исходные холды нельзя различить по MCC или известен лишь дубль
        // соседнего проведения.
        guard !incomingHold else { return }
        var previous = other
        previous.amount = row.amount
        previous.bookedAt = earlier.bookedAt
        previous.mcc = 5912
        let key = ImportDeduplicator.fingerprint(for: previous, accountID: account.id, occurrence: 0)
        var recorded = previous.holdCandidate(accountID: account.id, fingerprint: key)
        recorded.importBatchID = UUID()
        saved[0].mcc = row.mcc
        let repeated = plan(file.rows + [previous], peer: recorded)
        #expect(repeated.supersededHolds.isEmpty)
        #expect(repeated.newTransactions.isEmpty)
        #expect(repeated.duplicates == 2)
        #expect(repeated.statement.warnings.last?.reason == .deferredTransactions(count: 2))

        saved[0].mcc = nil
        recorded.isPending = true
        recorded.fingerprint = "p" + key
        let present = plan(file.rows + [previous], peer: recorded)
        #expect(present.replacedHolds.map(\.id) == [recorded.id])
        #expect(present.newTransactions.map(\.mcc) == [previous.mcc])
        #expect(present.statement.warnings.last?.reason == .deferredTransactions(count: 2))
    }

    @Test("Независимая покупка не меняет решение при конфликте старого и текущего описаний",
          arguments: [false, true], [false, true])
    func previousGroupUnresolved(incomingHold: Bool, conflict: Bool) throws {
        var file = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let (account, _, old) = try previousHold(in: file)
        var row = file.rows[2]
        row.originalAmount = Money(minorUnits: -1000, currency: .eur)
        row.amount = Money(minorUnits: -3498, currency: .byn)
        row.mcc = 5411
        row.isPending = incomingHold
        file.rows[2] = row
        var earlier = row
        earlier.description = old.merchantRaw
        earlier.isPending.toggle()
        earlier.mcc = nil
        earlier.amount = Money(minorUnits: -3510, currency: .byn)
        earlier.bookedAt.addTimeInterval(incomingHold ? 3600 : -3600)
        var current = row
        current.isPending.toggle()
        if conflict {
            current.mcc = 5812
        } else {
            current.bookedAt.addTimeInterval(incomingHold ? 60 : -60)
        }
        let history = [earlier, current]
        let keys = ImportDeduplicator.fingerprints(for: history, accountID: account.id)
        var saved = history.indices.map { history[$0].holdCandidate(accountID: account.id, fingerprint: keys[$0]) }
        saved[0].note = "Только для старой покупки"
        var credit = file.rows[1]
        credit.description = "EAST"
        let existing = Set(keys + ImportDeduplicator.fingerprints(for: [file.rows[0], credit], accountID: account.id))
        var other = ParsedRow(bookedAt: row.bookedAt.addingTimeInterval(60), amount: row.amount,
                              description: old.merchantRaw, isPending: incomingHold)
        other.originalAmount = Money(minorUnits: -1200, currency: .eur)
        for extra in [false, true] {
            var input = file
            if extra { input.rows.append(other) }
            let result = ImportPlanner.plan(
                statement: input, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
                existingFingerprints: existing, existingAccounts: [account], earliestTransactionDate: file.rows[0].bookedAt,
                recentTransactions: [], accountTransactions: saved, walletName: "Наличные"
            )
            #expect(result.supersededHolds.isEmpty, "Дополнительная покупка \(extra)")
            #expect(result.statement.warnings.contains { $0.message.contains("Отложены") })
            #expect(result.newTransactions.map(\.originalAmount) == (extra ? [other.originalAmount] : []))
            #expect(result.newTransactions.allSatisfy { $0.note.isEmpty })
        }
    }

    @Test("Переоценка валютного холда сохраняет вторую строку стыка при повторной загрузке",
          arguments: [false, true], [false, true])
    func previousVersionExchange(delayed: Bool, reverse: Bool) throws {
        var complete = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let euro = Money(minorUnits: -1000, currency: Currency(code: "EUR"))
        complete.rows[2].originalAmount = euro
        complete.rows[2].amount = Money(minorUnits: -3498, currency: .byn)
        var pending = complete
        pending.rows[2].isPending = true
        pending.rows[2].amount = Money(minorUnits: -3510, currency: .byn)
        if delayed { pending.rows[2].bookedAt.addTimeInterval(-86_400) }
        let (account, _, hold) = try previousHold(in: pending)
        var old = reverse ? complete.rows : pending.rows
        old[1].description = "EAST"
        old[2].description = hold.merchantRaw
        let history = ImportDeduplicator.fingerprints(for: old, accountID: account.id)
        var existing = Set(history)
        var active = [FinanceTransaction(
            accountID: account.id, bookedAt: old[2].bookedAt, amount: old[2].amount,
            originalAmount: euro, merchantRaw: hold.merchantRaw, source: .imported,
            fingerprint: history[2], isPending: old[2].isPending
        )]
        func plan(_ statement: ParsedStatement) -> ImportPlan {
            ImportPlanner.plan(
                statement: statement, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
                existingFingerprints: existing, existingAccounts: [account],
                earliestTransactionDate: old[0].bookedAt, recentTransactions: [],
                accountTransactions: active, walletName: "Наличные"
            )
        }
        let incoming = reverse ? pending : complete
        let another = FinanceTransaction(
            accountID: account.id, bookedAt: old[2].bookedAt.addingTimeInterval(-60), amount: old[2].amount,
            originalAmount: euro, merchantRaw: hold.merchantRaw, source: .imported,
            fingerprint: reverse ? "h:extra" : "ph:extra", isPending: old[2].isPending
        )
        active.append(another)
        existing.insert(try #require(another.fingerprint))
        let ambiguous = plan(incoming)
        #expect(ambiguous.transactionsToSave.isEmpty)
        #expect(ambiguous.replacedHolds.isEmpty && ambiguous.cancelledHolds.isEmpty)
        #expect(ambiguous.statement.warnings.contains { $0.message.contains("Отложены") })
        // Даже при единственном совместимом кандидате сосед со слабым
        // совпадением не даёт разрешения перенести заметку или категорию.
        let original = active[0]
        active[0].note = "Личная заметка"
        active[0].categoryID = FinanceCategory.systemID(for: "gifts")
        active[0].categoryLocked = true
        active[1].merchantRaw = another.merchantRaw.replacingOccurrences(of: " ", with: "")
        for partial in [false, true] {
            var uncertain = incoming
            if partial { uncertain.warnings.append(ParseWarning(line: 9, reason: .unreadableAmount)) }
            for _ in 0..<2 {
                let mixed = plan(uncertain)
                #expect(mixed.transactionsToSave.isEmpty)
                #expect(mixed.supersededHolds.isEmpty && mixed.links.isEmpty)
                #expect(mixed.statement.warnings.contains { $0.message.contains("Отложены") })
                active.reverse()
            }
        }
        active = [original]
        existing.remove(try #require(another.fingerprint))
        if delayed {
            let row = incoming.rows[2]
            let extra = ParsedRow(bookedAt: row.bookedAt.addingTimeInterval(60), amount: row.amount,
                                  originalAmount: euro, description: hold.merchantRaw, isPending: row.isPending)
            active[0].note = "Только для точной пары"
            active[0].categoryID = FinanceCategory.systemID(for: "gifts")
            active[0].categoryLocked = true
            var weak = extra
            weak.description = hold.merchantRaw.replacingOccurrences(of: " ", with: "")
            for candidate in [extra, weak] {
                for extraFirst in [false, true] {
                    for partial in [false, true] {
                        var nearby = incoming
                        if extraFirst { nearby.rows.insert(candidate, at: 0) } else { nearby.rows.append(candidate) }
                        if partial { nearby.warnings.append(ParseWarning(line: 9, reason: .unreadableAmount)) }
                        let next = plan(nearby)
                        #expect(next.transactionsToSave.isEmpty)
                        #expect(next.supersededHolds.isEmpty && next.links.isEmpty)
                        #expect(next.statement.warnings.contains { $0.message.contains("Отложены") })
                    }
                }
            }
            // Та же сумма в валюте счёта при другой исходной сумме не создаёт спор.
            var independent = incoming
            var other = extra
            other.originalAmount = Money(minorUnits: -1200, currency: euro.currency)
            independent.rows.append(other)
            let checked = plan(independent)
            #expect(checked.statement.warnings.isEmpty)
            let separate = try #require(checked.newTransactions.first { $0.bookedAt == other.bookedAt })
            #expect(separate.note.isEmpty && !separate.hasUserCategoryDecision)
            #expect(checked.replacedHolds.count == (reverse ? 0 : 1))
        } else {
            var nearby = incoming
            let row = incoming.rows[2]
            nearby.rows.append(ParsedRow(
                bookedAt: row.bookedAt.addingTimeInterval(60), amount: row.amount,
                originalAmount: euro, description: hold.merchantRaw, isPending: row.isPending
            ))
            active[0].note = "Заметка к холду"
            let next = plan(nearby)
            // Уже проведённый холд старой выписки тоже учитывается как дубль.
            #expect(next.duplicates == (reverse ? 3 : 2))
            #expect(next.newTransactions.map(\.merchantRaw) == (reverse ? [hold.merchantRaw] : [row.description, hold.merchantRaw]))
            if !reverse {
                #expect(next.replacedHolds.map(\.id) == [active[0].id])
                let posted = try #require(next.newTransactions.first)
                #expect(posted.note == active[0].note)
            }
        }
        if !delayed && !reverse {
            var conflicting = incoming
            let row = conflicting.rows[2]
            conflicting.rows[2].mcc = 5411
            active[0].mcc = 5411
            conflicting.rows.append(ParsedRow(bookedAt: row.bookedAt, amount: old[2].amount,
                                             originalAmount: euro, description: hold.merchantRaw, mcc: 5912))
            let checked = plan(conflicting)
            #expect(checked.duplicates == 2, "Уже импортированное зачисление не добавляется")
            #expect(checked.replacedHolds.map(\.id) == [active[0].id], "MCC соседнего списания не подходит холду")
            active[0].mcc = nil
        }
        let result = plan(incoming)
        if reverse {
            #expect(result.transactionsToSave.isEmpty)
        } else {
            #expect(result.replacedHolds.map(\.id) == [active[0].id])
            #expect(result.newTransactions.map(\.merchantRaw) == [complete.rows[2].description])
            #expect(result.newTransactions.map(\.amount) == [complete.rows[2].amount])
            active = result.newTransactions
            existing.formUnion(active.compactMap(\.fingerprint))
        }
        #expect(plan(incoming).transactionsToSave.isEmpty)
        if !reverse {
            var noAmount = incoming
            noAmount.rows[2].originalAmount = nil
            #expect(plan(noAmount).transactionsToSave.isEmpty, "При повторном импорте банк не указал исходную сумму")
            var changedCase = incoming
            changedCase.rows[2].description = "south part-south"
            #expect(plan(changedCase).transactionsToSave.isEmpty)
            var withoutCode = incoming
            withoutCode.rows[2].mcc = nil
            #expect(plan(withoutCode).transactionsToSave.isEmpty)
            active.removeAll()
            #expect(plan(incoming).transactionsToSave.isEmpty)
        }
    }

    @Test("БНБ откладывает проведение старого холда до повторного импорта с исправленной соседней строкой")
    func incompletePreviousVersionPosted() throws {
        var pdf = fixture(.bnb, .pageWrap)
        let complete = try parse(pdf, bank: .bnb)
        let (account, previous, hold) = try previousHold(in: complete)
        let amount = try #require(pdf.pages[1].firstIndex { $0.x == 379 && $0.y == 769 })
        pdf.pages[1][amount].text = "12X34"
        let incomplete = try parse(pdf, bank: .bnb)
        #expect(incomplete.rows.map(\.description) == ["NORTH PART-NORTH", "SOUTH PART-SOUTH"])
        #expect(incomplete.warnings.contains { !$0.isInformational })
        // Без подтверждения второй строки обычная сверка не разрешает замену холда.
        let unpaired = ImportDeduplicator.resolve(incomplete.rows, accountID: account.id, existing: previous)
        #expect(unpaired.previousStatus.isEmpty)

        func plan(_ statement: ParsedStatement, added: [FinanceTransaction] = []) -> ImportPlan {
            ImportPlanner.plan(
                statement: statement, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
                existingFingerprints: previous.union(added.compactMap(\.fingerprint)), existingAccounts: [account],
                earliestTransactionDate: complete.rows.first?.bookedAt, recentTransactions: [],
                accountTransactions: [hold] + added, walletName: "Наличные"
            )
        }

        let partial = plan(incomplete)
        #expect(partial.duplicates == 1)
        #expect(partial.newTransactions.isEmpty && partial.supersededHolds.isEmpty)
        #expect(partial.statement.warnings.contains { $0.message.contains("Отложены") })

        let retry = plan(complete, added: partial.transactionsToSave)
        #expect(retry.duplicates == 2)
        #expect(retry.newTransactions.map(\.merchantRaw) == ["SOUTH PART-SOUTH"])
        #expect(retry.replacedHolds.map(\.id) == [hold.id])
    }

    @Test("БНБ не дублирует прежнее списание на стыке без соседней строки", arguments: [false, true])
    func incompletePreviousPurchase(deletedHold: Bool) throws {
        var pdf = fixture(.bnb, .pageWrap)
        let complete = try parse(pdf, bank: .bnb)
        let (account, fingerprints, hold) = try previousHold(in: complete)
        var previous = fingerprints
        var item = hold
        if deletedHold {
            // Отпечаток удалённого холда остаётся, но в балансе есть только другой, действующий.
            item.bookedAt = hold.bookedAt.addingTimeInterval(-3600)
            item.merchantRaw = complete.rows[2].description
            item.fingerprint = "p-other"
            previous.insert("p-other")
        } else {
            let hash = try #require(hold.fingerprint)
            item.isPending = false
            item.fingerprint = String(hash.dropFirst())
            previous.remove(hash)
            previous.insert(String(hash.dropFirst()))
        }
        let amount = try #require(pdf.pages[1].firstIndex { $0.x == 379 && $0.y == 769 })
        pdf.pages[1][amount].text = "12X34"
        let incomplete = try parse(pdf, bank: .bnb)
        func plan(_ statement: ParsedStatement, added: [FinanceTransaction] = []) -> ImportPlan {
            ImportPlanner.plan(
                statement: statement, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
                existingFingerprints: previous.union(added.compactMap(\.fingerprint)), existingAccounts: [account],
                earliestTransactionDate: complete.rows.first?.bookedAt, recentTransactions: [],
                accountTransactions: [item] + added, walletName: "Наличные"
            )
        }
        let partial = plan(incomplete)
        #expect(partial.duplicates == 1)
        #expect(partial.transactionsToSave.isEmpty)
        #expect(partial.supersededHolds.isEmpty)
        #expect(!partial.updatesOpeningBalance)
        #expect(partial.statement.warnings.contains { $0.message.contains("Отложены") })
        let retry = plan(complete, added: partial.transactionsToSave)
        if deletedHold {
            #expect(retry.replacedHolds.map(\.id) == [item.id])
            #expect(retry.newTransactions.map(\.merchantRaw) == ["SOUTH PART-SOUTH"])
        } else {
            #expect(retry.duplicates == 3)
            #expect(retry.newTransactions.isEmpty)
        }
    }

    @Test("Неполный импорт откладывает повторы с меняющимся порядковым номером",
          arguments: [1, 2], [false, true])
    func repeatedDeferredPurchase(count: Int, legacyName: Bool) throws {
        for pending in [false, true] {
            try checkRepeatedPurchase(count: count, legacyName: legacyName, pending: pending)
        }
    }

    private func checkRepeatedPurchase(count: Int, legacyName: Bool, pending: Bool) throws {
        var pdf = fixture(.bnb, .pageWrap)
        var complete = try parse(pdf, bank: .bnb)
        let (account, fingerprints, hold) = try previousHold(in: complete)
        var previous = fingerprints
        let hash = try #require(hold.fingerprint)
        if !pending {
            previous.remove(hash)
            previous.insert(String(hash.dropFirst()))
        }
        var active = pending ? [hold] : []
        let amount = try #require(pdf.pages[1].firstIndex { $0.x == 379 && $0.y == 769 })
        pdf.pages[1][amount].text = "12X34"
        var partial = try parse(pdf, bank: .bnb)
        let source = complete.rows[2]
        let repeated = ParsedRow(bookedAt: source.bookedAt, amount: source.amount,
                                 description: legacyName ? hold.merchantRaw : source.description)
        let extra = Array(repeating: repeated, count: count)
        partial.rows += extra
        complete.rows += extra
        func plan(_ statement: ParsedStatement) -> ImportPlan {
            ImportPlanner.plan(
                statement: statement, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
                existingFingerprints: previous, existingAccounts: [account],
                earliestTransactionDate: complete.rows.first?.bookedAt, recentTransactions: [],
                accountTransactions: active, walletName: "Наличные"
            )
        }
        let first = plan(partial)
        #expect(first.transactionsToSave.isEmpty)
        #expect(first.statement.warnings.contains { $0.message.contains("Отложены") })
        previous.formUnion(first.transactionsToSave.compactMap(\.fingerprint))
        let retry = plan(complete)
        #expect(retry.duplicates == (pending ? 2 : 3))
        #expect(retry.supersededHolds == (pending ? [hold.id] : []))
        let purchases = pending ? [source] + extra : extra
        #expect(retry.newTransactions.map(\.merchantRaw) == purchases.map(\.description))
        active = retry.newTransactions
        previous.formUnion(retry.transactionsToSave.compactMap(\.fingerprint))
        #expect(plan(complete).transactionsToSave.isEmpty)
    }

    @Test("Независимые стыки, повтор и действующий холд не влияют друг на друга",
          arguments: [false, true], [false, true])
    func repeatedDeferredPurchaseAcrossPages(existingRepeat: Bool, reverse: Bool) throws {
        var complete = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let (account, _, _) = try previousHold(in: complete)
        var legacy: [ParsedRow] = []
        var rows: [ParsedRow] = []
        for pending in [false, true] {
            var group = complete.rows
            let epoch = pending ? 86400.0 : 0
            for i in group.indices {
                group[i].bookedAt.addTimeInterval(epoch)
                if i > 0 { group[i].previousPageBreaks = [pending ? 4 : 2] }
            }
            var old = group
            old[1].description = "EAST"
            old[2].description = "PART-EAST SOUTH PART-SOUTH"
            old[2].isPending = pending
            let purchase = group[2]
            let extra = ParsedRow(bookedAt: purchase.bookedAt, amount: purchase.amount,
                                  description: pending && !existingRepeat ? old[2].description : purchase.description)
            if pending && existingRepeat { old.append(extra) }
            legacy += old
            group.append(extra)
            rows = reverse ? group + rows : rows + group
        }
        let history = ImportDeduplicator.fingerprints(for: legacy, accountID: account.id)
        var existing = Set(history)
        let found = legacy.firstIndex { $0.isPending }
        let position = try #require(found)
        let row = legacy[position]
        let hold = FinanceTransaction(accountID: account.id, bookedAt: row.bookedAt, amount: row.amount,
                                      merchantRaw: row.description, source: .imported, fingerprint: history[position], isPending: true)
        var active = [hold]
        complete.rows = rows
        func plan() -> ImportPlan {
            ImportPlanner.plan(
                statement: complete, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
                existingFingerprints: existing, existingAccounts: [account],
                earliestTransactionDate: legacy[0].bookedAt, recentTransactions: [],
                accountTransactions: active, walletName: "Наличные"
            )
        }
        let first = plan()
        #expect(first.supersededHolds == [hold.id])
        #expect(first.newTransactions.count == (existingRepeat ? 2 : 3))
        existing.formUnion(first.transactionsToSave.compactMap(\.fingerprint))
        active = first.newTransactions
        #expect(plan().transactionsToSave.isEmpty)
    }

    @Test("Оба действующих холда заменяются даже при смене номера повтора",
          arguments: [false, true], [false, true])
    func repeatedDeferredPurchaseTwoHolds(offset: Bool, legacyName: Bool) throws {
        try checkTwoHolds(offset: offset, legacyName: legacyName, distinctMCC: false)
        try checkTwoHolds(offset: offset, legacyName: legacyName, distinctMCC: true)
        try checkTwoHolds(offset: offset, legacyName: legacyName, distinctMCC: false, foreign: true, equal: true)
        try checkTwoHolds(offset: offset, legacyName: legacyName, distinctMCC: false, foreign: true)
    }

    private func checkTwoHolds(offset: Bool, legacyName: Bool, distinctMCC: Bool, foreign: Bool = false, equal: Bool = false) throws {
        var complete = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let (account, _, _) = try previousHold(in: complete)
        if distinctMCC { complete.rows[2].mcc = 5411 }
        if foreign { complete.rows[2].originalAmount = Money(minorUnits: -401, currency: .usd) }
        let source = complete.rows[2]
        let extra = ParsedRow(bookedAt: source.bookedAt, amount: source.amount,
                              originalAmount: foreign ? Money(minorUnits: equal ? -401 : -402, currency: .usd) : nil,
                              description: legacyName ? "PART-EAST SOUTH PART-SOUTH" : source.description,
                              mcc: distinctMCC ? 5912 : nil)
        complete.rows.append(extra)
        var old = complete.rows
        old[1].description = "EAST"
        old[2].description = "PART-EAST SOUTH PART-SOUTH"
        old[2].isPending = true
        old[3].isPending = true
        if offset { old[3].bookedAt.addTimeInterval(-3600) }
        let history = ImportDeduplicator.fingerprints(for: old, accountID: account.id)
        var previous = Set(history)
        let holds = [2, 3].map { index in
            FinanceTransaction(accountID: account.id, bookedAt: old[index].bookedAt, amount: old[index].amount,
                               originalAmount: old[index].originalAmount, merchantRaw: old[index].description,
                               mcc: old[index].mcc, source: .imported,
                               fingerprint: history[index], isPending: true)
        }
        func plan(_ active: [FinanceTransaction]) -> ImportPlan {
            ImportPlanner.plan(
                statement: complete, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
                existingFingerprints: previous, existingAccounts: [account],
                earliestTransactionDate: old[0].bookedAt, recentTransactions: [],
                accountTransactions: active, walletName: "Наличные"
            )
        }
        for waiting in [3, 2] {
            let postedDate = complete.rows[waiting].bookedAt
            complete.rows[waiting].bookedAt = old[waiting].bookedAt
            complete.rows[waiting].isPending = true
            let partial = plan(holds)
            #expect(partial.replacedHolds.map(\.id) == [holds[3 - waiting].id])
            #expect(partial.newTransactions.map(\.merchantRaw) == [complete.rows[5 - waiting].description])
            #expect(partial.newTransactions.map(\.mcc) == [complete.rows[5 - waiting].mcc])
            let initial = previous
            previous.formUnion(partial.transactionsToSave.compactMap(\.fingerprint))
            let active = [holds[waiting - 2]] + partial.newTransactions
            #expect(plan(active).transactionsToSave.isEmpty)
            complete.rows[waiting].bookedAt = postedDate
            complete.rows[waiting].isPending = false
            let finalPosting = plan(active)
            #expect(finalPosting.replacedHolds.map(\.id) == [holds[waiting - 2].id])
            #expect(finalPosting.newTransactions.map(\.merchantRaw) == [complete.rows[waiting].description])
            #expect(finalPosting.newTransactions.map(\.mcc) == [complete.rows[waiting].mcc])
            previous.formUnion(finalPosting.transactionsToSave.compactMap(\.fingerprint))
            #expect(plan(partial.newTransactions + finalPosting.newTransactions).transactionsToSave.isEmpty)
            previous = initial
        }
        // Обновление приложения могло произойти уже после проведения
        // одной из двух покупок. Обе исходные строки тогда из старой версии.
        for waiting in [2, 3] {
            let posted = 5 - waiting
            var mixed = old
            mixed[posted].isPending = false
            let history = ImportDeduplicator.fingerprints(for: mixed, accountID: account.id)
            let initial = previous
            previous = Set(history)
            let active = [2, 3].map { index in
                var item = holds[index - 2]
                item.isPending = mixed[index].isPending
                item.fingerprint = history[index]
                return item
            }
            let date = complete.rows[posted].bookedAt
            complete.rows[posted].bookedAt = mixed[posted].bookedAt
            let posting = plan(active)
            #expect(posting.replacedHolds.map(\.id) == [active[waiting - 2].id])
            #expect(posting.newTransactions.count == 1)
            if distinctMCC || (foreign && !equal) {
                #expect(posting.newTransactions.map(\.merchantRaw) == [complete.rows[waiting].description])
                #expect(posting.newTransactions.map(\.mcc) == [complete.rows[waiting].mcc])
                #expect(posting.newTransactions.map(\.originalAmount) == [complete.rows[waiting].originalAmount])
            }
            previous.formUnion(posting.transactionsToSave.compactMap(\.fingerprint))
            #expect(plan([active[posted - 2]] + posting.newTransactions).transactionsToSave.isEmpty)
            complete.rows[posted].bookedAt = date
            previous = initial
        }
        let first = plan(holds)
        #expect(first.replacedHolds.map(\.id) == holds.map(\.id))
        #expect(first.newTransactions.map(\.merchantRaw) == [source.description, extra.description])
        previous.formUnion(first.transactionsToSave.compactMap(\.fingerprint))
        #expect(plan(first.transactionsToSave).transactionsToSave.isEmpty)
    }

    @Test("После пересчёта курса повторная покупка не занимает место первого холда", arguments: [false, true])
    func revaluedAfterRepeat(deleted: Bool) throws {
        var complete = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let (account, _, hold) = try previousHold(in: complete)
        var first = complete.rows[2]
        first.amount = Money(minorUnits: -3498, currency: .byn)
        first.mcc = 5411
        first.originalAmount = Money(minorUnits: -401, currency: .usd)
        var extra = ParsedRow(bookedAt: first.bookedAt, amount: first.amount,
                              description: first.description, mcc: 5912)
        extra.originalAmount = Money(minorUnits: -402, currency: .usd)
        complete.rows[2] = first
        complete.rows.append(extra)
        var old = complete.rows
        old[1].description = "EAST"
        old[2].description = hold.merchantRaw
        old[2].isPending = true
        old[2].amount = Money(minorUnits: -3510, currency: .byn)
        let history = ImportDeduplicator.fingerprints(for: old, accountID: account.id)
        var existing = Set(history)
        var active = [2, 3].map { index in
            FinanceTransaction(accountID: account.id, bookedAt: old[index].bookedAt, amount: old[index].amount,
                               originalAmount: old[index].originalAmount, merchantRaw: old[index].description,
                               mcc: old[index].mcc, source: .imported, fingerprint: history[index], isPending: old[index].isPending)
        }
        func plan() -> ImportPlan {
            ImportPlanner.plan(
                statement: complete, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
                existingFingerprints: existing, existingAccounts: [account],
                earliestTransactionDate: old[0].bookedAt, recentTransactions: [],
                accountTransactions: active, walletName: "Наличные"
            )
        }
        if deleted { active.removeLast() }
        let posting = plan()
        #expect(posting.replacedHolds.map(\.id) == [active[0].id])
        #expect(posting.newTransactions.map(\.mcc) == [5411])
        existing.formUnion(posting.transactionsToSave.compactMap(\.fingerprint))
        active.removeFirst()
        active += posting.newTransactions
        #expect(plan().transactionsToSave.isEmpty)
    }

    @Test("Перестановка проведённых соседей с разными MCC не отменяет замену холда", arguments: [false, true])
    func reorderedPostedNeighbors(exchange: Bool) throws {
        var complete = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let (account, _, hold) = try previousHold(in: complete)
        complete.rows[2].mcc = 5411
        let purchase = complete.rows[2]
        if exchange { complete.rows[2].originalAmount = Money(minorUnits: -1000, currency: .usd) }
        for mcc in [5912, 5812] {
            complete.rows.append(ParsedRow(bookedAt: purchase.bookedAt, amount: purchase.amount,
                                            description: hold.merchantRaw, mcc: mcc))
        }
        var old = complete.rows
        old[1].description = "EAST"
        old[2].description = hold.merchantRaw
        old[2].isPending = true
        if exchange { old[2].amount = Money(minorUnits: -3510, currency: .byn) }
        let history = ImportDeduplicator.fingerprints(for: old, accountID: account.id)
        var existing = Set(history)
        var active = [2, 3, 4].map { index in
            FinanceTransaction(accountID: account.id, bookedAt: old[index].bookedAt, amount: old[index].amount,
                               originalAmount: old[index].originalAmount, merchantRaw: old[index].description, mcc: old[index].mcc,
                               source: .imported, fingerprint: history[index], isPending: old[index].isPending)
        }
        complete.rows.swapAt(3, 4)
        func plan() -> ImportPlan {
            ImportPlanner.plan(
                statement: complete, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
                existingFingerprints: existing, existingAccounts: [account],
                earliestTransactionDate: old[0].bookedAt, recentTransactions: [],
                accountTransactions: active, walletName: "Наличные"
            )
        }
        let posting = plan()
        #expect(posting.replacedHolds.map(\.id) == [active[0].id])
        #expect(posting.newTransactions.map(\.mcc) == [5411])
        existing.formUnion(posting.transactionsToSave.compactMap(\.fingerprint))
        active.removeFirst()
        active += posting.newTransactions
        #expect(plan().transactionsToSave.isEmpty)
    }

    @Test("Переоценка первой покупки не перехватывает точное проведение второго холда", arguments: [0, 1, 2, 3, 4], [0, 60])
    func exactBeforeExchange(variant: Int, offset: Int) throws {
        let both = variant == 1
        var complete = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let (account, _, hold) = try previousHold(in: complete)
        let euro = Money(minorUnits: -1000, currency: Currency(code: "EUR"))
        complete.rows[2].originalAmount = euro
        complete.rows[2].amount = Money(minorUnits: -3498, currency: .byn)
        complete.rows.append(ParsedRow(bookedAt: complete.rows[2].bookedAt,
                                        amount: Money(minorUnits: -3510, currency: .byn), originalAmount: euro,
                                        description: hold.merchantRaw))
        complete.rows[3].bookedAt.addTimeInterval(Double(offset))
        if both {
            complete.rows[3].amount = complete.rows[2].amount
            complete.rows[3].description = complete.rows[2].description
        }
        var old = complete.rows
        old[1].description = "EAST"
        old[2].isPending = true
        old[2].amount = Money(minorUnits: -3510, currency: .byn)
        if both {
            old[2].description = hold.merchantRaw
            old[3].amount = old[2].amount
        }
        if variant == 4 { old[2].description = hold.merchantRaw }
        if variant == 3 {
            old[2].description = hold.merchantRaw
            old[2].mcc = 5411
            old[3].mcc = 5912
            complete.rows[2].mcc = nil
            complete.rows[3].mcc = 5912
        }
        old[3].isPending = true
        let history = ImportDeduplicator.fingerprints(for: old, accountID: account.id)
        var existing = Set(history)
        var active = [2, 3].map { index in
            FinanceTransaction(accountID: account.id, bookedAt: old[index].bookedAt, amount: old[index].amount,
                               originalAmount: euro, merchantRaw: old[index].description, mcc: old[index].mcc, source: .imported,
                               fingerprint: history[index], isPending: true)
        }
        func plan() -> ImportPlan {
            ImportPlanner.plan(
                statement: complete, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
                existingFingerprints: existing, existingAccounts: [account],
                earliestTransactionDate: old[0].bookedAt, recentTransactions: [],
                accountTransactions: active, walletName: "Наличные"
            )
        }
        if variant == 2 || variant == 3 { complete.rows[3].amount = complete.rows[2].amount }
        let posting = plan()
        // Вариант 4 без сдвига времени даёт два неразличимых холда.
        // У второй покупки без смены курса остался точный отпечаток с номером 0.
        let expected = variant == 4 && offset == 0 ? [active[1].id, active[0].id] : active.map(\.id)
        #expect(posting.replacedHolds.map(\.id) == expected)
        #expect(posting.newTransactions.map(\.amount) == [complete.rows[2].amount, complete.rows[3].amount])
        existing.formUnion(posting.transactionsToSave.compactMap(\.fingerprint))
        active = posting.newTransactions
        #expect(plan().transactionsToSave.isEmpty)
    }

    @Test("Соседний холд с другим отпечатком не заменяет и не откладывает покупку на стыке страниц",
          arguments: [false, true])
    func previousVersionExactOnly(incomplete: Bool) throws {
        var statement = try parse(fixture(.bnb, .pageWrap), bank: .bnb)
        let (account, previous, hold) = try previousHold(in: statement)
        if incomplete {
            statement.warnings.append(ParseWarning(line: 2, reason: .unreadableTransaction(number: 2, details: "SHOP")))
        }
        var mismatched = hold
        mismatched.mcc = 5912
        let unrelated = FinanceTransaction(
            accountID: account.id, bookedAt: hold.bookedAt.addingTimeInterval(-3600), amount: hold.amount,
            merchantRaw: hold.merchantRaw, mcc: 5411, source: .imported, fingerprint: "p-other", isPending: true
        )
        let guarded = ImportPlanner.plan(
            statement: statement, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
            existingFingerprints: previous.union(["p-other"]), existingAccounts: [account],
            earliestTransactionDate: statement.rows.first?.bookedAt, recentTransactions: [],
            accountTransactions: [mismatched, unrelated], walletName: "Наличные"
        )
        #expect(guarded.replacedHolds.isEmpty)
        #expect(guarded.statement.warnings == statement.warnings)
        #expect(guarded.newTransactions.map(\.merchantRaw) == ["SOUTH PART-SOUTH"])
    }

    @Test("Белинвестбанк без кода авторизации сверяет прежнее описание на границе листов",
          arguments: [false, true])
    func previousVersionWithoutReference(_ both: Bool) throws {
        var pdf = fixture(.belinvestbank, .pageWrap)
        for i in pdf.pages.indices {
            pdf.pages[i].removeAll { $0.text == "111111" || (both && $0.text == "111112") }
        }
        let statement = try parse(pdf, bank: .belinvestbank)
        var old = statement.rows
        try #require(old.count == 3)
        #expect(old[1].bankReference == nil)
        old[1].description = "EAST"
        #expect(old[2].description == "NORTH PART-NORTH")
        let account = Account.ID()
        let previous = Set(ImportDeduplicator.fingerprints(for: old, accountID: account))
        #expect(ImportDeduplicator.split(statement.rows, accountID: account, existing: previous).new.isEmpty)
    }

    @Test("Белинвестбанк не дублирует прежнее зачисление, когда старый импорт пропустил соседа",
          arguments: [false, true], [0, 1, 2, 3])
    func previousSkippedNeighbor(_ noReference: Bool, blocked: Int) throws {
        var pdf = fixture(.belinvestbank, .pageWrap)
        if blocked == 1 {
            let first = BelinvestbankParserTests.card().pages[0].filter { $0.y >= 236 && $0.y < 279 }
            for var word in first {
                word.y += 95
                pdf.pages[0].append(word)
            }
        }
        for i in pdf.pages.indices {
            pdf.pages[i].removeAll { $0.text == "111111" || (noReference && $0.text == "111112") }
        }
        let amount = try #require(pdf.pages[1].firstIndex { $0.x == 390 && $0.y == 76 })
        pdf.pages[1][amount].text = "-0.01/"
        pdf.text("0.00 BYN", x: 390, y: 90)
        if blocked >= 2 {
            // До первого проведённого платежа на втором листе могут быть блокировки.
            let count = blocked - 1
            for i in pdf.pages[1].indices where (76..<160).contains(pdf.pages[1][i].y) {
                pdf.pages[1][i].y += CGFloat(count) * 55
            }
            let first = BelinvestbankParserTests.card().pages[0].filter { $0.y >= 236 && $0.y < 279 }
            for index in 0..<count {
                for var word in first {
                    word.y += CGFloat(index) * 55 - 160
                    pdf.pages[1].append(word)
                }
            }
        }
        let file = try parse(pdf, bank: .belinvestbank)
        try #require(file.rows.count == 3)
        #expect(file.rows[1].description == "EAST PART-EAST" && file.rows[1].bankReference == nil)
        #expect(file.warnings.contains { !$0.isInformational } == (blocked != 0))
        let bank = BankParsersBY.belinvestbank
        // При пропуске строки прежняя версия не вычисляла остатки по цепочке.
        var old = file
        old.rows.removeLast()
        old.rows[1].description = "EAST"
        old.openingBalance = nil
        old.closingBalance = nil
        var account = ImportPlanner.proposedAccount(for: old, bank: bank, now: .now)
        #expect(account.openingBalance.isZero)
        func plan(_ statement: ParsedStatement, _ saved: [FinanceTransaction]) -> ImportPlan {
            ImportPlanner.plan(
                statement: statement, bank: bank, account: account, isNewAccount: saved.isEmpty,
                existingFingerprints: Set(saved.compactMap(\.fingerprint)), existingAccounts: saved.isEmpty ? [] : [account],
                earliestTransactionDate: saved.map(\.bookedAt).min(), recentTransactions: [],
                accountTransactions: saved, walletName: "Наличные"
            )
        }
        let history = plan(old, []).newTransactions
        // Наличие независимой покупки SOUTH не требуется для проверки
        // двух строк на стыке и восстановления начального остатка.
        let only = plan(file, [history[1]])
        #expect(only.duplicates == 1 && only.updatesOpeningBalance)
        #expect(only.newTransactions.map(\.merchantRaw) == ["SOUTH PART-SOUTH", "NORTH PART-NORTH"])
        let updated = plan(file, history)
        #expect(updated.newTransactions.map(\.merchantRaw) == ["NORTH PART-NORTH"])
        #expect(updated.duplicates == 2 && updated.updatesOpeningBalance)
        #expect(updated.previousOpeningBalance?.isZero == true)
        account = updated.account
        let actual = (history + updated.transactionsToSave).reduce(account.openingBalance.minorUnits) { $0 + $1.amount.minorUnits }
        #expect(actual == 11_232)
        let replay = plan(file, history + updated.transactionsToSave)
        #expect(replay.transactionsToSave.isEmpty && replay.duplicates == file.rows.count)
    }

    @Test("Белинвестбанк восстанавливает прежнее описание между двумя переносами")
    func belinvestTwoPageBreaks() throws {
        var pdf = fixture(.belinvestbank, .pageWrap)
        var last = pdf.pages[1]
        pdf.pages = [pdf.pages[0]]
        for i in last.indices where last[i].text == "Стр. 2" { last[i].text = "Стр. 3" }
        let middle = pdf.pages[0].filter { $0.y >= 750 && $0.y < 800 && $0.text != "111111" }
        pdf.pages[0].removeAll { $0.y >= 750 || $0.text == "PART-SOUTH" }
        for i in pdf.pages[0].indices where pdf.pages[0][i].y >= 236 {
            pdf.pages[0][i].y += 514
        }
        pdf.text("Стр. 1", x: 545, y: 809)
        pdf.pages.append(middle)
        pdf.text("PART-SOUTH", x: 286, y: 31)
        pdf.text("Стр. 2", x: 545, y: 809)
        pdf.pages.append(last)
        let rows = try parse(pdf, bank: .belinvestbank).rows
        try #require(rows.count == 3)
        #expect(rows.map(\.description) == ["SOUTH PART-SOUTH", "EAST PART-EAST", "NORTH PART-NORTH"])
        #expect(rows[1].bankReference == nil && rows[1].previousPageDescription == "EAST")
        var old = rows
        old[0].description = "SOUTH"
        old[1].description = "EAST"
        let account = Account.ID()
        let previous = Set(ImportDeduplicator.fingerprints(for: old, accountID: account))
        #expect(ImportDeduplicator.split(rows, accountID: account, existing: previous).new.isEmpty)
    }

    @Test("Суммы и принадлежность каждого фрагмента описания", arguments: Bank.allCases, Variant.allCases)
    func rows(_ bank: Bank, _ variant: Variant) throws {
        let statement = try parse(fixture(bank, variant), bank: bank)
        try checkRows(statement, bank: bank, big: variant == .thousands)
        #expect(statement.warnings.isEmpty, "\(statement.warnings)")
    }

    private func checkRows(_ statement: ParsedStatement, bank: Bank, big: Bool = false, hasTail: Bool = true,
                           south: String = "SOUTH") throws {
        let east = hasTail ? "EAST PART-EAST" : "EAST"
        var notes = ["NORTH PART-NORTH", east, "\(south) PART-SOUTH"]
        if bank == .belinvestbank { notes.reverse() }
        if bank == .belarusbank {
            notes = ["Оплата NORTH PART-NORTH", "Возврат \(east)", "Оплата SOUTH PART-SOUTH"]
        }
        let amounts: [Int64] = [-1, big ? 123_456 : 1_234, -1]
        #expect(statement.rows.map(\.description) == notes)
        #expect(statement.rows.map(\.amount.minorUnits) == amounts)
        #expect(statement.openingBalance?.minorUnits == 10_000)
        #expect(statement.closingBalance?.minorUnits == (big ? 133_454 : 11_232))

        let info = try #require(BankParsersBY.banks.first { $0.id == "by." + bank.rawValue })
        let plan = ImportPlanner.plan(
            statement: statement, bank: info, account: ImportPlanner.proposedAccount(for: statement, bank: info),
            isNewAccount: true, existingFingerprints: [], existingAccounts: [], earliestTransactionDate: nil,
            recentTransactions: [], walletName: "Наличные"
        )
        let rule = CategoryRule(conditions: [.merchantContains("PART-EAST")], categoryID: FinanceCategory.ID(), origin: .user)
        #expect(plan.newTransactions.map(\.merchantRaw) == notes)
        #expect(plan.newTransactions.map(\.amount.minorUnits) == amounts)
        #expect(plan.newTransactions.filter { rule.matches($0) }.map(\.merchantRaw) == (hasTail ? [notes[1]] : []))
    }

    @Test("БНБ сохраняет минусы над первой датой листа в одной или обеих колонках сумм",
          arguments: ["-", "−"], [false, true])
    func signAboveDate(_ minus: String, _ bothColumns: Bool) throws {
        for headerless in [true, false] {
            try checkSigns(minus, bothColumns, headerless)
            if !headerless { try checkSigns(minus, bothColumns, headerless, amountBelow: true) }
        }
    }

    private func checkSigns(_ minus: String, _ bothColumns: Bool, _ headerless: Bool, amountBelow: Bool = false) throws {
        var pdf = fixture(.bnb, .amountWrap)
        let i = try #require(pdf.pages[2].firstIndex { $0.x == 379 && $0.text == "- 0.01" })
        pdf.pages[2][i].text = "0.01"
        if amountBelow {
            pdf.pages[2][i].y = 130
            let code = try #require(pdf.pages[2].firstIndex { $0.x == 384 && $0.text == "BYN" })
            pdf.pages[2][code].y = 140
        }
        pdf.text(minus, x: 379, y: 110)
        if bothColumns {
            let amount = try #require(pdf.pages[2].firstIndex { $0.x == 325 && $0.text == "-0.01" })
            pdf.pages[2][amount].text = "0.01"
            pdf.text(minus, x: 325, y: 110)
            // В другой валюте парсер сохраняет исходную сумму, и можно проверить оба знака.
            let currency = try #require(pdf.pages[2].firstIndex { $0.x == 339 && $0.text == "BYN" })
            pdf.pages[2][currency].text = "USD"
        }
        if headerless { pdf.pages[2].removeAll { $0.y < 90 } }
        let statement = try parse(pdf, bank: .bnb)
        try checkRows(statement, bank: .bnb)
        if bothColumns {
            #expect(statement.rows.last?.originalAmount == Money(minorUnits: -1, currency: .usd))
        }
        #expect(statement.warnings.isEmpty, "\(statement.warnings)")
    }

    @Test("БНБ откладывает строки по сторонам разрыва суммы и сохраняет следующий платёж",
          arguments: [false, true], [325, 379])
    func splitBNBAmount(withoutHeader: Bool, column: Int) throws {
        var pdf = fixture(.bnb, .pageWrap)
        if withoutHeader { pdf.pages[2].removeAll { $0.y < 90 } }
        let amount = try #require(pdf.pages[1].firstIndex { $0.x == CGFloat(column) && $0.y == 769 })
        pdf.pages[1][amount].text = "12.3"
        pdf.text("4", x: CGFloat(column), y: 94)
        // После двух повреждённых сумм идёт ещё одна, отдельная покупка.
        let fourth = pdf.pages[2].filter { (120...130).contains($0.y) }
        for var item in fourth {
            item.y += 52
            item.text = item.text.replacingOccurrences(of: "SOUTH", with: "WEST")
            pdf.pages[2].append(item)
        }
        let file = try parse(pdf, bank: .bnb)
        #expect(file.rows.map(\.description) == ["NORTH PART-NORTH", "WEST PART-WEST"])
        #expect(file.rows.map(\.amount.minorUnits) == [-1, -1])
        #expect(file.warnings.contains { !$0.isInformational && $0.reason == .unassignedAmount(page: 3) })
    }

    @Test("БНБ проверяет следующий разрыв копеек и после неполной страницы без шапки",
          arguments: [false, true], [325, 379])
    func repeatedSplitBNBAmount(finalHeader: Bool, column: Int) throws {
        var pdf = fixture(.bnb, .pageWrap)
        let next = pdf.pages[2]
        let credit = try #require(pdf.pages[1].firstIndex { $0.x == 379 && $0.y == 769 })
        pdf.pages[1][credit].text = "12.3"
        pdf.pages[2].removeAll { $0.y < 90 }
        pdf.text("4", x: 379, y: 94)
        for var item in next where (120...130).contains(item.y) {
            item.y += 649
            item.text = item.text.replacingOccurrences(of: "SOUTH", with: "WEST")
            if item.y == 769 && (item.x == 325 || item.x == 379) { item.text = "-12.3" }
            pdf.pages[2].append(item)
        }
        pdf.pages.append(next.filter { finalHeader || $0.y >= 90 })
        pdf.text("4", x: CGFloat(column), y: 94)
        let file = try parse(pdf, bank: .bnb)
        #expect(file.rows.map(\.description) == ["NORTH PART-NORTH"])
        for page in [3, 4] {
            #expect(file.warnings.contains { !$0.isInformational && $0.reason == .unassignedAmount(page: page) })
        }
    }

    @Test("У БНБ последняя цифра суммы попала на лист без единой операции",
          arguments: [false, true], ["12.3", "12,3", "12."])
    func finalPageWithoutPayment(header: Bool, partial: String) throws {
        var pdf = fixture(.bnb, .pageWrap)
        let amount = try #require(pdf.pages[1].firstIndex { $0.x == 379 && $0.y == 769 })
        pdf.pages[1][amount].text = partial
        let closing = try #require(pdf.pages[0].firstIndex { $0.x == 249 && $0.y == 735 })
        pdf.pages[0][closing].text = "112.33 BYN"
        pdf.pages[2].removeAll { !($0.text == "PART-EAST" || $0.text == "3/3" || (header && $0.y < 90)) }
        pdf.text(partial == "12." ? "34" : "4", x: 379, y: 94)
        let file = try parse(pdf, bank: .bnb)
        #expect(file.rows.map(\.description) == ["NORTH PART-NORTH"])
        #expect(file.warnings.contains { !$0.isInformational && $0.reason == .unassignedAmount(page: 3) })
    }

    @Test("Первая дата листа БНБ между цифрами копеек относится к той же операции")
    func fractionAcrossFirstDate() throws {
        var pdf = fixture(.bnb, .amountWrap)
        let i = try #require(pdf.pages[2].firstIndex { $0.x == 379 && $0.text == "- 0.01" })
        pdf.pages[2][i].text = "1"
        pdf.text("- 0.0", x: 379, y: 110)
        let statement = try parse(pdf, bank: .bnb)
        try checkRows(statement, bank: .bnb)
        #expect(statement.warnings.isEmpty)
    }

    @Test("Верхняя строка с названием не отменяет знаки денежных колонок БНБ")
    func signWithMerchant() throws {
        var pdf = fixture(.bnb, .amountWrap)
        for x: CGFloat in [325, 379] {
            let item = try #require(pdf.pages[2].firstIndex { $0.x == x && $0.text.contains("0.01") })
            pdf.pages[2][item].text = "0.01"
            pdf.text("-", x: x, y: 110)
        }
        pdf.text("SHOP", x: 263, y: 110)
        let statement = try parse(pdf, bank: .bnb)
        #expect(statement.rows.map(\.amount.minorUnits) == [-1, 1_234, -1])
        #expect(statement.rows.last?.description == "SHOP SOUTH PART-SOUTH")
    }

    @Test("Неоднозначный остаток исключает сверку", arguments: [Bank.alfabank, .belarusbank])
    func badBalance(_ bank: Bank) throws {
        var pdf = fixture(bank, .comma)
        let i = try #require(pdf.pages[0].firstIndex { $0.text.contains("конец периода") })
        pdf.pages[0][i].text = pdf.pages[0][i].text.replacingOccurrences(of: "112,32", with: "112,321")
        let statement = try parse(pdf, bank: bank)
        #expect(statement.openingBalance?.minorUnits == 10_000)
        #expect(statement.closingBalance == nil)
        #expect(statement.warnings.contains { $0.message.contains("сверка не выполнена") })
    }

    @Test("К последней цифре копеек на переносе может примыкать код валюты")
    func fractionAndCurrency() throws {
        var pdf = fixture(.bnb, .amountWrap)
        let i = pdf.pages.count - 2
        let first = try #require(pdf.pages[i].firstIndex { $0.text == "12." })
        let second = try #require(pdf.pages[i].firstIndex { $0.text == "34" })
        let y = pdf.pages[i][second].y
        pdf.pages[i][first].text = "12.3"
        pdf.pages[i][second].text = "4BYN"
        pdf.pages[i].removeAll { $0.text == "BYN" && $0.x == 384 && $0.y > y }
        let statement = try parse(pdf, bank: .bnb)
        try checkRows(statement, bank: .bnb)
        #expect(statement.warnings.isEmpty)
    }

    @Test("Перенос между цифрами копеек", arguments: [Bank.bnb, .belarusbank], ["12.3", "12,3"])
    func splitFraction(_ bank: Bank, _ first: String) throws {
        var pdf = fixture(bank, .amountWrap)
        let page = pdf.pages.count - 2
        let upper = try #require(pdf.pages[page].firstIndex { $0.text == "12." })
        let lower = try #require(pdf.pages[page].firstIndex { $0.text == "34" })
        pdf.pages[page][upper].text = first
        pdf.pages[page][lower].text = "4"
        let statement = try parse(pdf, bank: bank)
        try checkRows(statement, bank: bank)
        #expect(statement.warnings.isEmpty, "\(statement.warnings)")
    }

    @Test("Пропуск в печатной нумерации запрещает перенос на соседний лист PDF",
          arguments: [Bank.alfabank, .bnb, .belinvestbank])
    func skippedPrintedPage(_ bank: Bank) throws {
        var pdf = fixture(bank, .pageWrap)
        let numbers = [
            "1 / 2": "1 / 3", "2 / 2": "3 / 3",
            "1/3": "1/4", "2/3": "2/4", "3/3": "4/4", "Стр. 2": "Стр. 3",
        ]
        for page in pdf.pages.indices {
            for i in pdf.pages[page].indices {
                if let value = numbers[pdf.pages[page][i].text] { pdf.pages[page][i].text = value }
            }
        }
        let statement = try parse(pdf, bank: bank)
        try checkRows(statement, bank: bank, hasTail: false)
        #expect(statement.warnings.contains { $0.message.contains("Страница \(pdf.pages.count)") })
    }

    @Test("Альфа не присоединяет спорный фрагмент к новой операции и сохраняет её дату",
          arguments: ["SOUTH", "20261001 Покупка товара SOUTH"])
    func ambiguousCenteredNote(_ note: String) throws {
        var pdf = fixture(.alfabank, .pageWrap)
        let fragment = try #require(pdf.pages[1].firstIndex { $0.text == "PART-EAST" })
        pdf.pages[1][fragment].y = 102
        let next = try #require(pdf.pages[1].firstIndex { $0.text == "SOUTH" })
        pdf.pages[1][next].text = note
        let statement = try parse(pdf, bank: .alfabank)
        try checkRows(statement, bank: .alfabank, hasTail: false,
                      south: note == "SOUTH" ? note : "Покупка товара SOUTH")
        let last = try #require(statement.rows.last)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Minsk"))
        let date = calendar.dateComponents([.year, .month, .day], from: last.bookedAt)
        #expect(date == DateComponents(year: 2026, month: 10, day: note == "SOUTH" ? 3 : 1))
        var old = statement.rows
        try #require(old.count == 3)
        old[2].description = "PART-EAST " + note + " PART-SOUTH"
        old[2].bookedAt = try #require(calendar.date(from: DateComponents(year: 2026, month: 10, day: 3)))
        let account = Account.ID()
        let previous = Set(ImportDeduplicator.fingerprints(for: old, accountID: account))
        #expect(ImportDeduplicator.split(statement.rows, accountID: account, existing: previous).new.isEmpty)
        let repeated = ParsedRow(bookedAt: last.bookedAt, amount: last.amount, description: last.description)
        let history = Set(ImportDeduplicator.fingerprints(for: old + [repeated], accountID: account))
        let result = ImportDeduplicator.split(statement.rows + [repeated], accountID: account, existing: history)
        #expect(result.new.isEmpty && result.duplicates.count == 4)
        #expect(statement.warnings.contains { $0.message.contains("Страница 2") })
    }

    @Test("Начало примечания над первой датой выписки сохраняется без переноса с другого листа")
    func firstPageNote() throws {
        var pdf = AlfabankParserTests.statement()
        pdf.pages[0].removeAll { $0.text == "MARKET" }
        let statement = try parse(pdf, bank: .alfabank)
        #expect(statement.rows.first?.description == "MINSK Покупка товара / получение услуг SHOP TEST")
        #expect(statement.warnings.isEmpty)
    }

    @Test("У Беларусбанка фрагмент суммы на другом листе не становится частью соседнего платежа",
          arguments: ["4", "34"], [0, 1])
    func splitBelarusbankAmount(_ fragment: String, uncertain: Int) throws {
        var pdf = fixture(.belarusbank, .pageWrap)
        let amount = try #require(pdf.pages[0].firstIndex { $0.x == 512 && $0.y == 786 })
        pdf.pages[0][amount].text = fragment == "4" ? "12.3" : "12."
        pdf.text(fragment, x: 512, y: 94, .right)
        var document = try PDFStatementReader.document(from: pdf.data(), fileName: "test.pdf")
        guard case var .layout(layout) = document.content else {
            Issue.record("Ожидался PDF")
            return
        }
        layout.pages[0].uncertainWords = uncertain
        document.content = .layout(layout)
        let file = try BelarusbankParser().parse(document)
        #expect(file.rows.map(\.description) == ["Оплата NORTH PART-NORTH"])
        #expect(file.warnings.contains { !$0.isInformational && $0.reason == .unassignedAmount(page: 2) })
    }

    @Test("БНБ без шапки раньше пропускал покупку с запятой в сумме операции или остатке",
          arguments: [4, 6])
    func previousSkippedBNB(_ column: Int) throws {
        var pdf = fixture(.bnb, .pageWrap)
        pdf.pages[2].removeAll { $0.y < 90 }
        let closing = try #require(pdf.pages[0].firstIndex { $0.x == 249 && $0.y == 735 })
        pdf.pages[0][closing].text = "124.67 BYN"
        for i in pdf.pages[2].indices {
            var word = pdf.pages[2][i]
            word.text = word.text.replacingOccurrences(of: "03.10.2026", with: "02.10.2026")
                .replacingOccurrences(of: "SOUTH", with: "EAST")
            if word.x == 325 && word.y == 120 { word.text = column == 4 ? "12,34" : "12.34" }
            if word.x == 379 && word.y == 120 { word.text = "12.34" }
            if word.x == 416 && word.y == 120 { word.text = column == 6 ? "124,67 BYN" : "124.67" }
            pdf.pages[2][i] = word
        }
        let file = try parse(pdf, bank: .bnb)
        try #require(file.rows.count == 3 && file.warnings.isEmpty)
        let bank = BankParsersBY.bnb
        let account = ImportPlanner.proposedAccount(for: file, bank: bank)
        var old = Array(file.rows.prefix(2))
        old[1].description = "EAST"
        let hashes = ImportDeduplicator.fingerprints(for: old, accountID: account.id)
        let history = zip(old, hashes).map { row, key in
            FinanceTransaction(accountID: account.id, bookedAt: row.bookedAt, amount: row.amount,
                               merchantRaw: row.description, mcc: row.mcc, source: .imported, fingerprint: key)
        }
        func plan(_ saved: [FinanceTransaction]) -> ImportPlan {
            ImportPlanner.plan(
                statement: file, bank: bank, account: account, isNewAccount: false,
                existingFingerprints: Set(saved.compactMap(\.fingerprint)), existingAccounts: [account],
                earliestTransactionDate: saved[0].bookedAt, recentTransactions: [], accountTransactions: saved,
                walletName: "Наличные"
            )
        }
        let first = plan(history)
        #expect(first.newTransactions.map(\.merchantRaw) == ["EAST PART-EAST"])
        #expect(first.statement.warnings.isEmpty)
        let replay = plan(history + first.transactionsToSave)
        #expect(!replay.hasChanges && replay.duplicates == 3 && replay.statement.warnings.isEmpty)
    }

    @Test("БНБ сохраняет хвост описания и без повторной шапки")
    func headerlessContinuation() throws {
        var pdf = fixture(.bnb, .pageWrap)
        pdf.pages[2].removeAll { $0.y < 90 }
        let statement = try parse(pdf, bank: .bnb)
        #expect(statement.rows.map(\.description) == ["NORTH PART-NORTH", "EAST PART-EAST", "SOUTH PART-SOUTH"])
        #expect(statement.warnings.isEmpty)
    }

    @Test("БНБ без шапки сверяет пару старых описаний без удалённого фрагмента")
    func previousVersionHeaderless() throws {
        var pdf = fixture(.bnb, .pageWrap)
        pdf.pages[2].removeAll { $0.y < 90 }
        let rows = try parse(pdf, bank: .bnb).rows
        try #require(rows.count == 3)
        var old = rows
        old[1].description = "EAST"
        old[2].description = "SOUTH PART-SOUTH"
        let account = Account.ID()
        let previous = ImportDeduplicator.fingerprints(for: old, accountID: account)
        let updated = ImportDeduplicator.split(rows, accountID: account, existing: Set(previous))
        #expect(updated.new.isEmpty && updated.duplicates.count == 3)
        let unpaired = ImportDeduplicator.split(rows, accountID: account, existing: [previous[1]])
        #expect(unpaired.new.count == 3)
    }

    @Test("БНБ без шапки сохраняет хвост предыдущей покупки перед отдельным минусом новой")
    func headerlessTailBeforeSign() throws {
        var pdf = fixture(.bnb, .pageWrap)
        pdf.pages[2].removeAll { $0.y < 90 }
        let tail = try #require(pdf.pages[2].firstIndex { $0.text == "PART-EAST" })
        pdf.pages[2][tail].y = 60
        let amount = try #require(pdf.pages[2].firstIndex { $0.x == 379 && $0.text == "- 0.01" })
        pdf.pages[2][amount].text = "0.01"
        pdf.text("-", x: 379, y: 110)
        let statement = try parse(pdf, bank: .bnb)
        try checkRows(statement, bank: .bnb)
        #expect(statement.warnings.isEmpty)
    }

    @Test("Перенос и центрированное примечание новой операции не перемешиваются")
    func centeredNote() throws {
        var pdf = fixture(.alfabank, .pageWrap)
        pdf.text("SHOP", x: 90, y: 102)
        let statement = try parse(pdf, bank: .alfabank)
        #expect(statement.rows.map(\.description) == ["NORTH PART-NORTH", "EAST PART-EAST", "SHOP SOUTH PART-SOUTH"])
        #expect(statement.warnings.isEmpty)
    }

    @Test("Через пустой лист описание не продолжается", arguments: Bank.allCases)
    func skippedPage(_ bank: Bank) throws {
        var pdf = fixture(bank, .pageWrap)
        pdf.pages.insert([], at: pdf.pages.count - 1)
        let statement = try parse(pdf, bank: bank)
        try checkRows(statement, bank: bank, hasTail: false)
        #expect(statement.warnings.contains { $0.message.contains("Страница \(pdf.pages.count)") })
    }

    @Test("Текст сразу в двух колонках нельзя отдать ни одному из соседних платежей")
    func mixedColumns() throws {
        var pdf = fixture(.bnb, .pageWrap)
        pdf.text("Другое", x: 173, y: 90)
        let statement = try parse(pdf, bank: .bnb)
        #expect(statement.rows.map(\.description) == ["NORTH PART-NORTH", "EAST", "SOUTH PART-SOUTH"])
        #expect(statement.warnings.count == 1)
        var old = statement.rows
        try #require(old.count == 3)
        old[2].description = "Другое Безналичная оплата PART-EAST SOUTH PART-SOUTH"
        let account = Account.ID()
        let previous = ImportDeduplicator.fingerprints(for: old, accountID: account)
        let result = ImportDeduplicator.split(statement.rows, accountID: account, existing: Set(previous))
        #expect(result.new.isEmpty && result.duplicates.count == 3)
        #expect(ImportDeduplicator.split(statement.rows, accountID: account, existing: [previous[2]]).new.count == 3)
    }

    @Test("Неоднозначная или повреждённая сумма пропускается с предупреждением",
          arguments: Bank.allCases, ["1,234", "1.234", "1,2.34", "1 2.34", "12.3 4", "12X34"])
    func badAmount(_ bank: Bank, _ value: String) throws {
        var pdf = fixture(bank, .comma)
        let page = pdf.pages.count - 2
        for i in pdf.pages[page].indices {
            pdf.pages[page][i].text = pdf.pages[page][i].text.replacingOccurrences(of: "12,34", with: value)
        }
        let statement = try parse(pdf, bank: bank)
        #expect(statement.rows.map(\.amount.minorUnits) == [-1, -1])
        #expect(statement.warnings.contains { $0.message.contains("операцию №2") })
    }

    @Test("Неоднозначная комиссия и чужая валюта счёта не проходят проверку",
          arguments: ["1,234 BYN", "0.00 USD", "0.0.0 BYN"])
    func badFee(_ fee: String) throws {
        var pdf = fixture(.belinvestbank, .amountWrap)
        let i = try #require(pdf.pages[0].firstIndex { $0.text == "0.00 BYN" })
        pdf.pages[0][i].text = fee
        let statement = try parse(pdf, bank: .belinvestbank)
        #expect(statement.rows.map(\.amount.minorUnits) == [-1, -1])
        #expect(statement.warnings.contains { $0.message.contains("операцию №2") })
    }

    @Test("После переноса Белинвестбанк сохраняет ненулевую комиссию и исходную валюту")
    func wrappedFee() throws {
        var pdf = fixture(.belinvestbank, .amountWrap)
        let changes = ["12.34 BYN": "4,00 USD", "0.00 BYN": "0,50 BYN", "112.33": "111,83",
                       "112.32": "111.82", "Расход: 0.02 BYN": "Расход: 0.52 BYN"]
        for page in pdf.pages.indices {
            for i in pdf.pages[page].indices {
                if let value = changes[pdf.pages[page][i].text] { pdf.pages[page][i].text = value }
            }
        }
        let statement = try parse(pdf, bank: .belinvestbank)
        #expect(statement.rows.map(\.amount.minorUnits) == [-1, 1_234, -50, -1])
        let payment = try #require(statement.rows.first { $0.description == "EAST PART-EAST" })
        #expect(payment.originalAmount == Money(minorUnits: 400, currency: .usd))
        #expect(statement.rows.contains { $0.description == "Комиссия: EAST PART-EAST" })
        #expect(statement.warnings.isEmpty, "\(statement.warnings)")
    }
}
