import BankParsersBY
import Domain
import Foundation
import StatementImport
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

    @Test("Суммы и принадлежность каждого фрагмента описания", arguments: Bank.allCases, Variant.allCases)
    func rows(_ bank: Bank, _ variant: Variant) throws {
        let statement = try parse(fixture(bank, variant), bank: bank)
        var notes = ["NORTH PART-NORTH", "EAST PART-EAST", "SOUTH PART-SOUTH"]
        if bank == .belinvestbank { notes.reverse() }
        if bank == .belarusbank {
            notes = ["Оплата NORTH PART-NORTH", "Возврат EAST PART-EAST", "Оплата SOUTH PART-SOUTH"]
        }
        let amounts: [Int64] = [-1, variant == .thousands ? 123_456 : 1_234, -1]
        #expect(statement.rows.map(\.description) == notes)
        #expect(statement.rows.map(\.amount.minorUnits) == amounts)
        #expect(statement.openingBalance?.minorUnits == 10_000)
        #expect(statement.closingBalance?.minorUnits == (variant == .thousands ? 133_454 : 11_232))
        #expect(statement.warnings.isEmpty, "\(statement.warnings)")

        let info = try #require(BankParsersBY.banks.first { $0.id == "by." + bank.rawValue })
        let plan = ImportPlanner.plan(
            statement: statement, bank: info, account: ImportPlanner.proposedAccount(for: statement, bank: info),
            isNewAccount: true, existingFingerprints: [], existingAccounts: [], earliestTransactionDate: nil,
            recentTransactions: [], walletName: "Наличные"
        )
        let rule = CategoryRule(conditions: [.merchantContains("PART-EAST")], categoryID: FinanceCategory.ID(), origin: .user)
        #expect(plan.newTransactions.filter { rule.matches($0) }.map(\.merchantRaw) == [notes[1]])
    }

    @Test("Начало примечания над первой датой выписки сохраняется без переноса с другого листа")
    func firstPageNote() throws {
        var pdf = AlfabankParserTests.statement()
        pdf.pages[0].removeAll { $0.text == "MARKET" }
        let statement = try parse(pdf, bank: .alfabank)
        #expect(statement.rows.first?.description == "MINSK Покупка товара / получение услуг SHOP TEST")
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
        #expect(statement.rows.count == 3)
        #expect(!statement.rows.contains { $0.description.contains("PART-EAST") })
        #expect(statement.warnings.contains { $0.message.contains("Страница \(pdf.pages.count)") })
    }

    @Test("Текст сразу в двух колонках нельзя отдать ни одному из соседних платежей")
    func mixedColumns() throws {
        var pdf = fixture(.bnb, .pageWrap)
        pdf.text("Другое", x: 173, y: 90)
        let statement = try parse(pdf, bank: .bnb)
        #expect(statement.rows.map(\.description) == ["NORTH PART-NORTH", "EAST", "SOUTH PART-SOUTH"])
        #expect(statement.warnings.count == 1)
    }

    @Test("Неоднозначная или повреждённая сумма пропускается с предупреждением",
          arguments: Bank.allCases, ["1,234", "1.234", "1,2.34", "1 2.34", "12X34"])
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
