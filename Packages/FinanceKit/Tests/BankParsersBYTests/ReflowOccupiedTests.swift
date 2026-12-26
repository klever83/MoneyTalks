import BankParsersBY
import Domain
import Foundation
import Persistence
import StatementImport
import Testing

/// Конкуренция прямых повторов и перенесённых названий в вымышленных PDF.
extension StatementWrapTests {
    private func belarusbankPurchases(_ purchases: [(String, Int, Int)]) throws -> ParsedStatement {
        var balance = 100
        let rows = purchases.map { place, cost, code in
            balance -= cost
            let time = ("01.10.2026", cost == 5 ? "10:00" : "10:01")
            let amount = "\(cost).00"
            return BelarusbankParserTests.Row(
                performed: time, posted: time, place: [place], amount: amount,
                accountAmount: amount, balance: "\(balance).00", mcc: String(code)
            )
        }
        let pdf = BelarusbankParserTests.statement(rows: rows, opening: "100.00", closing: "\(balance).00")
        let file = try BelarusbankParserTests.parse(pdf)
        try #require(file.rows.count == purchases.count)
        try #require(file.warnings.isEmpty)
        return file
    }

    @Test("Занятые прямыми повторами номера Беларусбанка не задерживают две покупки с другими MCC")
    func previousLayoutOccupiedCodes() async throws {
        let cafe = ("CAFE", 5, 5814)
        let market = ("CENTRAL MARKET", 7, 5411)
        let old = try belarusbankPurchases([cafe, market])
        let file = try belarusbankPurchases([cafe, ("CAFE CENTRAL", 5, 5812), ("MARKET", 7, 5912), market])
        let bank = BankParsersBY.belarusbank
        let db = try AppDatabase.inMemory()
        let first = try firstImport(old, bank: bank)
        try #require(balance(after: first, history: []) == 8_800)
        try await saveImport(first, in: db)
        let (plan, history) = try await storedReplay(file, in: db, bank: bank)
        let names = ["Оплата товаров и услуг CAFE CENTRAL", "Оплата товаров и услуг MARKET"]
        #expect(plan.newTransactions.map(\.merchantRaw) == names)
        #expect(plan.newTransactions.compactMap(\.mcc) == [5812, 5912])
        #expect(plan.duplicates == 2)
        #expect(plan.statement.warnings.isEmpty)
        #expect(balance(after: plan, history: history) == 7_600)
        if plan.hasChanges { try await saveImport(plan, in: db) }
        let (again, saved) = try await storedReplay(file, in: db, bank: bank)
        #expect(again.duplicates == 4)
        #expect(!again.hasChanges)
        #expect(balance(after: again, history: saved) == 7_600)
    }

    @Test("Заняты все старые номера, включая второй, с совпадающими и различными MCC",
          arguments: [1, 2, 3], [false, true])
    func previousLayoutOccupiedAll(copies: Int, reverse: Bool) throws {
        let cafe = Array(repeating: ("CAFE", 5, 5814), count: copies)
        let market = Array(repeating: ("CENTRAL MARKET", 7, 5411), count: copies)
        let bank = BankParsersBY.belarusbank
        let first = try firstImport(belarusbankPurchases(cafe + market), bank: bank)
        for (a, b) in [(5814, 5411), (5814, 5912), (5812, 5411), (5812, 5912)] {
            let extra = [("CAFE CENTRAL", 5, a), ("MARKET", 7, b)]
            var file = try belarusbankPurchases(cafe + extra + market)
            if reverse { file.rows.reverse() }
            let saved = first.newTransactions
            let plan = replay(file, on: first.account, history: saved, bank: bank)
            let expected = Int64(10_000 - (copies + 1) * 1_200)
            let names = file.rows[copies...copies + 1].map(\.description)
            #expect(plan.newTransactions.map(\.merchantRaw) == names)
            #expect(plan.duplicates == copies * 2)
            #expect(plan.statement.warnings.isEmpty)
            #expect(balance(after: plan, history: saved) == expected)
            let history = saved + plan.newTransactions
            let again = replay(file, on: first.account, history: history, bank: bank)
            #expect(again.duplicates == file.rows.count)
            #expect(!again.hasChanges)
        }
    }

    @Test("Свободный старый номер при частичном совпадении оставляет на сверке только пару",
          arguments: [false, true], [false, true])
    func previousLayoutOccupiedPartial(left: Bool, reverse: Bool) throws {
        let cafe = ("CAFE", 5, 5814)
        let market = ("CENTRAL MARKET", 7, 5411)
        let bank = BankParsersBY.belarusbank
        let old = try belarusbankPurchases([cafe, market])
        var purchases = [("CAFE CENTRAL", 5, left ? 5812 : 5814), ("MARKET", 7, left ? 5411 : 5912)]
        if left { purchases.insert(cafe, at: 0) } else { purchases.append(market) }
        purchases.append(("LUNA", 7, 5411))
        var file = try belarusbankPurchases(purchases)
        if reverse { file.rows.reverse() }
        let first = try firstImport(old, bank: bank)
        let plan = replay(file, on: first.account, history: first.newTransactions, bank: bank)
        let warning = ParseWarning(reason: .deferredTransactions(count: 2))
        #expect(plan.duplicates == 1)
        #expect(plan.statement.warnings.contains(warning))
        #expect(plan.newTransactions.map(\.merchantRaw) == ["Оплата товаров и услуг LUNA"])
        #expect(balance(after: plan, history: first.newTransactions) == 8_100)
    }

    private func cafeStatement(
        split: Bool, short: Int = 1, full: Int = 0, independent: Bool = false
    ) throws -> ParsedStatement {
        let count = 1 + short + full + (independent ? 1 : 0)
        var pdf = AlfabankParserTests.statement(closing: "\(100 - count * 5).00")
        let header = pdf.pages[1].filter { $0.y < 79 }
        pdf.pages = [pdf.pages[0].filter { $0.y < 616 }]
        func purchase(_ label: String, y: CGFloat) {
            pdf.text("02.10.2026", x: 45, y: y)
            pdf.text(label, x: 90, y: y)
            pdf.text("-5.00 BYN", x: 461, y: y, .right)
            pdf.text("-5.00 BYN", x: 542, y: y, .right)
        }
        if split {
            purchase("CAFE", y: 720)
            pdf.text("1 / 2", x: 36, y: 752)
            pdf.pages.append(header)
            pdf.text("CENTRAL", x: 90, y: 79)
            pdf.text("MARKET", x: 90, y: 89)
        } else {
            purchase("CAFE CENTRAL MARKET", y: 616)
        }
        let other = Array(repeating: "CAFE", count: short) + Array(repeating: "CAFE CENTRAL MARKET", count: full)
        let following = independent ? other + ["LUNA"] : other
        for (index, label) in following.enumerated() {
            purchase(label, y: (split ? 110 : 644) + 20 * CGFloat(index))
        }
        pdf.text(split ? "2 / 2" : "1 / 1", x: 36, y: 752)
        let file = try AlfabankParserTests.parse(pdf)
        try #require(file.rows.count == count)
        return file
    }

    @Test("У Альфы оборванное название не занимает номер самостоятельной короткой покупки")
    func previousLayoutOccupiedShort() async throws {
        let old = try cafeStatement(split: false)
        let file = try cafeStatement(split: true)
        try #require(file.rows.map(\.description) == ["CAFE", "CAFE"])
        try #require(file.rows[0].unassignedPageTail == "CENTRAL MARKET")
        let bank = BankParsersBY.alfabank
        let db = try AppDatabase.inMemory()
        let first = try firstImport(old, bank: bank)
        try #require(balance(after: first, history: []) == 9_000)
        try await saveImport(first, in: db)
        let warning = ParseWarning(reason: .deferredTransactions(count: 1))
        let (plan, history) = try await storedReplay(file, in: db, bank: bank)
        #expect(plan.newTransactions.isEmpty)
        #expect(plan.duplicates == 1)
        #expect(plan.statement.warnings.contains(warning))
        #expect(balance(after: plan, history: history) == 9_000)
        if plan.hasChanges { try await saveImport(plan, in: db) }
        let (again, saved) = try await storedReplay(file, in: db, bank: bank)
        #expect(!again.hasChanges)
        #expect(again.statement.warnings.contains(warning))
        #expect(balance(after: again, history: saved) == 9_000)
    }

    @Test("Остаток группы коротких названий зависит от свободного номера полного названия",
          arguments: [1, 2, 3], [false, true])
    func previousLayoutOccupiedRemainder(short: Int, reverse: Bool) throws {
        let bank = BankParsersBY.alfabank
        for (full, direct) in [(0, 0), (0, 1), (1, 1)] {
            let old = try cafeStatement(split: false, short: short, full: full)
            var file = try cafeStatement(split: true, short: short, full: direct, independent: true)
            if reverse { file.rows.reverse() }
            let first = try firstImport(old, bank: bank)
            let plan = replay(file, on: first.account, history: first.newTransactions, bank: bank)
            let free = direct <= full
            let names = free ? ["LUNA"] : (reverse ? ["LUNA", "CAFE"] : ["CAFE", "LUNA"])
            let warning = ParseWarning(reason: .deferredTransactions(count: 1))
            let expected = Int64(10_000 - 500 * (old.rows.count + names.count))
            #expect(plan.newTransactions.map(\.merchantRaw) == names)
            #expect(plan.duplicates == short + direct)
            #expect(plan.statement.warnings.contains(warning) == free)
            #expect(balance(after: plan, history: first.newTransactions) == expected)
            let saved = first.newTransactions + plan.newTransactions
            let again = replay(file, on: first.account, history: saved, bank: bank)
            #expect(!again.hasChanges)
            #expect(again.statement.warnings.contains(warning) == free)
            #expect(balance(after: again, history: saved) == expected)
        }
    }

    @Test("Другой известный MCC отличает покупку с тем же коротким названием от спорного остатка",
          arguments: [false, true], [false, true])
    func previousLayoutOccupiedShortMCC(anotherShort: Bool, reverse: Bool) throws {
        var old = try parse(fixture(.bnb, .comma), bank: .bnb)
        var file = try parse(lastPage(.bnb), bank: .bnb)
        try #require(file.rows.count == 3)
        var plain = file.rows[2]
        plain.unassignedPageTail = nil
        old.rows.append(plain)
        old.closingBalance = Money(minorUnits: 11_231, currency: .byn)
        if anotherShort { file.rows.insert(plain, at: 2) }
        plain.mcc = 5912
        file.rows.insert(plain, at: 2)
        file.closingBalance = Money(minorUnits: anotherShort ? 11_230 : 11_231, currency: .byn)
        if reverse { file.rows.reverse() }
        let first = try firstImport(old)
        let plan = replay(file, on: first.account, history: first.newTransactions)
        let warning = ParseWarning(reason: .deferredTransactions(count: 1))
        let key = ImportDeduplicator.fingerprint(for: plain, accountID: first.account.id, occurrence: 1)
        #expect(plan.newTransactions.first?.fingerprint == key)
        #expect(plan.duplicates == 3)
        #expect(plan.newTransactions.map(\.merchantRaw) == ["SOUTH"])
        #expect(plan.newTransactions.compactMap(\.mcc) == [5912])
        #expect(plan.statement.warnings.contains(warning) == anotherShort)
        #expect(balance(after: plan, history: first.newTransactions) == 11_230)
        let saved = first.newTransactions + plan.newTransactions
        let again = replay(file, on: first.account, history: saved)
        #expect(!again.hasChanges)
        #expect(again.statement.warnings.contains(warning) == anotherShort)
        #expect(balance(after: again, history: saved) == 11_230)
    }

    /// Проверяем остальные карточные маркеры на списании, для которого
    /// перед датой проведения напечатана дата покупки.
    @Test("Разрыв слова в карточной операции Альфы не меняет распознанную строку",
          arguments: ["Покупка товара", "Получение услуг", "Выдача наличных", "Снятие наличных"])
    func previousLayoutOccupiedDebitMarkers(marker: String) throws {
        let bank = BankParsersBY.alfabank
        let split = marker.index(marker.startIndex, offsetBy: 3)
        func statement(_ input: PDFFixture, clipped: Bool) throws -> ParsedStatement {
            var pdf = input
            for page in pdf.pages.indices {
                for index in pdf.pages[page].indices {
                    switch pdf.pages[page][index].text {
                    case "SOUTH":
                        let start = clipped ? String(marker[..<split]) : marker
                        pdf.pages[page][index].text = "20261002 MINSK " + start
                    case "PART-SOUTH":
                        pdf.pages[page][index].text = clipped ? String(marker[split...]) + " SOUTH" : "SOUTH"
                    default: break
                    }
                }
            }
            return try parse(pdf, bank: .alfabank)
        }
        let old = try statement(fixture(.alfabank, .comma), clipped: false)
        let file = try statement(lastPage(.alfabank), clipped: true)
        try #require(old.rows.count == 3)
        try #require(file.rows.count == 3)
        let title = "MINSK " + marker + " SOUTH"
        try #require(old.rows[2].description == title)
        let first = try firstImport(old, bank: bank)
        let plan = replay(file, on: first.account, history: first.newTransactions, bank: bank)
        let warning = ParseWarning(reason: .deferredTransactions(count: 1))
        #expect(file.rows[2].description.hasPrefix("20261002 "))
        #expect(file.rows[2].bookedAt != old.rows[2].bookedAt)
        #expect(plan.statement.warnings.contains(warning))
        #expect(!plan.hasChanges)
        #expect(balance(after: plan, history: first.newTransactions) == 11_232)
    }

    @Test("У Альфы похожее слово и дата за пределами 60 дней не дают карточного маркера",
          arguments: ["20261002 Предпокупка то", "20261002 Покупка то", "20260804 Покупка то"])
    func previousLayoutOccupiedMarkerLimits(head: String) throws {
        var pdf = try lastPage(.alfabank)
        let first = try #require(pdf.pages[0].firstIndex { $0.text == "SOUTH" })
        let last = try #require(pdf.pages[1].firstIndex { $0.text == "PART-SOUTH" })
        pdf.pages[0][first].text = head
        pdf.pages[1][last].text = head == "20261002 Покупка то" ? "варов" : "вара"
        let file = try parse(pdf, bank: .alfabank)
        try #require(file.rows.count == 3)
        #expect(file.rows[2].description == head)
        #expect(file.rows[2].pageCard == nil)
    }

    @Test("БНБ разделил продолжение просветом, последняя строка попала к новой дате",
          arguments: [0, 1, 2, 3])
    func previousLayoutOccupiedTightGap(prior: Int) async throws {
        let words = ["APTEKA", "TESTFARM", "MINSK", "CENTER"]
        let old = try legacyPharmacy(words, onNextPage: prior)
        let file = try pharmacy(words, onNextPage: 3) { pdf in
            pdf.pages[2].removeAll { $0.y < 90 }
            for i in pdf.pages[2].indices where pdf.pages[2][i].text == "CENTER" {
                pdf.pages[2][i].y = 130
            }
        }
        try #require(file.rows[2].unassignedPageTail == "TESTFARM MINSK")
        try #require(file.rows[3].pageDetail == "CENTER -")
        let deferred = prior == 1 || prior == 3 ? 1 : 2
        try await checkPharmacy(old, file, deferred: deferred)
    }

    @Test("Одна покупка Альфы сохраняется при появлении и исчезновении разрыва внутри маркера",
          arguments: [false, true], [false, true])
    func previousLayoutOccupiedSingleCard(wasSplit: Bool, another: Bool) async throws {
        func statement(split: Bool, extra: Bool) throws -> ParsedStatement {
            var pdf = AlfabankParserTests.statement(closing: extra ? "94.00" : "95.00")
            pdf.pages = [pdf.pages[0].filter { $0.y < 616 }]
            let note = split ? "20261001 MINSK Покупка то" : "20261001 MINSK Покупка товара CAFE"
            pdf.text(note, x: 90, y: 616)
            if split { pdf.text("вара CAFE", x: 90, y: 624) }
            pdf.text("02.10.2026", x: 45, y: 616)
            pdf.text("-5.00 BYN", x: 461, y: 616, .right)
            pdf.text("-5.00 BYN", x: 542, y: 616, .right)
            if extra {
                pdf.text("02.10.2026", x: 45, y: 652)
                pdf.text("LUNA", x: 90, y: 652)
                pdf.text("-1.00 BYN", x: 461, y: 652, .right)
                pdf.text("-1.00 BYN", x: 542, y: 652, .right)
            }
            pdf.text("1 / 1", x: 36, y: 752)
            let file = try AlfabankParserTests.parse(pdf)
            let count = extra ? 2 : 1
            try #require(file.rows.count == count)
            try #require(file.warnings.isEmpty)
            return file
        }
        let old = try statement(split: wasSplit, extra: false)
        let file = try statement(split: !wasSplit, extra: another)
        try #require(old.rows[0].bookedAt != file.rows[0].bookedAt)
        let db = try AppDatabase.inMemory()
        let bank = BankParsersBY.alfabank
        try await saveImport(firstImport(old, bank: bank), in: db)
        let (plan, history) = try await storedReplay(file, in: db, bank: bank)
        let warning = ParseWarning(reason: .deferredTransactions(count: 1))
        let names = another ? ["LUNA"] : []
        let expected: Int64 = another ? 9_400 : 9_500
        #expect(plan.newTransactions.map(\.merchantRaw) == names)
        #expect(plan.statement.warnings.contains(warning))
        #expect(balance(after: plan, history: history) == expected)
        if plan.hasChanges { try await saveImport(plan, in: db) }
        let (again, saved) = try await storedReplay(file, in: db, bank: bank)
        #expect(!again.hasChanges)
        #expect(again.statement.warnings.contains(warning))
        #expect(balance(after: again, history: saved) == expected)
    }

    @Test("БНБ учитывает несколько строк вплотную к дате на листе без шапки")
    func previousLayoutOccupiedTight() async throws {
        let words = ["APTEKA", "TESTFARM", "MINSK"]
        let old = try legacyPharmacy(words, onNextPage: 1)
        let file = try tightPharmacy(words, count: 2)
        try #require(file.rows[2].description == "APTEKA")
        let reward = "Комиссионное вознаграждение (money-back) TESTFARM MINSK -"
        try #require(file.rows[3].description == reward)
        try await checkPharmacy(old, file, deferred: 2)
    }

    private func tightPharmacy(_ words: [String], count: Int) throws -> ParsedStatement {
        let file = try pharmacy(words, onNextPage: count) { pdf in
            pdf.pages[2].removeAll { $0.y < 90 }
            for i in pdf.pages[2].indices where pdf.pages[2][i].y < 90 + 10 * CGFloat(count) {
                pdf.pages[2][i].y += 20
            }
        }
        let beginning = words.dropLast(count).joined(separator: " ")
        let ending = words.suffix(count).joined(separator: " ") + " -"
        try #require(file.rows[2].description == beginning)
        try #require(file.rows[3].pageDetail == ending)
        return file
    }

    @Test("Сдвиг от одной до четырёх строк БНБ учитывается в обе стороны вместе с отдельной покупкой",
          arguments: [1, 2, 3, 4], [false, true])
    func previousLayoutOccupiedTightRows(count: Int, reverse: Bool) throws {
        let words = ["APTEKA", "TESTFARM", "MINSK", "CENTER", "NORTH"]
        var file = try tightPharmacy(words, count: count)
        let date = file.rows[3].bookedAt.addingTimeInterval(60)
        let amount = Money(minorUnits: -100, currency: .byn)
        file.rows.insert(ParsedRow(bookedAt: date, amount: amount, description: "LUNA"), at: 4)
        file.closingBalance = Money(minorUnits: 3_487, currency: .byn)
        if reverse { file.rows.reverse() }
        for prior in 0...4 {
            let first = try firstImport(legacyPharmacy(words, onNextPage: prior))
            let plan = replay(file, on: first.account, history: first.newTransactions)
            let warning = ParseWarning(reason: .deferredTransactions(count: 2))
            #expect(plan.newTransactions.map(\.merchantRaw) == ["LUNA"])
            #expect(plan.supersededHolds.isEmpty)
            if prior < count {
                #expect(plan.duplicates == 3)
                #expect(plan.statement.warnings.contains(warning))
            } else {
                #expect(plan.duplicates == 5)
                #expect(plan.statement.warnings == file.warnings)
            }
            #expect(balance(after: plan, history: first.newTransactions) == 3_487)
            let saved = first.newTransactions + plan.newTransactions
            let again = replay(file, on: first.account, history: saved)
            #expect(!again.hasChanges)
            #expect(again.statement.warnings == plan.statement.warnings)
            #expect(balance(after: again, history: saved) == 3_487)
        }
    }

    @Test("Одна подходящая сторона стыка без шапки не скрывает новые операции БНБ",
          arguments: [false, true])
    func previousLayoutOccupiedTightIndependent(changeFirst: Bool) throws {
        let words = ["APTEKA", "TESTFARM", "MINSK"]
        let prior = changeFirst ? ["DRUGSTORE", "TESTFARM", "MINSK"] : ["APTEKA", "TESTFARM", "WEST"]
        let first = try firstImport(legacyPharmacy(prior, onNextPage: 1))
        let file = try tightPharmacy(words, count: 2)
        let plan = replay(file, on: first.account, history: first.newTransactions)
        let names = file.rows[2...3].map(\.description)
        #expect(plan.newTransactions.map(\.merchantRaw) == names)
        #expect(plan.statement.warnings == file.warnings)
        #expect(balance(after: plan, history: first.newTransactions) == -6_240)
    }

    @Test("У Альфы маркер возврата разрывается в любой букве при разном числе строк над датой",
          arguments: [1, 2, 3], [false, true])
    func previousLayoutOccupiedMarkerCuts(lines: Int, header: Bool) throws {
        let (old, input) = try splitRefund(day: "20261001")
        let bank = BankParsersBY.alfabank
        let first = try firstImport(old, bank: bank)
        let marker = "Возврат покупки"
        for cut in marker.indices.dropFirst() where marker[cut] != " " && marker[marker.index(before: cut)] != " " {
            var pdf = input
            let head = try #require(pdf.pages[0].firstIndex { $0.text.hasSuffix("Возврат") })
            pdf.pages[0][head].text = "20261001 MINSK " + marker[..<cut]
            pdf.pages[1].removeAll { $0.y == 79 || $0.y == 89 || (!header && $0.y < 79) }
            let tail = String(marker[cut...])
            let labels = lines == 1 ? [tail + " EAST"] : (lines == 2 ? [tail, "EAST"] : [tail, "EA", "ST"])
            for (i, label) in labels.enumerated() {
                pdf.text(label, x: 90, y: 79 + 10 * CGFloat(i))
            }
            let file = try parse(pdf, bank: .alfabank)
            try #require(file.rows.count == 3)
            try #require(file.rows[1].description.hasPrefix("20261001 "))
            let plan = replay(file, on: first.account, history: first.newTransactions, bank: bank)
            let warning = ParseWarning(reason: .deferredTransactions(count: 2))
            #expect(plan.duplicates == 1)
            #expect(plan.newTransactions.isEmpty)
            #expect(plan.statement.warnings.contains(warning))
            #expect(balance(after: plan, history: first.newTransactions) == 11_232)
        }
    }

    @Test("Разрыв внутри слова маркера возврата Альфы сохраняет защиту обеих строк")
    func previousLayoutOccupiedMarker() async throws {
        let (old, input) = try splitRefund(day: "20261001")
        var pdf = input
        let first = try #require(pdf.pages[0].firstIndex { $0.text.hasSuffix("Возврат") })
        let last = try #require(pdf.pages[1].firstIndex { $0.text == "покупки" })
        pdf.pages[0][first].text += " поку"
        pdf.pages[1][last].text = "пки"
        let file = try parse(pdf, bank: .alfabank)
        try #require(file.rows.count == 3)
        try #require(file.rows[1].unassignedPageTail == "пки EAST")
        try #require(file.rows[1].description == "20261001 MINSK Возврат поку")
        try await checkIncompletePair(old, file, bank: .alfabank)
    }
}
