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
