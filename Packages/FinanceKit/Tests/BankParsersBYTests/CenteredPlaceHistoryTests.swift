import BankParsersBY
import Domain
import Foundation
@testable import StatementImport
import Testing

extension CenteredPlaceTests {
    private static func numbered(_ numbers: [String], x: CGFloat = 298) -> PDFFixture {
        var pdf = Self.pdf(split: numbers.count == 2)
        for (page, number) in numbers.enumerated() {
            pdf.pages[page].append(.init(text: number, x: x, y: 826))
        }
        return pdf
    }

    /// Тексты из прежнего парсера на этих PDF. Воспроизводим только его
    /// результат, чтобы не поддерживать вторую копию парсера в тестах.
    private func previousStatement(_ numbers: [String]) throws -> ParsedStatement {
        var old = numbers.count == 2 ? try legacy() : try Fixture.parse(Self.pdf(split: false))
        try #require(old.rows.count == 2)
        for (page, number) in numbers.enumerated() {
            old.rows[old.rows.count - numbers.count + page].description += " " + number
        }
        return old
    }

    @Test("Старое «Место» с номером листа не приводит к повторному списанию")
    func historyNumbered() throws {
        let full = "Оплата товаров и услуг LUNA CITY-NORTH SECTOR-R"
        let short = "Оплата товаров и услуг CITY-NORTH SECTOR-R"
        for numbers in [["1/2", "2/2"], ["Стр. 1", "Стр. 2"], ["1/1"]] {
            let pdf = Self.numbered(numbers)
            let old = try previousStatement(numbers)
            let expected = numbers.count == 2
                ? [full + " " + numbers[0], short + " " + numbers[1]]
                : [full, full + " " + numbers[0]]
            try #require(old.rows.map(\.description) == expected)
            let current = try Fixture.parse(pdf)
            let saved = plan(old).newTransactions
            try #require(saved.map(\.amount.minorUnits) == [-1_200, -1_700])
            let replay = plan(current, saved)
            let balance = (saved + replay.newTransactions).reduce(Int64(10_000)) { $0 + $1.amount.minorUnits }
            #expect(current.rows.map(\.description) == [full, full])
            #expect(current.warnings.isEmpty)
            #expect(replay.duplicates == 2 - numbers.count)
            #expect(replay.statement.warnings.map(\.reason) == [.deferredTransactions(count: numbers.count)])
            #expect(replay.newTransactions.isEmpty)
            #expect(balance == 7_100)
        }
    }

    @Test("После ручных правок номер листа не мешает сверке, покупка с другим MCC остаётся новой")
    func historyEditedNumbered() throws {
        let old = try previousStatement(["1/2", "2/2"])
        var saved = plan(old).newTransactions
        try #require(saved.count == 2)
        saved[0].bookedAt.addTimeInterval(60)
        saved[1].amount = Money(minorUnits: -1_500, currency: .byn)
        var extra = Self.rows[1]
        extra.mcc = "5999"
        extra.balance = "54.00"
        let joined = try Fixture.parse(Self.pdf(split: false, rows: Self.rows + [extra], closing: extra.balance))
        let next = plan(joined, saved)
        #expect(next.newTransactions.map(\.mcc) == [5999])
        #expect(next.updatedTransactions.isEmpty)
        #expect(next.statement.warnings.map(\.reason) == [.deferredTransactions(count: 2)])
        let again = plan(joined, saved + next.newTransactions)
        #expect(again.duplicates == 1)
        #expect(again.newTransactions.isEmpty)
        #expect(again.statement.warnings.map(\.reason) == [.deferredTransactions(count: 2)])
    }

    @Test("Дробь и номер внутри нижней строки ячейки остаются частью «Места»")
    func historyBottomLine() throws {
        for text in ["12/34", "99/1", "1/1", "Стр. 1"] {
            var rows = Self.rows
            rows[1].place[2] = text
            var pdf = Self.pdf(split: false, rows: rows)
            let upper = try Fixture.parse(pdf)
            for i in pdf.pages[0].indices where pdf.pages[0][i].y > 375 { pdf.pages[0][i].y += 403 }
            let lower = try Fixture.parse(pdf)
            #expect(lower.rows.last?.pageDetail == "LUNA CITY-NORTH " + text)
            for (first, next) in [(upper, lower), (lower, upper)] {
                let saved = plan(first).newTransactions
                let replay = plan(next, saved)
                let balance = (saved + replay.newTransactions).reduce(Int64(10_000)) { $0 + $1.amount.minorUnits }
                #expect(replay.duplicates == 2)
                #expect(replay.newTransactions.isEmpty)
                #expect(replay.statement.warnings.isEmpty)
                #expect(balance == 7_100)
            }
        }
    }

    @Test("Старый короткий отпечаток действует после ручной правки времени или суммы")
    func historyEditedShort() throws {
        let first = try legacy()
        try #require(first.rows.map(\.pageDetail) == ["LUNA CITY-NORTH SECTOR-R", "CITY-NORTH SECTOR-R"])
        let initial = plan(first).newTransactions
        try #require(initial.count == 2)
        for time in [true, false] {
            var saved = initial
            if time { saved[1].bookedAt.addTimeInterval(60) }
            else { saved[1].amount = Money(minorUnits: -1_500, currency: .byn) }
            for split in [true, false] {
                let current = try Fixture.parse(Self.pdf(split: split))
                let replay = plan(current, saved)
                #expect(replay.duplicates == 1)
                #expect(replay.newTransactions.isEmpty)
                #expect(replay.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
            }
        }
    }

    @Test("Старый номер в названии операции и в конце места защищает повтор даже вне окна истории")
    func historyFooterOutsideInterval() throws {
        for x: CGFloat in [200, 298] {
            for numbers in [["1/1"], ["1/2", "2/2"]] {
                var old = try previousStatement(numbers)
                if x == 200 {
                    for (page, number) in numbers.enumerated() {
                        let index = old.rows.count - numbers.count + page
                        let original = old.rows[index].description.dropLast(number.count + 1)
                        old.rows[index].description = String(original).replacing("услуг ", with: "услуг \(number) ")
                    }
                }
                var history = plan(old).newTransactions
                try #require(history.count == 2)
                let file = try Fixture.parse(Self.numbered(numbers, x: x))
                for outside in [false, true] {
                    if outside { history[1].bookedAt.addTimeInterval(-61 * 86_400) }
                    let interval = file.historyInterval(first: file.rows[0].bookedAt, last: file.rows[1].bookedAt)
                    let selected = history.filter { interval.contains($0.bookedAt) }
                    #expect(selected.count == (outside ? 1 : 2))
                    let result = ImportPlanner.plan(
                        statement: file, bank: BankParsersBY.belarusbank, account: card, isNewAccount: false,
                        existingFingerprints: Set(history.compactMap(\.fingerprint)), existingAccounts: [card],
                        earliestTransactionDate: history.map(\.bookedAt).min(), recentTransactions: selected,
                        accountTransactions: selected, walletName: "Наличные"
                    )
                    #expect(result.newTransactions.isEmpty)
                    #expect(result.statement.warnings.map(\.reason) == [.deferredTransactions(count: numbers.count)])
                    #expect(result.duplicates == 2 - numbers.count)
                }
                // При другой вёрстке в новом файле номера может уже не быть.
                let next = try Fixture.parse(Self.pdf(split: false))
                #expect(plan(next, history).newTransactions.isEmpty)
            }
        }
    }

    @Test("После ручной правки суммы отдельная покупка на изменённую сумму сохраняется")
    func historyIndependentAmount() throws {
        var history = plan(try legacy()).newTransactions
        history[1].amount = Money(minorUnits: -1_500, currency: .byn)
        var extra = Self.rows[1]
        extra.amount = "15.00"
        extra.accountAmount = "15.00"
        extra.balance = "56.00"
        let next = try Fixture.parse(Self.pdf(split: false, rows: Self.rows + [extra], closing: extra.balance))
        let result = plan(next, history)
        #expect(result.duplicates == 1)
        #expect(result.newTransactions.map(\.amount.minorUnits) == [-1_500])
        #expect(result.statement.warnings.map(\.reason) == [.deferredTransactions(count: 1)])
        #expect(plan(next, history + result.newTransactions).newTransactions.isEmpty)
    }

    @Test("После отката двух старых номеров и правки времени третий номер занят")
    func historyGapAfterRollback() throws {
        var old = try legacy()
        let short = try #require(old.rows.last)
        old.rows += [short, short]
        let previous = plan(old).newTransactions
        try #require(previous.count == 4)
        var last = previous[3]
        last.bookedAt.addTimeInterval(60)
        let history = [previous[0], last]
        var next = try Fixture.parse(Self.pdf(split: false))
        let full = try #require(next.rows.last)
        next.rows += [full, short]
        let result = plan(next, history)
        #expect(result.newTransactions.count == 2)
        #expect(plan(next, history + result.newTransactions).newTransactions.isEmpty)
    }

    @Test("Старое расположение номера и фрагмента защищает от дубля при пустом листе и продолжении")
    func historyInterruptedTable() throws {
        var blank = Self.pdf(split: true)
        blank.pages.insert([], at: 1)
        blank.pages[0].append(.init(text: "1/3", x: 298, y: 826))
        blank.pages[2].append(.init(text: "3/3", x: 298, y: 826))
        var continued = Self.pdf(split: true)
        for i in continued.pages[0].indices where continued.pages[0][i].y > 770 {
            continued.pages[0][i].y -= 200
        }
        continued.pages[1].removeAll { $0.y == 92 && $0.x == 300 }
        for i in continued.pages[1].indices where continued.pages[1][i].y >= 94 {
            continued.pages[1][i].y += 36
        }
        continued.text("DEPT", x: 300, y: 92)
        for page in 0...1 {
            continued.pages[page].append(.init(text: "\(page + 1)/2", x: 298, y: 826))
        }
        var separated = try Fixture.parse(Self.pdf(split: false))
        separated.rows[0].description += " 1/3"
        separated.rows[1].description += " 3/3"
        var withTail = try previousStatement(["1/2", "2/2"])
        withTail.rows[0].description += " DEPT"
        for (old, pdf) in [(separated, blank), (withTail, continued)] {
            let history = plan(old).newTransactions
            let result = plan(try Fixture.parse(pdf), history)
            #expect(result.newTransactions.isEmpty)
            #expect(!result.statement.warnings.isEmpty)
            #expect((history + result.newTransactions).reduce(Int64(10_000)) { $0 + $1.amount.minorUnits } == 7_100)
        }
    }

    @Test("Дробь внутри названия не связывает две независимые покупки")
    func historyAddress() throws {
        for fraction in ["12/1", "1/2"] {
            var rows = Self.rows
            rows[1].place = ["CENTRAL", fraction, "MINSK"]
            let history = plan(try Fixture.parse(Self.pdf(split: false, rows: rows))).newTransactions
            rows[1].place = ["ORBIT", "CENTRAL", "MINSK"]
            let result = plan(try Fixture.parse(Self.pdf(split: false, rows: rows)), history)
            #expect(result.newTransactions.map(\.amount.minorUnits) == [-1_700])
            #expect(result.statement.warnings.isEmpty)
        }
    }

    @Test("Старые границы колонок могли отсечь последнее слово длинного названия")
    func historyPriorBoundaries() throws {
        for split in [true, false] {
            for x: CGFloat in [294, 298] {
                let numbers = split ? ["1/2", "2/2"] : ["1/1"]
                let pdf = Self.terminalPDF(split: split, city: "CITY-NORTH", footer: x)
                var old = try previousStatement(numbers)
                for i in old.rows.indices {
                    old.rows[i].description = old.rows[i].description.replacing("SECTOR-R", with: "MINSK")
                }
                let saved = plan(old).newTransactions
                let current = try Fixture.parse(pdf)
                #expect(current.rows.allSatisfy { $0.description.hasSuffix("MINSK XL") })
                let result = plan(current, saved)
                #expect(result.newTransactions.isEmpty)
                #expect((saved + result.newTransactions).reduce(Int64(10_000)) { $0 + $1.amount.minorUnits } == 7_100)
                let reprinted = try Fixture.parse(Self.terminalPDF(split: !split, city: "CITY-NORTH", footer: x))
                let changed = plan(reprinted, saved)
                #expect(changed.newTransactions.isEmpty)
                #expect(changed.statement.warnings.map(\.reason) == [.deferredTransactions(count: 2)])
            }
        }
    }

    /// «MINSK XL» начинается правее «CITY». Только дополнительная покупка
    /// перекрывает просвет внутри «Места», из-за которого менялся разбор колонок.
    private static func terminalPDF(
        split: Bool, extra: Bool = false, terminal: String = "XL", city: String = "CITY", footer: CGFloat? = 298,
        position: Int = 2
    ) -> PDFFixture {
        var rows = Self.rows
        var place = ["LUNA", city, "MINSK \(terminal)"]
        place.swapAt(position, 2)
        for i in rows.indices { rows[i].place = place }
        let more = Fixture.Row(
            performed: ("10.10.2026", "12:18"), posted: ("11.10.2026", "11:00"),
            place: ["ORBIT", "SHOP MARKET", "MINSK"], amount: "5.00", accountAmount: "5.00", balance: "95.00"
        )
        if extra {
            rows[0].balance = "83.00"
            rows[1].balance = "66.00"
            if !split { rows.insert(more, at: 0) }
        }
        var pdf = Self.pdf(split: split, rows: rows, closing: extra ? "66.00" : "71.00")
        if split && extra {
            let first = Self.pdf(split: false, rows: [more])
            pdf.pages[0] += first.pages[0].filter { $0.y > 345 }
        }
        for page in pdf.pages.indices {
            for i in pdf.pages[page].indices where pdf.pages[page][i].x == 300 {
                if pdf.pages[page][i].text == "MINSK \(terminal)" {
                    pdf.pages[page][i].x = 364
                    pdf.pages[page][i].alignment = .right
                } else {
                    pdf.pages[page][i].x = 315
                }
            }
            if let footer {
                pdf.pages[page].append(.init(text: "\(page + 1)/\(pdf.pages.count)", x: footer, y: 826))
            }
        }
        return pdf
    }

    @Test("Покупка на 5 BYN не меняет терминал у двух прежних покупок", arguments: [false, true], 0...2)
    func historyTerminalWidth(_ split: Bool, _ position: Int) throws {
        let pair = try Fixture.parse(Self.terminalPDF(split: split, position: position))
        let three = try Fixture.parse(Self.terminalPDF(split: split, extra: true, position: position))
        let expected = ["MINSK XL CITY LUNA", "LUNA MINSK XL CITY", "LUNA CITY MINSK XL"][position]
        for (first, next) in [(pair, three), (three, pair)] {
            #expect(first.rows.suffix(2).map(\.pageDetail) == [expected, expected])
            #expect(first.warnings.isEmpty)
            let saved = plan(first).newTransactions
            let result = plan(next, saved)
            #expect(result.duplicates == 2)
            #expect(result.newTransactions.map(\.amount.minorUnits) == (first.rows.count == 2 ? [-500] : []))
            #expect(result.updatedTransactions.isEmpty)
            #expect(result.statement.warnings.isEmpty)
            let after = saved + result.newTransactions
            #expect(after.reduce(Int64(10_000)) { $0 + $1.amount.minorUnits } == 6_600)
            for file in [first, next] {
                let control = plan(file, after)
                #expect(control.duplicates == file.rows.count)
                #expect(control.newTransactions.isEmpty)
            }
        }
    }

    @Test("Разные терминалы при одинаковых суммах, датах и MCC остаются разными покупками")
    func historyDistinctTerminals() throws {
        let first = try Fixture.parse(Self.terminalPDF(split: true))
        let other = try Fixture.parse(Self.terminalPDF(split: true, terminal: "XS"))
        let saved = plan(first).newTransactions
        let result = plan(other, saved)
        #expect(result.duplicates == 0)
        #expect(result.newTransactions.map(\.amount.minorUnits) == [-1_200, -1_700])
        #expect(result.newTransactions.allSatisfy { $0.merchantRaw.hasSuffix("MINSK XS") })
        #expect(result.statement.warnings.isEmpty)
    }

    @Test("Без отдельной валюты граница «Места» остаётся по шапке")
    func historyUncertainCurrency() throws {
        var pdf = Self.terminalPDF(split: true)
        pdf.pages[1].removeAll { $0.text == "BYN" }
        let file = try Fixture.parse(pdf)
        #expect(file.rows.last?.pageDetail == "CITY MINSK")
        #expect(file.warnings.map(\.reason).contains(.unassignedFragment(page: 2)))
        #expect(file.rows.map(\.amount.minorUnits) == [-1_200, -1_700])
    }

    @Test("Одних отпечатков хватает для сверки целого терминала с номером листа", arguments: 0...2)
    func historyNumberedTerminalKeys(_ position: Int) throws {
        let file = try Fixture.parse(Self.terminalPDF(split: true, extra: true, footer: 315, position: position))
        var old = file
        try #require(old.rows.count == 3)
        old.rows[1].description += " 1/2"
        let short = ["CITY LUNA", "MINSK XL CITY", "CITY MINSK XL"][position]
        old.rows[2].description = "Оплата товаров и услуг \(short) 2/2"
        let saved = plan(old).newTransactions
        let next = ImportPlanner.plan(
            statement: file, bank: BankParsersBY.belarusbank, account: card, isNewAccount: false,
            existingFingerprints: Set(saved.compactMap(\.fingerprint)), existingAccounts: [card],
            earliestTransactionDate: saved.map(\.bookedAt).min(), recentTransactions: [],
            accountTransactions: [], walletName: "Наличные"
        )
        #expect(next.newTransactions.isEmpty)
        #expect(next.duplicates == 1)
        #expect(next.statement.warnings.map(\.reason) == [.deferredTransactions(count: 2)])
    }

    @Test("Старое место без терминала и номера листа позволяет только отложить покупку",
          arguments: [false, true], 0...2)
    func historyClippedTerminal(_ split: Bool, _ position: Int) throws {
        var old = try Fixture.parse(Self.terminalPDF(split: split, position: position))
        try #require(old.rows.count == 2)
        var words = ["LUNA", "CITY", "MINSK"]
        words.swapAt(position, 2)
        old.rows[0].description = "Оплата товаров и услуг " + words.joined(separator: " ")
        old.rows[1].description = "Оплата товаров и услуг " + words.dropFirst(split ? 1 : 0).joined(separator: " ")
        let saved = plan(old).newTransactions
        for (extra, footer) in [(false, nil), (true, CGFloat(298)), (true, CGFloat(24))] {
            for layout in [split, !split] {
                let pdf = Self.terminalPDF(split: layout, extra: extra, footer: footer, position: position)
                let file = try Fixture.parse(pdf)
                let next = plan(file, saved)
                #expect(next.duplicates == 0)
                #expect(next.newTransactions.map(\.amount.minorUnits) == (extra ? [-500] : []))
                #expect(next.statement.warnings.map(\.reason) == [.deferredTransactions(count: 2)])
                #expect(next.updatedTransactions.isEmpty)
                let after = saved + next.newTransactions
                #expect(plan(file, after).newTransactions.isEmpty)
            }
        }
    }

    @Test("Правка одного из двух одинаковых платежей сохраняет оба исходных номера")
    func historyEditedRepeat() throws {
        var extra = Self.rows[1]
        extra.balance = "54.00"
        let file = try Fixture.parse(Self.pdf(split: false, rows: Self.rows + [extra], closing: extra.balance))
        let initial = plan(file).newTransactions
        try #require(initial.count == 3)
        for time in [true, false] {
            var saved = initial
            if time { saved[2].bookedAt.addTimeInterval(60) }
            else { saved[2].amount = Money(minorUnits: -1_500, currency: .byn) }
            let replay = plan(file, saved)
            let balance = (saved + replay.newTransactions).reduce(Int64(10_000)) { $0 + $1.amount.minorUnits }
            #expect(balance == (time ? 5_400 : 5_600))
            #expect(replay.duplicates == 3)
            #expect(replay.newTransactions.isEmpty)
            #expect(replay.statement.warnings.isEmpty)
        }
    }
}
