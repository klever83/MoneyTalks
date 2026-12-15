import BankParsersBY
import Domain
import Foundation
import StatementImport
import Testing

@Suite("БНБ-Банк")
struct BNBBankParserTests {
    /// Разметка как у выписки по счёту из интернет-банка, данные выдуманные.
    /// Сводка на первой странице, таблица со второй, шапка повторяется на каждой странице.
    static func statement(opening: String = "50.00", closing: String = "35.87") -> PDFFixture {
        var pdf = PDFFixture()
        pdf.pageSize = CGSize(width: 595, height: 842)
        pdf.fontSize = 7
        pdf.text("ОАО «БНБ-Банк»", x: 445, y: 78)
        pdf.text("Выписка по счёту", x: 54, y: 178)
        pdf.text("Период", x: 54, y: 412)
        pdf.text("01.10.2026 - 31.10.2026", x: 249, y: 412)
        pdf.text("Номер счёта", x: 54, y: 445)
        pdf.text("BY00BLNB30140000000000000000", x: 249, y: 445)
        pdf.text("Валюта счёта", x: 54, y: 497)
        pdf.text("BYN - Белорусский рубль", x: 249, y: 497)
        pdf.text("Информация о картах", x: 54, y: 530)
        pdf.text("5*** **** **** 1234 - Цифровая Mastercard, BYN", x: 249, y: 530)
        pdf.text("Остаток на начало периода", x: 54, y: 657)
        pdf.text("\(opening) BYN", x: 249, y: 657)
        pdf.text("Остаток на конец периода", x: 54, y: 735)
        pdf.text("\(closing) BYN", x: 249, y: 735)
        pdf.text("1/3", x: 538, y: 824)

        func header(_ y: CGFloat) -> CGFloat {
            pdf.text("Дата и время", x: 62, y: y)
            pdf.text("Дата и", x: 132, y: y)
            pdf.text("Сумма в", x: 331, y: y)
            pdf.text("Сумма в", x: 376, y: y)
            pdf.text("Остаток", x: 420, y: y)
            pdf.text("МСС", x: 512, y: y + 5)
            pdf.text("отображения по", x: 56, y: y + 11)
            pdf.text("время", x: 133, y: y + 11)
            pdf.text("Тип операции", x: 185, y: y + 11)
            pdf.text("Описание", x: 269, y: y + 11)
            pdf.text("валюте", x: 333, y: y + 11)
            pdf.text("валюте", x: 378, y: y + 11)
            pdf.text("после", x: 424, y: y + 11)
            pdf.text("Город", x: 468, y: y + 11)
            pdf.text("категория", x: 502, y: y + 16)
            pdf.text("счёту", x: 76, y: y + 21)
            pdf.text("совершения", x: 122, y: y + 21)
            pdf.text("операции", x: 329, y: y + 21)
            pdf.text("счёта", x: 381, y: y + 21)
            pdf.text("операции", x: 417, y: y + 21)
            return y + 40
        }
        /// Строка операции: первая строка ячеек и вторая (продолжения), как в выписке банка.
        func row(
            _ y: CGFloat, shown: String, completed: String, type: [String], details: [String],
            operation: String, account: String, balance: String, city: [String], mcc: String
        ) {
            let shownParts = shown.split(separator: "|").map(String.init)
            let completedParts = completed.split(separator: " ").map(String.init)
            pdf.text(shownParts[0], x: 55, y: y)
            if shownParts.count > 1 { pdf.text(shownParts[1], x: 82, y: y + 10) }
            pdf.text(completedParts[0], x: 124, y: y)
            pdf.text(completedParts[1], x: 129, y: y + 10)
            for (index, line) in type.enumerated() { pdf.text(line, x: 173, y: y + CGFloat(index) * 10) }
            for (index, line) in details.enumerated() { pdf.text(line, x: 263, y: y + CGFloat(index) * 10) }
            pdf.text(operation, x: 325, y: y)
            pdf.text(account, x: 379, y: y)
            pdf.text("BYN", x: 384, y: y + 10)
            pdf.text(balance, x: 416, y: y)
            for (index, line) in city.enumerated() { pdf.text(line, x: 467, y: y + CGFloat(index) * 10) }
            pdf.text(mcc, x: 513, y: y)
        }

        pdf.newPage()
        pdf.text("В выписке отражены как исполненные, так и ещё не обработанные банком операции.", x: 54, y: 48)
        var y = header(129)
        row(y, shown: "07.10.2026 13:52:|36", completed: "05.10.2026 10:36:23", type: ["Безналичная оплата"],
            details: ["SHOP TEST"], operation: "- 11.45 BYN", account: "- 11.45", balance: "38.55 BYN",
            city: ["BLR G.", "MINSK"], mcc: "5411")
        y += 30
        row(y, shown: "07.10.2026 14:08:|09", completed: "07.10.2026 11:43:54", type: ["Зачисление на счет"],
            details: ["BNB-BANK ERIP", "OTHER"], operation: "100.00 BYN", account: "100.00", balance: "138.55 BYN",
            city: ["BLR SOA", "BNB"], mcc: "6012")
        y += 30
        row(y, shown: "08.10.2026 13:53:|39", completed: "06.10.2026 20:11:19", type: ["Безналичная оплата"],
            details: ["APTEKA", "TESTFARM"], operation: "- 108.74", account: "- 108.74", balance: "29.81 BYN",
            city: ["BLR MINSK"], mcc: "5912")
        pdf.text("BYN", x: 339, y: y + 10)
        pdf.text("2/3", x: 538, y: 826)

        pdf.newPage()
        y = header(50)
        row(y, shown: "06.10.2026 10:13:|44", completed: "06.10.2026 10:13:44",
            type: ["Комиссионное", "вознаграждение", "(money-back)"], details: ["-"],
            operation: "0.00 BYN", account: "10.47", balance: "40.28 BYN", city: ["-"], mcc: "-")
        y += 40
        row(y, shown: "30.10.2026 09:21:|47", completed: "30.10.2026 09:21:47", type: ["Капитализация по вкладу"],
            details: ["-"], operation: "0.00 BYN", account: "0.00", balance: "40.28 BYN", city: ["-"], mcc: "-")
        y += 30
        row(y, shown: "В обработке", completed: "31.10.2026 15:14:50", type: ["Безналичная оплата"],
            details: ["SHOP TEST"], operation: "- 4.41 BYN", account: "- 4.41", balance: "35.87 BYN",
            city: ["G. MINSK,", "BLR"], mcc: "5411")
        pdf.text("3/3", x: 538, y: 826)
        return pdf
    }

    static func parse(_ pdf: PDFFixture) throws -> ParsedStatement {
        let document = try PDFStatementReader.document(from: pdf.data(), fileName: "bnb.pdf")
        return try BNBBankParser().parse(document)
    }

    private static var minsk: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Minsk")!
        return calendar
    }

    /// Варианты netZero и alternateHeader из синтетической проверки PDF.
    private static func continuation(netZero: Bool) -> PDFFixture {
        var pdf = statement(opening: "100.00", closing: netZero ? "99.99" : "112.32")
        pdf.pages.removeLast()
        pdf.pages[1].removeAll { $0.y >= 169 }
        func row(_ y: CGFloat, _ date: String, _ time: String, _ name: String, _ amount: String, _ balance: String) {
            pdf.text(date + " 12:00:", x: 55, y: y)
            pdf.text("00", x: 82, y: y + 10)
            pdf.text(date, x: 124, y: y)
            pdf.text(time, x: 129, y: y + 10)
            pdf.text("Безналичная оплата", x: 173, y: y)
            pdf.text(name, x: 263, y: y)
            pdf.text("PART-" + name, x: 263, y: y + 10)
            pdf.text(amount, x: 325, y: y)
            pdf.text("BYN", x: 339, y: y + 10)
            pdf.text(amount, x: 379, y: y)
            pdf.text("BYN", x: 384, y: y + 10)
            pdf.text(balance, x: 416, y: y)
            pdf.text("BLR", x: 467, y: y)
            pdf.text("5411", x: 513, y: y)
        }
        row(169, "28.10.2026", "23:59:59", "NORTH", "- 0.01", "99.99")
        if !netZero { row(205, "29.10.2026", "00:00:00", "EAST", "12.34", "112.33") }
        pdf.text("2/3", x: 538, y: 826)
        pdf.newPage()
        if netZero { row(120, "29.10.2026", "00:00:00", "EAST", "0.01", "100.00") }
        row(netZero ? 156 : 120, "30.10.2026", "00:00:01", "SOUTH", "- 0.01", netZero ? "99.99" : "112.32")
        pdf.text("3/3", x: 538, y: 826)
        return pdf
    }

    @Test("Без повторной шапки читаются и одна операция, и пара с нулевой суммой", arguments: [true, false])
    func missingHeader(netZero: Bool) throws {
        let statement = try Self.parse(Self.continuation(netZero: netZero))
        #expect(statement.rows.map(\.amount.minorUnits) == [-1, netZero ? 1 : 1_234, -1])
        #expect(statement.rows.map(\.description) == ["NORTH PART-NORTH", "EAST PART-EAST", "SOUTH PART-SOUTH"])
        #expect(statement.rows.allSatisfy { $0.amount.currency == .byn && $0.mcc == 5411 && !$0.isPending })
        #expect(statement.warnings.isEmpty)
    }

    @Test("Продолжения сохраняют одинаковые операции, пустая и служебная страницы не дают строк и предупреждений")
    func repeatedContinuation() throws {
        var pdf = Self.continuation(netZero: true)
        pdf.newPage()
        pdf.newPage()
        pdf.text("Справка", x: 55, y: 120)
        pdf.text("31.10.2026 10:00:00", x: 124, y: 120)
        pdf.text("100.00 BYN", x: 379, y: 120)
        pdf.text("5/6", x: 538, y: 826)
        pdf.pages.append(pdf.pages[2])
        let statement = try Self.parse(pdf)
        #expect(statement.rows.map(\.amount.minorUnits) == [-1, 1, -1, 1, -1])
        #expect(statement.rows.suffix(2).elementsEqual(statement.rows.dropFirst().prefix(2)))
        #expect(statement.warnings.isEmpty)
    }

    @Test("Минусы над описанием сохраняются в обеих суммах первой операции",
          arguments: ["-", "−"], [(110, 110, false), (110, 110, true), (106, 106, true), (90, 100, true), (90, 100, false)])
    func signsAboveDate(sign: String, placement: (operationY: Int, accountY: Int, withShop: Bool)) throws {
        var pdf = Self.continuation(netZero: false)
        for i in pdf.pages[2].indices where pdf.pages[2][i].text == "- 0.01" {
            pdf.pages[2][i].text = "0.01"
        }
        pdf.text(sign, x: 325, y: CGFloat(placement.operationY))
        pdf.text(sign, x: 379, y: CGFloat(placement.accountY))
        if placement.withShop { pdf.text("SHOP", x: 263, y: 110) }
        let statement = try Self.parse(pdf)
        #expect(statement.rows.map(\.amount.minorUnits) == [-1, 1_234, -1])
        #expect(statement.rows.last?.description == (placement.withShop ? "SHOP SOUTH PART-SOUTH" : "SOUTH PART-SOUTH"))
        #expect(statement.warnings.isEmpty)
    }

    @Test("При повторной шапке минусы на разных строках над названием сохраняются в обеих суммах",
          arguments: ["-", "−"], ["BYN", "USD"])
    func signsAboveShopWithHeader(sign: String, currency: String) throws {
        for shopFirst in [false, true] {
            for cityWithShop in [false, true] {
                try checkSignsWithHeader(sign: sign, currency: currency, shopFirst: shopFirst, cityWithShop: cityWithShop)
            }
        }
    }

    private func checkSignsWithHeader(sign: String, currency: String, shopFirst: Bool, cityWithShop: Bool) throws {
        var pdf = Self.continuation(netZero: false)
        pdf.pages[2] += Self.statement().pages[2].filter { $0.y < 90 }
        for i in pdf.pages[2].indices where pdf.pages[2][i].text == "- 0.01" {
            pdf.pages[2][i].text = "0.01"
        }
        let code = try #require(pdf.pages[2].firstIndex { $0.x == 339 && $0.text == "BYN" })
        pdf.pages[2][code].text = currency
        let shopY: CGFloat = shopFirst ? 90 : 110
        if cityWithShop {
            let city = try #require(pdf.pages[2].firstIndex { $0.text == "BLR" })
            pdf.pages[2][city].y = shopY
        }
        pdf.text(sign, x: 325, y: shopFirst ? 100 : 90)
        pdf.text(sign, x: 379, y: shopFirst ? 110 : 100)
        pdf.text("SHOP", x: 263, y: shopY)
        let statement = try Self.parse(pdf)
        #expect(statement.rows.map(\.amount.minorUnits) == [-1, 1_234, -1])
        #expect(statement.rows.last?.originalAmount == (currency == "USD" ? Money(minorUnits: -1, currency: .usd) : nil))
        #expect(statement.rows.last?.description == "SHOP SOUTH PART-SOUTH")
        #expect(statement.warnings.isEmpty)
    }

    @Test("Без повторной шапки дробную часть склеиваем до проверки суммы")
    func fractionInContinuation() throws {
        var pdf = Self.continuation(netZero: false)
        for i in pdf.pages[2].indices where pdf.pages[2][i].text == "- 0.01" {
            if pdf.pages[2][i].x == 379 {
                pdf.pages[2][i].text = "- 12.3"
            } else {
                pdf.pages[2][i].text = "- 12.34"
            }
        }
        pdf.text("4", x: 379, y: 130)
        let statement = try Self.parse(pdf)
        #expect(statement.rows.map(\.amount.minorUnits) == [-1, 1_234, -1_234])
        #expect(!statement.warnings.contains { $0.message.contains("Импорт неполный") })
    }

    @Test("Название над первой датой сохраняется и при обычной записи сумм", arguments: [false, true])
    func placeAboveDate(header: Bool) throws {
        var pdf = Self.continuation(netZero: false)
        if header { pdf.pages[2] += Self.statement().pages[2].filter { $0.y < 90 } }
        pdf.text("SHOP", x: 263, y: 110)
        let statement = try Self.parse(pdf)
        #expect(statement.rows.last?.description == "SHOP SOUTH PART-SOUTH")
        #expect(statement.warnings.isEmpty)
    }

    @Test("Отдельный далёкий знак не превращает расход в доход",
          arguments: ["-", "−", "‒", "–", "—", "﹣", "－"])
    func distantSign(_ sign: String) throws {
        var pdf = Self.continuation(netZero: false)
        for i in pdf.pages[2].indices where pdf.pages[2][i].text == "- 0.01" {
            pdf.pages[2][i].text = "0.01"
        }
        pdf.text(sign, x: 379, y: 40)
        let statement = try Self.parse(pdf)
        #expect(statement.rows.map(\.amount.minorUnits) == [-1, 1_234])
        #expect(statement.warnings.contains { $0.message.contains("странице 3") })
    }

    @Test("Отдалённая служебная сумма не влияет на первую операцию продолжения")
    func distantAmountAboveDate() throws {
        var pdf = Self.continuation(netZero: false)
        let expected = try Self.parse(pdf)
        pdf.text("100.00 BYN", x: 379, y: 35)
        let statement = try Self.parse(pdf)
        #expect(statement.rows == expected.rows)
        #expect(statement.warnings.isEmpty)
    }

    @Test("Неоднозначный фрагмент суммы над датой не мешает следующей операции", arguments: [false, true])
    func ambiguousAmountAboveDate(withShop: Bool) throws {
        var pdf = Self.continuation(netZero: true)
        pdf.text("1", x: 325, y: withShop ? 100 : 110)
        pdf.text("1", x: 379, y: withShop ? 100 : 110)
        if withShop { pdf.text("SHOP", x: 263, y: 110) }
        let statement = try Self.parse(pdf)
        #expect(statement.rows.map(\.amount.minorUnits) == [-1, -1])
        #expect(statement.warnings.contains { $0.message.contains("странице 3") })
    }

    @Test("Номер страницы над продолжением таблицы не обрезает операции")
    func pageNumberAboveRows() throws {
        var pdf = Self.continuation(netZero: true)
        for i in pdf.pages[2].indices where pdf.pages[2][i].text == "3/3" { pdf.pages[2][i].y = 35 }
        let statement = try Self.parse(pdf)
        #expect(statement.rows.map(\.amount.minorUnits) == [-1, 1, -1])
        #expect(statement.warnings.isEmpty)
    }

    @Test("Служебный текст после нижнего номера страницы не меняет отпечаток покупки")
    func bottomFooter() throws {
        var pdf = Self.continuation(netZero: true)
        let expected = try Self.parse(pdf)
        for i in pdf.pages[1].indices where pdf.pages[1][i].text == "2/3" { pdf.pages[1][i].y = 800 }
        let last = pdf.pages.removeLast()
        pdf.text("bnb.by", x: 263, y: 824)
        pdf.pages.append(last)
        let actual = try Self.parse(pdf)
        #expect(actual.rows == expected.rows)
        #expect(actual.warnings == expected.warnings)
    }

    @Test("При сдвиге колонок нулевой итог не скрывает пропуск страницы", arguments: [45, -18])
    func uncertainContinuation(shift: Int) throws {
        var pdf = Self.continuation(netZero: true)
        for index in pdf.pages[2].indices { pdf.pages[2][index].x += CGFloat(shift) }
        let statement = try Self.parse(pdf)
        #expect(statement.rows.map(\.amount.minorUnits) == [-1])
        #expect(statement.warnings.count == 1)
        #expect(statement.warnings.first?.message.contains("странице 3") == true)
    }

    @Test("Повреждённая строка без даты совершения не мешает прочитать соседнюю")
    func partialContinuation() throws {
        var pdf = Self.continuation(netZero: true)
        pdf.pages[2].removeAll { $0.x == 124 && $0.y == 120 }
        let statement = try Self.parse(pdf)
        #expect(statement.rows.map(\.description) == ["NORTH PART-NORTH", "SOUTH PART-SOUTH"])
        #expect(statement.warnings.contains { $0.message.contains("странице 3") })
    }

    @Test("До первой шапки парсер предупреждает о пропуске и не угадывает границы колонок")
    func missingFirstHeader() throws {
        var pdf = Self.statement()
        pdf.pages[1].removeAll { $0.y < 169 }
        let statement = try Self.parse(pdf)
        #expect(statement.rows.map(\.amount.minorUnits) == [1_047, -441])
        #expect(statement.warnings.contains { $0.message.contains("странице 2") })
    }

    @Test("Проведённые операции и холды читаются так же, как при повторной шапке")
    func pendingContinuation() throws {
        var pdf = Self.statement()
        let expected = try Self.parse(pdf)
        pdf.pages[2].removeAll { $0.y < 90 }
        let actual = try Self.parse(pdf)
        #expect(actual.rows == expected.rows)
        #expect(actual.warnings == expected.warnings)
    }

    @Test("Операции со всех страниц таблицы: суммы, описания, MCC")
    func rows() throws {
        let rows = try Self.parse(Self.statement()).rows
        #expect(rows.map(\.amount.minorUnits) == [-1_145, 10_000, -10_874, 1_047, -441])
        #expect(rows.allSatisfy { $0.amount.currency == .byn && $0.originalAmount == nil })
        #expect(rows.map(\.description) == [
            "SHOP TEST",
            "Зачисление на счет BNB-BANK ERIP OTHER",
            "APTEKA TESTFARM",
            "Комиссионное вознаграждение (money-back)",
            "SHOP TEST",
        ])
        #expect(rows.map(\.mcc) == [5411, 6012, 5912, nil, 5411])
    }

    @Test("Дата операции — время совершения, а не отображения по счёту")
    func dates() throws {
        let first = try #require(try Self.parse(Self.statement()).rows.first)
        let components = Self.minsk.dateComponents([.year, .month, .day, .hour, .minute, .second], from: first.bookedAt)
        #expect(components == DateComponents(year: 2026, month: 10, day: 5, hour: 10, minute: 36, second: 23))
    }

    @Test("Сводка: валюта, карта, период, остатки")
    func header() throws {
        let statement = try Self.parse(Self.statement())
        #expect(statement.accountHint == AccountHint(maskedNumber: "1234", currency: .byn))
        #expect(statement.openingBalance == Money(minorUnits: 5_000, currency: .byn))
        #expect(statement.closingBalance == Money(minorUnits: 3_587, currency: .byn))
        let start = try #require(statement.period?.start)
        #expect(Self.minsk.dateComponents([.year, .month, .day], from: start) == DateComponents(year: 2026, month: 10, day: 1))
    }

    @Test("Операции в обработке импортируются с отметкой и входят в сверку с остатком")
    func pending() throws {
        let statement = try Self.parse(Self.statement())
        #expect(statement.rows.map(\.isPending) == [false, false, false, false, true])
        #expect(statement.warnings.map(\.message) == [
            "Операции в обработке (1) импортированы с отметкой. Следующую выписку выгрузите начиная с 31.10.2026, тогда они заменятся проведёнными",
        ])
    }

    @Test("Только уведомление о загруженном холде информационное, расхождение остатка сохраняет обе суммы")
    func warningReasons() throws {
        let statement = try Self.parse(Self.statement(closing: "40.28"))
        let pending = try #require(statement.rows.first { $0.isPending })
        let expected = ParseWarning(
            reason: .pendingTransactions(count: 1, earliest: pending.bookedAt), isInformational: true
        )
        let mismatch = ParseWarning(reason: .closingMismatch(expected: Decimal(4028) / 100, actual: Decimal(3587) / 100))
        #expect(statement.warnings == [expected, mismatch])
    }

    @Test("Отрицательный остаток со знаком через пробел читается, сверка выполняется")
    func negativeBalance() throws {
        let statement = try Self.parse(Self.statement(opening: "- 14.13", closing: "- 28.26"))
        #expect(statement.openingBalance == Money(minorUnits: -1_413, currency: .byn))
        #expect(statement.closingBalance == Money(minorUnits: -2_826, currency: .byn))
        #expect(!statement.warnings.contains { $0.message.hasPrefix("Сумма операций не сходится") || $0.message.contains("сверка не выполнена") })
    }

    @Test("Если остаток не сходится, парсер предупреждает")
    func balanceMismatch() throws {
        let warnings = try Self.parse(Self.statement(closing: "40.28")).warnings.map(\.message)
        #expect(warnings.contains { $0.hasPrefix("Сумма операций не сходится") })
    }

    @Test("Узнаёт свою выписку и не забирает чужие")
    func confidence() throws {
        let own = try PDFStatementReader.document(from: Self.statement().data(), fileName: "a.pdf")
        #expect(BNBBankParser().confidence(for: own) >= 0.9)
        #expect(PriorbankParser().confidence(for: own) < 0.3)
        #expect(BelarusbankParser().confidence(for: own) < 0.3)
        #expect(AlfabankParser().confidence(for: own) < 0.3)
        let alfa = try PDFStatementReader.document(from: AlfabankParserTests.statement().data(), fileName: "b.pdf")
        #expect(BNBBankParser().confidence(for: alfa) < 0.3)
    }

    @Test("В списке банков только те, у которых есть парсер")
    func banks() {
        #expect(BankParsersBY.banks.map(\.id) == BankParsersBY.all.map(\.bank.id))
        #expect(BankParsersBY.banks.contains { $0.id == "by.bnb" })
    }
}
