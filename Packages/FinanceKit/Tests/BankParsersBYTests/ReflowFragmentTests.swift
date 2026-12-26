import BankParsersBY
import Domain
import Foundation
import Persistence
import StatementImport
import Testing

/// Один и тот же текст может перейти на другую строку внутри ячейки
/// или на следующий лист до первой даты. В обоих случаях читаем вымышленный PDF.
extension StatementWrapTests {
    private static let reward = "Комиссионное вознаграждение (money-back)"

    /// Первые слова названия аптеки остаются внизу второго листа.
    /// На третьем после продолжения может появиться самостоятельная покупка.
    func pharmacy(
        _ words: [String], onNextPage count: Int, splitType: Bool = false, inserted: Bool = false,
        purchaseType: Bool = false, configure: ((inout PDFFixture) -> Void)? = nil
    ) throws -> ParsedStatement {
        var pdf = BNBBankParserTests.statement(closing: inserted ? "34.87" : "35.87")
        pdf.pages[1].removeAll { $0.text == "APTEKA" || $0.text == "TESTFARM" }
        for i in pdf.pages[1].indices where (229...239).contains(pdf.pages[1][i].y) {
            pdf.pages[1][i].y += 520
        }
        for (i, word) in words.dropLast(count).enumerated() {
            pdf.pages[1].append(.init(text: word, x: 263, y: 749 + 10 * CGFloat(i)))
        }

        let first = 90 + 10 * CGFloat(count)
        let reward = first + (inserted ? 30 : 20)
        for i in pdf.pages[2].indices where (90...800).contains(pdf.pages[2][i].y) {
            if pdf.pages[2][i].y >= 130 { pdf.pages[2][i].y += 10 }
            pdf.pages[2][i].y += reward - 90
        }
        for (i, word) in words.suffix(count).enumerated() {
            pdf.text(word, x: 263, y: 90 + 10 * CGFloat(i))
        }
        if purchaseType {
            pdf.pages[2].removeAll { $0.x == 173 && (reward...reward + 20).contains($0.y) }
            pdf.text(splitType ? "Безнали" : "Безналичная", x: 173, y: reward)
            pdf.text(splitType ? "чная оплата" : "оплата", x: 173, y: reward + 10)
        } else if splitType {
            pdf.pages[2].removeAll { $0.text == "(money-back)" }
            pdf.text("(money-", x: 173, y: reward + 20)
            pdf.text("back)", x: 173, y: reward + 30)
        }
        if inserted {
            pdf.text("06.10.2026", x: 55, y: first)
            pdf.text("06.10.2026", x: 124, y: first)
            pdf.text("12:00:00", x: 129, y: first + 10)
            pdf.text("Безналичная оплата", x: 173, y: first)
            pdf.text("LUNA", x: 263, y: first)
            pdf.text("- 1.00 BYN", x: 325, y: first)
            pdf.text("- 1.00", x: 379, y: first)
            pdf.text("BYN", x: 384, y: first + 10)
            pdf.text("5411", x: 513, y: first)
        }
        configure?(&pdf)
        let file = try BNBBankParserTests.parse(pdf)
        let size = inserted ? 6 : 5
        try #require(file.rows.count == size)
        if inserted { try #require(file.rows[3].description == "LUNA") }
        return file
    }

    func legacyPharmacy(_ words: [String], onNextPage count: Int) throws -> ParsedStatement {
        var old = try pharmacy(words, onNextPage: count)
        if count == 0 { return old }
        for i in [2, 3] { old.rows[i].description = try #require(old.rows[i].previousPageDescription) }
        let first = count == words.count ? "Безналичная оплата" : words.dropLast(count).joined(separator: " ")
        let tail = words.suffix(count).joined(separator: " ")
        try #require(old.rows[2].description == first)
        try #require(old.rows[3].description == Self.reward + " " + tail + " -")
        return old
    }

    func checkPharmacy(_ old: ParsedStatement, _ file: ParsedStatement, deferred: Int) async throws {
        let db = try AppDatabase.inMemory()
        let initial = try firstImport(old)
        try #require(balance(after: initial, history: []) == 3_587)
        try await saveImport(initial, in: db)
        let inserted = file.rows.count == 6
        let expected: Int64 = inserted ? 3_487 : 3_587
        let names = inserted ? ["LUNA"] : []
        let (plan, history) = try await storedReplay(file, in: db)
        #expect(plan.newTransactions.map(\.merchantRaw) == names)
        #expect(plan.duplicates == 5 - deferred)
        #expect(plan.supersededHolds.isEmpty)
        #expect(balance(after: plan, history: history) == expected)
        var warnings = file.warnings
        if deferred > 0 { warnings.append(ParseWarning(reason: .deferredTransactions(count: deferred))) }
        #expect(plan.statement.warnings == warnings)
        if plan.hasChanges { try await saveImport(plan, in: db) }

        let (again, saved) = try await storedReplay(file, in: db)
        let added = saved.filter { $0.importBatchID != initial.batchID }
        #expect(added.map(\.merchantRaw) == names)
        #expect(again.duplicates == file.rows.count - deferred)
        #expect(again.statement.warnings == warnings)
        #expect(!again.hasChanges)
        #expect(balance(after: again, history: saved) == expected)
    }

    @Test("Разрыв слова в типе вознаграждения БНБ не мешает узнать пару через новую покупку")
    func previousLayoutSplitReward() async throws {
        let name = ["APTEKA", "TESTFARM"]
        let old = try legacyPharmacy(name, onNextPage: 1)
        let file = try pharmacy(name, onNextPage: 0, splitType: true, inserted: true)
        try #require(file.rows[2].description == "APTEKA TESTFARM")
        try #require(file.rows[4].description == "Комиссионное вознаграждение (money- back)")
        try #require(file.rows[4].pageDetail == "-")
        try await checkPharmacy(old, file, deferred: 0)
    }

    @Test("При сдвиге стыка на одно слово обе спорные операции остаются на сверку")
    func previousLayoutShiftedFragment() async throws {
        let name = ["APTEKA", "TESTFARM", "MINSK"]
        let old = try legacyPharmacy(name, onNextPage: 2)
        let file = try pharmacy(name, onNextPage: 1)
        try #require(file.rows[2].description == "APTEKA TESTFARM")
        try #require(file.rows[3].description == Self.reward)
        try #require(file.rows[3].previousPageDescription == Self.reward + " MINSK -")
        let warning = ParseWarning(reason: .unassignedFragment(page: 3))
        try #require(file.warnings.contains(warning))
        try await checkPharmacy(old, file, deferred: 2)
    }

    @Test("Старое и новое число строк за границей листа, с покупкой перед вознаграждением и без неё",
          arguments: [0, 1, 2, 3], [0, 1, 2, 3])
    func previousLayoutFragmentMatrix(oldCount: Int, newCount: Int) async throws {
        let words = ["APTEKA", "TESTFARM", "MINSK"]
        let old = try legacyPharmacy(words, onNextPage: oldCount)
        for inserted in [false, true] {
            var file = try pharmacy(words, onNextPage: newCount, splitType: true, inserted: inserted)
            let head = newCount == words.count ? "Безналичная оплата" : words.dropLast(newCount).joined(separator: " ")
            try #require(file.rows[2].description == head)
            if newCount > 0 {
                let tail = words.suffix(newCount).joined(separator: " ")
                let receiver = inserted ? tail + " LUNA" : file.rows[3].description + " " + tail + " -"
                try #require(file.rows[3].previousPageDescription == receiver)
                let warning = ParseWarning(reason: .unassignedFragment(page: 3))
                try #require(file.warnings.contains(warning))
            }
            // Без переноса и при неизменном видимом стыке обе строки доказаны.
            // При новом стыке с пропуском фрагмента защищаем и прямое совпадение.
            let deferred: Int
            if (newCount == 0 && oldCount < words.count) || (newCount == oldCount && !inserted) {
                deferred = 0
            } else if oldCount == 0 || oldCount == newCount {
                deferred = 1
            } else {
                deferred = 2
            }
            try await checkPharmacy(old, file, deferred: deferred)
            file.rows.reverse()
            try await checkPharmacy(old, file, deferred: deferred)
        }
    }

    @Test("Разрыв в типе «Безналичная оплата» меняет присутствие типа в прежнем описании",
          arguments: [false, true], [false, true])
    func previousLayoutFragmentOptionalType(splitOld: Bool, inserted: Bool) async throws {
        let words = ["APTEKA", "TESTFARM"]
        var old = try pharmacy(words, onNextPage: 1, splitType: splitOld, purchaseType: true)
        for i in [2, 3] { old.rows[i].description = try #require(old.rows[i].previousPageDescription) }
        let label = splitOld ? "Безнали чная оплата TESTFARM -" : "TESTFARM -"
        try #require(old.rows[3].description == label)
        for count in [0, 1] {
            let file = try pharmacy(words, onNextPage: count, splitType: !splitOld,
                                    inserted: inserted, purchaseType: true)
            try await checkPharmacy(old, file, deferred: count == 0 ? 2 : 1)
        }
    }

    @Test("Разрыв в любой позиции типа операции учитывается в старой и новой выписке",
          arguments: ["-", "", "BONUS"], [false, true])
    func previousLayoutRewardPrefix(detail: String, inserted: Bool) throws {
        let name = ["APTEKA", "TESTFARM"]
        let prior = try legacyPharmacy(name, onNextPage: 1)
        let current = try pharmacy(name, onNextPage: 0, inserted: inserted)
        let expected: Int64 = inserted ? 3_487 : 3_587
        let names = inserted ? ["LUNA"] : []
        let index = inserted ? 4 : 3
        let type = Self.reward
        // Отдельные строки PDF разделяются пробелом. По очереди добавляем
        // такой пробел внутри каждого слова или убираем существующий.
        for cut in type.indices.dropFirst() where type[type.index(before: cut)] != " " {
            let suffix = type[cut...]
            let split = String(type[..<cut]) + (suffix.first == " " ? String(suffix.dropFirst()) : " " + suffix)
            for splitOld in [false, true] {
                var old = prior
                var file = current
                let prefix = splitOld ? type : split
                let previous = splitOld ? split : type
                old.rows[3].description = previous + " TESTFARM" + (detail.isEmpty ? "" : " " + detail)
                file.rows[index].description = detail == "BONUS" ? prefix + " BONUS" : prefix
                file.rows[index].pageDetail = detail
                file.rows[index].pageDetailPrefix = detail == "BONUS" ? nil : prefix
                let first = try firstImport(old)
                let history = first.newTransactions
                let plan = replay(file, on: first.account, history: history)
                let info = "Тип «\(split)», разрыв в старой выписке \(splitOld)"
                #expect(plan.newTransactions.map(\.merchantRaw) == names, "\(info)")
                #expect(plan.duplicates == 5, "\(info)")
                #expect(plan.statement.warnings == file.warnings, "\(info)")
                let saved = history + plan.newTransactions
                let again = replay(file, on: first.account, history: saved)
                #expect(!again.hasChanges, "\(info)")
                #expect(again.duplicates == file.rows.count, "\(info)")
                #expect(balance(after: again, history: saved) == expected, "\(info)")
            }
        }
    }

    @Test("Чужой фрагмент или другой тип не превращает независимые платежи в повтор",
          arguments: [false, true], [false, true])
    func previousLayoutFragmentIndependent(changeType: Bool, inserted: Bool) async throws {
        let words = ["APTEKA", "TESTFARM", "MINSK"]
        var old = try legacyPharmacy(words, onNextPage: 2)
        if changeType {
            old.rows[3].description = "Другое вознаграждение (money-back) TESTFARM MINSK -"
        } else {
            old.rows[3].description = Self.reward + " TESTFARM WEST -"
        }
        let file = try pharmacy(words, onNextPage: 1, splitType: true, inserted: inserted)
        let db = try AppDatabase.inMemory()
        try await saveImport(firstImport(old), in: db)
        let (plan, history) = try await storedReplay(file, in: db)
        let names = file.rows.dropFirst(2).dropLast().map(\.description)
        #expect(plan.newTransactions.map(\.merchantRaw) == names)
        #expect(plan.duplicates == 3)
        #expect(plan.statement.warnings == file.warnings)
        let expected: Int64 = inserted ? -6_340 : -6_240
        #expect(balance(after: plan, history: history) == expected)
        try await saveImport(plan, in: db)
        let (again, saved) = try await storedReplay(file, in: db)
        #expect(again.duplicates == file.rows.count)
        #expect(!again.hasChanges)
        #expect(balance(after: again, history: saved) == expected)
    }

    @Test("Сдвиг разрыва внутрь слова в колонке описания откладывает только две соседние строки",
          arguments: [Bank.alfabank, .belarusbank, .bnb], [false, true])
    func previousLayoutFragmentWithinWord(bank: Bank, inserted: Bool) throws {
        let info = try #require(BankParsersBY.all.first { $0.bank.id == "by." + bank.rawValue }?.bank)
        var pdf = fixture(bank, .pageWrap)
        var old = try parse(pdf, bank: bank)
        try #require(old.rows.count == 3)
        for i in [1, 2] { old.rows[i].description = try #require(old.rows[i].previousPageDescription) }
        let first = try firstImport(old, bank: info)

        // Раньше «PART-EAST» целиком уходило к SOUTH. Теперь за границей
        // листа две строки, которые нельзя уверенно присоединить к EAST.
        let page = pdf.pages.count - 1
        let head = try #require(pdf.pages[page - 1].firstIndex { $0.text == "EAST" })
        let tail = try #require(pdf.pages[page].firstIndex { $0.text == "PART-EAST" })
        let point = pdf.pages[page][tail]
        pdf.pages[page - 1][head].text = "EAST PART-"
        pdf.pages[page][tail].text = "EA"
        pdf.text("ST", x: point.x, y: point.y + 10)
        var file = try parse(pdf, bank: bank)
        try #require(file.rows.count == 3)
        try #require(file.rows[1].pageDetail == "EAST PART-")
        try #require(file.rows[1].unassignedPageTail == "EA ST")
        let expected: Int64 = inserted ? 11_132 : 11_232
        if inserted {
            let time = file.rows[1].bookedAt.addingTimeInterval(60)
            let amount = Money(minorUnits: -100, currency: .byn)
            file.rows.insert(ParsedRow(bookedAt: time, amount: amount, description: "LUNA"), at: 2)
            file.closingBalance = Money(minorUnits: expected, currency: .byn)
        }
        let names = inserted ? ["LUNA"] : []
        let warning = ParseWarning(reason: .deferredTransactions(count: 2))
        let plan = replay(file, on: first.account, history: first.newTransactions, bank: info)
        #expect(plan.newTransactions.map(\.merchantRaw) == names)
        #expect(plan.duplicates == 1)
        #expect(plan.statement.warnings.contains(warning))
        let saved = first.newTransactions + plan.newTransactions
        let again = replay(file, on: first.account, history: saved, bank: info)
        #expect(!again.hasChanges)
        #expect(again.statement.warnings.contains(warning))
        #expect(balance(after: again, history: saved) == expected)
    }

    @Test("Прямые повторы уже заняли свои номера, спорный фрагмент не скрывает новую покупку",
          arguments: [0, 2], [false, true])
    func previousLayoutFragmentDirect(oldCount: Int, reverse: Bool) throws {
        let words = ["APTEKA", "TESTFARM", "MINSK"]
        let old = try legacyPharmacy(words, onNextPage: oldCount)
        let first = try firstImport(old)
        var file = try pharmacy(words, onNextPage: 1)
        // Сами сохранённые платежи тоже есть в выписке целиком, без стыка.
        let end = oldCount == 0 ? 3 : 4
        var names = file.rows[2..<end].map(\.description)
        for prior in old.rows[2..<end] {
            var row = ParsedRow(bookedAt: prior.bookedAt, amount: prior.amount,
                                description: prior.description, mcc: prior.mcc)
            row.pageDetail = prior.description
            file.rows.append(row)
        }
        let expected: Int64 = oldCount == 0 ? -7_287 : -6_240
        file.closingBalance = Money(minorUnits: expected, currency: .byn)
        if reverse {
            file.rows.reverse()
            names.reverse()
        }
        let plan = replay(file, on: first.account, history: first.newTransactions)
        #expect(plan.duplicates == 5)
        #expect(plan.newTransactions.map(\.merchantRaw) == names)
        #expect(plan.statement.warnings == file.warnings)
        let saved = first.newTransactions + plan.newTransactions
        let again = replay(file, on: first.account, history: saved)
        #expect(again.duplicates == file.rows.count)
        #expect(!again.hasChanges)
        #expect(balance(after: again, history: saved) == expected)
    }

    @Test("Целое старое название подтверждают и свободные номера повторов, и действующий холд",
          arguments: [1, 2], [false, true])
    func previousLayoutFragmentRepeated(copies: Int, pending: Bool) throws {
        let words = ["APTEKA", "TESTFARM", "MINSK"]
        var old = try pharmacy(words, onNextPage: 0)
        old.rows[2].isPending = pending
        if copies == 2 { old.rows.append(old.rows[2]) }
        let expected: Int64 = copies == 2 ? -7_287 : 3_587
        old.closingBalance = Money(minorUnits: expected, currency: .byn)
        let first = try firstImport(old)
        let file = try pharmacy(words, onNextPage: 1)
        let plan = replay(file, on: first.account, history: first.newTransactions)
        let warning = ParseWarning(reason: .deferredTransactions(count: 1))
        #expect(plan.statement.warnings.contains(warning))
        #expect(plan.newTransactions.isEmpty)
        #expect(plan.supersededHolds.isEmpty)
        #expect(balance(after: plan, history: first.newTransactions) == expected)

        // Один и тот же текст и сумма при разных известных MCC не подтверждают покупку.
        var other = file
        other.rows[2].mcc = 5411
        let separate = replay(other, on: first.account, history: first.newTransactions)
        #expect(separate.newTransactions.map(\.merchantRaw) == ["APTEKA TESTFARM"])
        #expect(separate.supersededHolds.isEmpty)
        #expect(separate.statement.warnings == other.warnings)
    }
}
