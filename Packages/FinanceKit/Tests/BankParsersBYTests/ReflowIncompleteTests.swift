import BankParsersBY
import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

/// Изменение состава листа и необязательных реквизитов в вымышленных PDF.
extension StatementWrapTests {
    private func previousRows(_ pdf: PDFFixture, bank: Bank) throws -> ParsedStatement {
        var old = try parse(pdf, bank: bank)
        try #require(old.rows.count == 3)
        for i in [1, 2] {
            old.rows[i].description = try #require(old.rows[i].previousPageDescription)
            if let date = old.rows[i].previousPageDate { old.rows[i].bookedAt = date }
        }
        return old
    }

    private func checkIncompletePair(_ old: ParsedStatement, _ file: ParsedStatement, bank: Bank) async throws {
        let info = try #require(BankParsersBY.all.first { $0.bank.id == "by." + bank.rawValue }?.bank)
        let db = try AppDatabase.inMemory()
        let first = try firstImport(old, bank: info)
        try #require(balance(after: first, history: []) == 11_232)
        try await saveImport(first, in: db)
        let (plan, history) = try await storedReplay(file, in: db, bank: info)
        let warning = ParseWarning(reason: .deferredTransactions(count: 2))
        #expect(plan.newTransactions.map(\.merchantRaw) == [])
        #expect(plan.duplicates == 1)
        #expect(plan.statement.warnings.contains(warning))
        #expect(plan.supersededHolds.isEmpty)
        #expect(balance(after: plan, history: history) == 11_232)
        if plan.hasChanges { try await saveImport(plan, in: db) }
        let (again, saved) = try await storedReplay(file, in: db, bank: info)
        #expect(!again.hasChanges)
        #expect(again.statement.warnings.contains(warning))
        #expect(balance(after: again, history: saved) == 11_232)
    }

    private func splitRefund(day: String) throws -> (ParsedStatement, PDFFixture) {
        var pdf = fixture(.alfabank, .pageWrap)
        let head = try #require(pdf.pages[0].firstIndex { $0.text == "EAST" })
        let tail = try #require(pdf.pages[1].firstIndex { $0.text == "PART-EAST" })
        pdf.pages[0][head].text = day + " MINSK Возврат покупки"
        pdf.pages[1][tail].text = "EAST"
        let old = try previousRows(pdf, bank: .alfabank)
        try #require(old.rows[1].description == "MINSK Возврат покупки")
        try #require(old.rows[2].description == "EAST SOUTH PART-SOUTH")
        pdf.pages[0][head].text = day + " MINSK Возврат"
        pdf.pages[1][tail].text = "покупки"
        pdf.text("EAST", x: 90, y: 89)
        return (old, pdf)
    }

    @Test("Альфа узнаёт дату возврата при разрыве маркера перед двумя строками на новом листе",
          arguments: [false, true])
    func previousLayoutIncompleteCardDate(header: Bool) async throws {
        let (old, input) = try splitRefund(day: "20261001")
        var pdf = input
        if !header { pdf.pages[1].removeAll { $0.y < 79 } }
        let file = try parse(pdf, bank: .alfabank)
        try #require(file.rows.count == 3)
        try #require(file.rows[1].unassignedPageTail == "покупки EAST")
        try #require(file.rows[1].description == "20261001 MINSK Возврат")
        let day = old.rows[1].bookedAt.addingTimeInterval(86_400)
        try #require(file.rows[1].bookedAt == day)
        try await checkIncompletePair(old, file, bank: .alfabank)
    }

    @MainActor
    @Test("Дата возврата Альфы до окна поиска холдов попадает в сверку при открытии PDF")
    func previousLayoutIncompleteCardHistory() async throws {
        let (old, pdf) = try splitRefund(day: "20260915")
        let first = try firstImport(old, bank: BankParsersBY.alfabank)
        let db = try AppDatabase.inMemory()
        try await saveImport(first, in: db)
        let model = ImportModel(
            registry: ParserRegistry(parsers: [AlfabankParser()]), accounts: GRDBAccountRepository(database: db),
            transactions: GRDBTransactionRepository(database: db), imports: GRDBImportRepository(database: db),
            categories: GRDBCategoryRepository(database: db),
            categorizer: RuleBasedTransactionCategorizer(repository: GRDBCategoryRuleRepository(database: db))
        )
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: url) }
        try pdf.data().write(to: url)
        await model.open(url)
        await model.setTarget(.existing(first.account.id))
        let plan = try #require(model.plan)
        let warning = ParseWarning(reason: .deferredTransactions(count: 2))
        #expect(plan.newTransactions.map(\.merchantRaw) == [])
        #expect(plan.statement.warnings.contains(warning))
        let canConfirm = model.canConfirm
        #expect(!canConfirm)
        #expect(balance(after: plan, history: first.newTransactions) == 11_232)
    }

    @Test("БНБ учитывает спорное окончание и без повторной шапки перед вознаграждением")
    func previousLayoutIncompleteHeader() async throws {
        let words = ["APTEKA", "TESTFARM", "MINSK"]
        let old = try legacyPharmacy(words, onNextPage: 2)
        let file = try pharmacy(words, onNextPage: 1) { pdf in
            pdf.pages[2].removeAll { $0.y < 90 }
        }
        try #require(file.rows[2].description == "APTEKA TESTFARM")
        try #require(file.rows[3].description == "Комиссионное вознаграждение (money-back)")
        let warning = ParseWarning(reason: .unassignedFragment(page: 3))
        try #require(file.warnings.contains(warning))
        try await checkPharmacy(old, file, deferred: 2)
    }

    /// Все реквизиты SOUTH напечатаны внизу листа. За границей остаётся
    /// только вторая строка той же колонки, без следующей даты.
    private func lastPage(_ bank: Bank, header: Bool = true) throws -> PDFFixture {
        var pdf = fixture(bank, .comma)
        let page = pdf.pages.count - 1
        let bottom: CGFloat
        let top: CGFloat
        switch bank {
        case .alfabank: (bottom, top) = (720, 79)
        case .belarusbank: (bottom, top) = (783, 94)
        case .bnb: (bottom, top) = (769, 90)
        case .belinvestbank: throw ParseError.unsupportedFormat
        }
        let label = try #require(pdf.pages[page].first { $0.text == "SOUTH" })
        for var item in pdf.pages[page] where (100...140).contains(item.y) && item.text != "PART-SOUTH" {
            item.y += bottom - label.y
            pdf.pages[page - 1].append(item)
        }
        pdf.pages[page].removeAll { (100...140).contains($0.y) }
        if !header { pdf.pages[page].removeAll { $0.y < 100 } }
        pdf.text("PART-SOUTH", x: label.x, y: top)
        return pdf
    }

    @Test("Окончание на последнем листе без новой операции защищает старую пару",
          arguments: [Bank.alfabank, .belarusbank, .bnb], [false, true])
    func previousLayoutIncompleteLastPage(bank: Bank, header: Bool) async throws {
        let old = try previousRows(fixture(bank, .pageWrap), bank: bank)
        let pdf = try lastPage(bank, header: header)
        let file = try parse(pdf, bank: bank)
        try #require(file.rows.count == 3)
        try #require(file.rows[1].pageDetail == "EAST PART-EAST")
        try #require(file.rows[2].pageDetail == "SOUTH")
        let warning = ParseWarning(reason: .unassignedFragment(page: pdf.pages.count))
        #expect(file.warnings.contains(warning))
        try await checkIncompletePair(old, file, bank: bank)
    }

    @Test("Верхний номер листа БНБ не скрывает окончание последнего названия без шапки")
    func previousLayoutIncompletePageNumber() async throws {
        let old = try previousRows(fixture(.bnb, .pageWrap), bank: .bnb)
        var pdf = try lastPage(.bnb, header: false)
        let number = try #require(pdf.pages[2].firstIndex { $0.text == "3/3" })
        pdf.pages[2][number].y = 35
        let file = try parse(pdf, bank: .bnb)
        try #require(file.rows.count == 3)
        #expect(file.rows[2].unassignedPageTail == "PART-SOUTH")
        try await checkIncompletePair(old, file, bank: .bnb)
    }

    @Test("Совпадение начала названия или текста в колонке города сохраняет отдельную покупку БНБ",
          arguments: [false, true], [false, true])
    func previousLayoutIncompleteIndependent(city: Bool, header: Bool) async throws {
        var full = fixture(.bnb, .comma)
        var pdf = try lastPage(.bnb, header: header)
        let oldTail = try #require(full.pages[2].firstIndex { $0.text == "PART-SOUTH" })
        let tail = try #require(pdf.pages[2].firstIndex { $0.text == "PART-SOUTH" })
        if city {
            // Раньше BLR входило в название, теперь это продолжение адреса.
            full.pages[2][oldTail].text = "BLR"
            let address = try #require(pdf.pages[1].firstIndex { $0.y == 769 && $0.x == 467 })
            pdf.pages[1][address].text = "G. MINSK,"
            pdf.pages[2][tail].x = 467
            pdf.pages[2][tail].text = "BLR"
        } else {
            pdf.pages[2][tail].text = "PART-WEST"
        }
        let old = try parse(full, bank: .bnb)
        let file = try parse(pdf, bank: .bnb)
        try #require(file.rows.count == 3)
        let detail = city ? nil : "PART-WEST"
        #expect(file.rows[2].unassignedPageTail == detail)
        let db = try AppDatabase.inMemory()
        try await saveImport(firstImport(old), in: db)
        let (plan, history) = try await storedReplay(file, in: db)
        #expect(plan.newTransactions.map(\.merchantRaw) == ["SOUTH"])
        #expect(plan.statement.warnings == file.warnings)
        #expect(plan.duplicates == 2)
        #expect(balance(after: plan, history: history) == 11_231)
        try await saveImport(plan, in: db)
        let (again, saved) = try await storedReplay(file, in: db)
        #expect(again.duplicates == 3)
        #expect(!again.hasChanges)
        #expect(balance(after: again, history: saved) == 11_231)
    }

    private func pharmacyAtEdge(
        tail: Int, pending: Bool, mcc: Int?, header: Bool = true
    ) throws -> ParsedStatement {
        let file = try pharmacy(["APTEKA", "TESTFARM", "MINSK"], onNextPage: tail) { pdf in
            for i in pdf.pages[1].indices where pdf.pages[1][i].y == 749 {
                if pending && pdf.pages[1][i].x == 55 { pdf.pages[1][i].text = "В обработке" }
                if pdf.pages[1][i].x == 513 { pdf.pages[1][i].text = mcc.map(String.init) ?? "-" }
            }
            if pending { pdf.pages[1].removeAll { $0.y == 759 && $0.x == 82 } }
            if !header { pdf.pages[2].removeAll { $0.y < 90 } }
        }
        try #require(file.rows[2].isPending == pending)
        try #require(file.rows[2].mcc == mcc)
        return file
    }

    @Test("Прочерк вместо MCC при любом статусе позволяет лишь отложить неполную строку БНБ",
          arguments: [false, true], [false, true])
    func previousLayoutIncompleteMCC(wasPending: Bool, pending: Bool) async throws {
        for (prior, current) in [(nil, 5912), (5912, nil), (nil, nil)] as [(Int?, Int?)] {
            let old = try pharmacyAtEdge(tail: 0, pending: wasPending, mcc: prior)
            for header in [true, false] {
                let file = try pharmacyAtEdge(tail: 1, pending: pending, mcc: current, header: header)
                try await checkPharmacy(old, file, deferred: 1)
            }
        }
    }

    @Test("Разные известные MCC сохраняют отдельный платёж БНБ независимо от статуса",
          arguments: [false, true], [false, true])
    func previousLayoutIncompleteDistinctMCC(wasPending: Bool, pending: Bool) async throws {
        let old = try pharmacyAtEdge(tail: 0, pending: wasPending, mcc: 5411)
        let file = try pharmacyAtEdge(tail: 1, pending: pending, mcc: 5912)
        let db = try AppDatabase.inMemory()
        try await saveImport(firstImport(old), in: db)
        let (plan, history) = try await storedReplay(file, in: db)
        #expect(plan.newTransactions.map(\.merchantRaw) == ["APTEKA TESTFARM"])
        #expect(plan.newTransactions.first?.mcc == 5912)
        #expect(plan.supersededHolds.isEmpty)
        #expect(plan.statement.warnings == file.warnings)
        #expect(balance(after: plan, history: history) == -7_287)
        try await saveImport(plan, in: db)
        let (again, saved) = try await storedReplay(file, in: db)
        #expect(again.duplicates == 5)
        #expect(!again.hasChanges)
        #expect(balance(after: again, history: saved) == -7_287)
    }

    @Test("Единственная покупка БНБ заканчивается на листе без дат",
          arguments: [false, true])
    func previousLayoutIncompleteOnlyRow(header: Bool) throws {
        var pdf = try lastPage(.bnb, header: header)
        // Выписка с остатком после EAST включает лишь покупку 3 октября.
        pdf.pages[1].removeAll { (169...215).contains($0.y) }
        let start = try #require(pdf.pages[0].firstIndex { $0.y == 657 && $0.x == 249 })
        pdf.pages[0][start].text = "112.33 BYN"
        let period = try #require(pdf.pages[0].firstIndex { $0.y == 412 && $0.x == 249 })
        pdf.pages[0][period].text = "03.10.2026 - 31.10.2026"
        let file = try parse(pdf, bank: .bnb)
        try #require(file.rows.count == 1)
        try #require(file.rows[0].description == "SOUTH")
        let prior = try firstImport(parse(fixture(.bnb, .comma), bank: .bnb))
        let plan = replay(file, on: prior.account, history: prior.newTransactions)
        let warning = ParseWarning(reason: .deferredTransactions(count: 1))
        #expect(plan.statement.warnings.contains(warning))
        #expect(!plan.hasChanges)
        #expect(balance(after: plan, history: prior.newTransactions) == 11_232)
    }

    @Test("Беларусбанк может опустить MCC у покупки с окончанием на последнем листе",
          arguments: [false, true], [false, true])
    func previousLayoutIncompletePlaceMCC(omitOld: Bool, header: Bool) throws {
        var full = fixture(.belarusbank, .comma)
        var clipped = try lastPage(.belarusbank, header: header)
        if omitOld {
            full.pages[1].removeAll { $0.x == 564 }
        } else {
            clipped.pages[0].removeAll { $0.x == 564 && $0.y == 786 }
        }
        let old = try parse(full, bank: .belarusbank)
        let file = try parse(clipped, bank: .belarusbank)
        try #require(old.rows.count == 3)
        try #require(file.rows.count == 3)
        try #require(old.rows[2].mcc != file.rows[2].mcc)
        let bank = BankParsersBY.belarusbank
        let first = try firstImport(old, bank: bank)
        let plan = replay(file, on: first.account, history: first.newTransactions, bank: bank)
        let warning = ParseWarning(reason: .deferredTransactions(count: 1))
        #expect(plan.statement.warnings.contains(warning))
        #expect(plan.duplicates == 2)
        #expect(!plan.hasChanges)
        #expect(balance(after: plan, history: first.newTransactions) == 11_232)
    }

    @Test("Альфа сверяет дату и у последней покупки, но не подменяет дату другой операции",
          arguments: [false, true], [false, true])
    func previousLayoutIncompleteFinalCard(otherDay: Bool, header: Bool) throws {
        func card(_ pdf: PDFFixture, day: String) throws -> ParsedStatement {
            var pdf = pdf
            for page in pdf.pages.indices {
                for i in pdf.pages[page].indices {
                    switch pdf.pages[page][i].text {
                    case "SOUTH": pdf.pages[page][i].text = day + " MINSK Покупка"
                    case "PART-SOUTH": pdf.pages[page][i].text = "товара SOUTH"
                    default: break
                    }
                }
            }
            return try parse(pdf, bank: .alfabank)
        }
        let prior = try card(fixture(.alfabank, .comma), day: "20261002")
        let day = otherDay ? "20261001" : "20261002"
        let file = try card(lastPage(.alfabank, header: header), day: day)
        try #require(prior.rows.count == 3)
        try #require(file.rows.count == 3)
        try #require(prior.rows[2].description == "MINSK Покупка товара SOUTH")
        let raw = day + " MINSK Покупка"
        try #require(file.rows[2].description == raw)
        let bank = BankParsersBY.alfabank
        let first = try firstImport(prior, bank: bank)
        let plan = replay(file, on: first.account, history: first.newTransactions, bank: bank)
        let names = otherDay ? [raw] : []
        let warning = ParseWarning(reason: .deferredTransactions(count: 1))
        #expect(plan.newTransactions.map(\.merchantRaw) == names)
        #expect(plan.statement.warnings.contains(warning) == !otherDay)
        if otherDay { #expect(plan.newTransactions.first?.bookedAt == file.rows[2].bookedAt) }
        let expected: Int64 = otherDay ? 11_231 : 11_232
        #expect(balance(after: plan, history: first.newTransactions) == expected)
    }

    @Test("Переоценка и пропуск исходной суммы при неполном названии валютной покупки БНБ",
          arguments: [false, true], [false, true])
    func previousLayoutIncompleteExchange(omitOld: Bool, omitNew: Bool) throws {
        var old = try pharmacyAtEdge(tail: 0, pending: true, mcc: nil)
        var file = try pharmacyAtEdge(tail: 1, pending: false, mcc: 5912)
        let price = Money(minorUnits: -3_000, currency: .eur)
        old.rows[2].originalAmount = omitOld ? nil : price
        file.rows[2].originalAmount = omitNew ? nil : price
        file.rows[2].bookedAt.addTimeInterval(60)
        file.rows[2].amount = Money(minorUnits: -10_862, currency: .byn)
        file.closingBalance = Money(minorUnits: 3_599, currency: .byn)
        let first = try firstImport(old)
        let plan = replay(file, on: first.account, history: first.newTransactions)
        // Две разные суммы в BYN без признака валютной покупки не связаны.
        let separate = omitOld && omitNew
        let names = separate ? ["APTEKA TESTFARM"] : []
        let expected: Int64 = separate ? -7_275 : 3_587
        let warning = ParseWarning(reason: .deferredTransactions(count: 1))
        #expect(plan.newTransactions.map(\.merchantRaw) == names)
        #expect(plan.supersededHolds.isEmpty)
        #expect(plan.statement.warnings.contains(warning) == !separate)
        #expect(balance(after: plan, history: first.newTransactions) == expected)
    }

    @Test("После отсрочки полный PDF проводит тот же холд один раз")
    func previousLayoutIncompleteThenPosted() async throws {
        let old = try pharmacyAtEdge(tail: 0, pending: true, mcc: nil)
        let clipped = try pharmacyAtEdge(tail: 1, pending: false, mcc: 5912, header: false)
        let full = try pharmacyAtEdge(tail: 0, pending: false, mcc: 5912)
        let db = try AppDatabase.inMemory()
        let first = try firstImport(old)
        let hold = try #require(first.newTransactions.first { $0.amount.minorUnits == -10_874 })
        try await saveImport(first, in: db)
        let (deferred, _) = try await storedReplay(clipped, in: db)
        try #require(!deferred.hasChanges)
        let (posting, history) = try await storedReplay(full, in: db)
        try #require(posting.newTransactions.count == 1)
        #expect(posting.supersededHolds == [hold.id])
        #expect(balance(after: posting, history: history) == 3_587)
        try await saveImport(posting, in: db)
        for file in [clipped, full] {
            let (plan, saved) = try await storedReplay(file, in: db)
            #expect(!plan.hasChanges)
            #expect(plan.newTransactions.isEmpty)
            #expect(balance(after: plan, history: saved) == 3_587)
        }
    }
}
