import BankParsersBY
import Domain
import Foundation
import Persistence
@testable import StatementImport
import Testing

extension StatementWrapTests {
    private func reviewPDF(
        _ rows: [(String, Int)], euro: [Int: String] = [:], wrap: Int? = nil, samePrice: Bool = false
    ) throws -> ParsedStatement {
        var balance = 100
        let purchases = rows.enumerated().map { index, purchase in
            let (place, code) = purchase
            let cost = samePrice || place.hasPrefix("CAFE") ? 5 : 7
            balance -= cost
            let time = ("01.10.2026", cost == 5 ? "10:00" : "10:01")
            return BelarusbankParserTests.Row(
                performed: time, posted: time, place: [place], currency: euro[index] == nil ? "BYN" : "EUR",
                amount: euro[index] ?? "\(cost).00", accountAmount: "\(cost).00",
                balance: "\(balance).00", mcc: String(code)
            )
        }
        var pdf = BelarusbankParserTests.statement(
            rows: purchases, pageBreakAfter: wrap, opening: "100.00", closing: "\(balance).00"
        )
        if let wrap {
            let offset = 30 * CGFloat(wrap)
            for i in pdf.pages[0].indices where pdf.pages[0][i].y >= 354 + offset {
                pdf.pages[0][i].y += 420 - offset
            }
            for i in pdf.pages[1].indices where pdf.pages[1][i].y >= 94 { pdf.pages[1][i].y += 30 }
            pdf.text("CENTRAL", x: 300, y: 94)
        }
        var file = try BelarusbankParserTests.parse(pdf)
        try #require(file.rows.count == rows.count && file.warnings.isEmpty)
        if let wrap {
            for i in wrap...(wrap + 1) {
                file.rows[i].description = try #require(file.rows[i].previousPageDescription)
            }
        }
        return file
    }

    @Test("Две восстановленные пары не могут занять одни и те же старые номера",
          arguments: [nil, 3, 4] as [Int?], [false, true])
    func reflowReviewSharedKeys(extra: Int?, reverse: Bool) throws {
        let bank = BankParsersBY.belarusbank
        let cafe = ("CAFE CENTRAL", 5411)
        let market = ("MARKET", 5411)
        let old = try reviewPDF([cafe, ("CAFE", 5411), market, market], wrap: 1)
        let first = try firstImport(old, bank: bank)
        var rows = [cafe, cafe, market, market]
        if let extra { rows.insert(("CAFE", 5912), at: extra) }
        var file = try reviewPDF(rows)
        if reverse { file.rows.reverse() }
        let plan = replay(file, on: first.account, history: first.newTransactions, bank: bank)
        #expect(plan.duplicates == 4)
        #expect(plan.newTransactions.map(\.mcc) == (extra == nil ? [] : [5912]))
        #expect(plan.statement.warnings.isEmpty)
        #expect(balance(after: plan, history: first.newTransactions) == (extra == nil ? 7_600 : 7_100))
    }

    @Test("При конкуренции за один старый номер откладываются оба переноса")
    func reflowReviewConflictingPairs() throws {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let names = ["CAFE", "CENTRAL MARKET", "CENTRAL MALL"]
        var file = ParsedStatement(accountHint: AccountHint(currency: .byn), rows: names.map { reviewRow($0, at: date) })
        let first = try firstImport(file)
        file.rows = ["CAFE CENTRAL", "MARKET", "LUNA", "CAFE CENTRAL", "MALL"].map { reviewRow($0, at: date) }
        let plan = replay(file, on: first.account, history: first.newTransactions)
        #expect(plan.newTransactions.map(\.merchantRaw) == ["LUNA"])
        #expect(plan.statement.warnings.contains(ParseWarning(reason: .deferredTransactions(count: 4))))
    }

    @Test("Прямой повтор холда и старый перенос не определяют, чью заметку перенести", arguments: [false, true])
    func reflowReviewShownHold(reverse: Bool) throws {
        let date = Date(timeIntervalSince1970: 1_790_000_000)
        let cafe = reviewRow("CAFE", at: date)
        var firstHold = reviewRow("CENTRAL MARKET", at: date)
        firstHold.isPending = true
        var secondHold = reviewRow("MARKET", at: date)
        secondHold.isPending = true
        let old = ParsedStatement(accountHint: AccountHint(currency: .byn), rows: [cafe, firstHold, secondHold])
        var first = try firstImport(old)
        first.newTransactions[1].note = "Бронь 1"
        first.newTransactions[2].note = "Бронь 2"
        var file = old
        let posting = reviewRow("MARKET", at: date.addingTimeInterval(60))
        file.rows = [reviewRow("CAFE CENTRAL", at: date), secondHold, posting]
        if reverse { file.rows.reverse() }
        let plan = replay(file, on: first.account, history: first.newTransactions)
        #expect(plan.duplicates == 1 && plan.supersededHolds.isEmpty && plan.newTransactions.isEmpty)
        #expect(plan.statement.warnings.contains(ParseWarning(reason: .deferredTransactions(count: 2))))
    }

    private func holdStatement(_ rows: [(String, Int, Bool)]) throws -> ParsedStatement {
        var pdf = BNBBankParserTests.statement(opening: "100.00", closing: "\(100 - 5 * rows.count).00")
        pdf.pages.removeLast()
        pdf.pages[1].removeAll { $0.y >= 169 }
        for (i, row) in rows.enumerated() {
            let (name, code, pending) = row
            let y = CGFloat(169 + 36 * i)
            pdf.text(pending ? "В обработке" : "31.10.2026 10:00:", x: 55, y: y)
            if !pending { pdf.text("00", x: 82, y: y + 10) }
            pdf.text("31.10.2026", x: 124, y: y)
            pdf.text("10:00:00", x: 129, y: y + 10)
            pdf.text("Безналичная оплата", x: 173, y: y)
            for (line, word) in name.split(separator: " ").enumerated() {
                pdf.text(String(word), x: 263, y: y + CGFloat(line * 10))
            }
            pdf.text("- 5.00 BYN", x: 325, y: y)
            pdf.text("- 5.00", x: 379, y: y)
            pdf.text("BYN", x: 384, y: y + 10)
            pdf.text("\(95 - 5 * i).00", x: 416, y: y)
            pdf.text(String(code), x: 513, y: y)
        }
        let file = try BNBBankParserTests.parse(pdf)
        try #require(file.rows.count == rows.count && file.warnings.allSatisfy(\.isInformational))
        try #require(file.rows.map(\.description) == rows.map { $0.0 })
        try #require(file.rows.map(\.mcc) == rows.map { $0.1 })
        try #require(file.rows.map(\.isPending) == rows.map { $0.2 })
        try #require(file.rows.allSatisfy { $0.amount.minorUnits == -500 })
        return file
    }

    @Test("БНБ сохраняет неоднозначные холды и различает видимый и восстановленный стык",
          arguments: [false, true], [false, true])
    func reflowReviewVisibleAndMissing(holdLast: Bool, reverse: Bool) throws {
        // Один холд проведён, другой виден в PDF. Если нельзя различить их
        // даже по MCC, не меняем ни баланс, ни привязку заметок к холдам.
        let same = ("CENTRAL MARKET", 5411, true)
        var equal = try holdStatement([("CAFE", 5411, false), same, same])
        var next = [("CAFE CENTRAL", 5411, false), ("MARKET", 5411, false)]
        next.insert(same, at: holdLast ? next.count : 1)
        if reverse { next.reverse() }
        var settlement = try holdStatement(next)
        for omitCode in [false, true] {
            if omitCode {
                for i in equal.rows.indices { equal.rows[i].mcc = nil }
                for i in settlement.rows.indices { settlement.rows[i].mcc = nil }
            }
            let initial = try firstImport(equal)
            let history = initial.newTransactions
            let proposed = replay(settlement, on: initial.account, history: history)
            #expect(proposed.newTransactions.isEmpty && proposed.supersededHolds.isEmpty)
            #expect(proposed.statement.warnings.contains { !$0.isInformational })
            #expect(balance(after: proposed, history: history) == 8_500)

            // При том же видимом стыке PDF номер строки сохраняет смысл.
            // Различие между холдом и проведением даёт курсовую разницу.
            guard holdLast && !reverse else { continue }
            var visible = settlement
            visible.rows[0].previousPageDescription = "CAFE"
            visible.rows[1].previousPageDescription = "CENTRAL MARKET"
            visible.rows[0].previousPageBreaks = [2]
            visible.rows[1].previousPageBreaks = [2]
            let original = Money(minorUnits: -150, currency: .eur)
            var held = equal
            held.rows[1].originalAmount = original
            held.rows[2].originalAmount = original
            let foreign = try firstImport(held)
            visible.rows[1].originalAmount = original
            visible.rows[2].originalAmount = original
            visible.rows[1].amount = Money(minorUnits: -510, currency: .byn)
            let posted = replay(visible, on: foreign.account, history: foreign.newTransactions)
            #expect(posted.supersededHolds.count == 1)
            #expect(balance(after: posted, history: foreign.newTransactions) == 8_490)

            visible.rows[2].isPending = false
            let both = replay(visible, on: foreign.account, history: foreign.newTransactions)
            #expect(both.supersededHolds.count == 2)
            #expect(balance(after: both, history: foreign.newTransactions) == 8_490)
        }
    }

    @Test("БНБ проводит отдельную покупку после частичного проведения одинаковых холдов",
          arguments: [2, 3], [false, true])
    func reflowReviewLaterPayment(count: Int, hideCode: Bool) async throws {
        let same = ("CENTRAL MARKET", 5411, true)
        let original = Money(minorUnits: -150, currency: .eur)
        // Отдельное проведение в следующей выписке не меняет
        // уже разобранную пару у видимого разрыва.
        let pending = ("LUNA", 5912, true)
        let holds = Array(repeating: same, count: count)
        let last = count + 1
        var start = try holdStatement([("CAFE", 5411, false)] + holds + [pending])
        start.rows[last].originalAmount = original
        let db = try AppDatabase.inMemory()
        try await saveImport(firstImport(start), in: db)
        var partial = try holdStatement([("CAFE CENTRAL", 5411, false), ("MARKET", 5411, false), same])
        partial.rows[0].previousPageDescription = "CAFE"
        partial.rows[1].previousPageDescription = "CENTRAL MARKET"
        partial.rows[0].previousPageBreaks = [2]
        partial.rows[1].previousPageBreaks = [2]
        partial.rows.append(contentsOf: start.rows[3...])
        let (first, _) = try await storedReplay(partial, in: db)
        try #require(first.supersededHolds.count == 1)
        try await saveImport(first, in: db)
        if hideCode { partial.rows[2].mcc = nil }
        partial.rows[last].isPending = false
        partial.rows[last].amount = Money(minorUnits: -510, currency: .byn)
        let (second, prior) = try await storedReplay(partial, in: db)
        #expect(second.supersededHolds.count == 1)
        #expect(balance(after: second, history: prior) == 8_990 - Int64(count * 500))
        try await saveImport(second, in: db)
        let (repeatPlan, _) = try await storedReplay(partial, in: db)
        #expect(repeatPlan.duplicates == count + 2 && !repeatPlan.hasChanges)
    }

    @Test("БНБ сохраняет показанный холд при одноимённой покупке и проведении другого холда",
          arguments: [false, true], [false, true])
    func reflowReviewPendingRepeat(holdLast: Bool, reverse: Bool) async throws {
        let shown = ("CENTRAL MARKET", 5912, true)
        let old = try holdStatement([("CAFE", 5411, false), ("CENTRAL MARKET", 5411, true), shown])
        var first = try firstImport(old)
        first.newTransactions[1].note = "Бронь 5411"
        first.newTransactions[2].note = "Бронь 5912"
        let db = try AppDatabase.inMemory()
        try await saveImport(first, in: db)
        var rows = [("CENTRAL MARKET", 5912, false), ("MARKET", 5411, false), ("CAFE CENTRAL", 5411, false)]
        rows.insert(shown, at: holdLast ? rows.count : 1)
        if reverse { rows.reverse() }
        let file = try holdStatement(rows)
        for i in file.rows.indices where file.rows[i].mcc == 5912 {
            var ambiguous = file
            ambiguous.rows[i].mcc = nil
            let (deferred, _) = try await storedReplay(ambiguous, in: db)
            #expect(deferred.supersededHolds.isEmpty && deferred.newTransactions.isEmpty)
            #expect(deferred.statement.warnings.contains(ParseWarning(reason: .deferredTransactions(count: 3))))
        }

        let (plan, initial) = try await storedReplay(file, in: db)
        #expect(plan.duplicates == 2 && balance(after: plan, history: initial) == 8_000)
        #expect(plan.supersededHolds == [first.newTransactions[1].id])
        #expect(plan.newTransactions.filter { $0.mcc == 5411 }.map(\.note) == ["Бронь 5411"])
        #expect(plan.newTransactions.filter { $0.mcc == 5912 }.map(\.note) == [""])
        try await saveImport(plan, in: db)
        let (again, saved) = try await storedReplay(file, in: db)
        let active = saved.filter { $0.isPending && $0.deletedAt == nil }
        #expect(active.map(\.id) == [first.newTransactions[2].id] && active.map(\.note) == ["Бронь 5912"])
        #expect(again.duplicates == 4 && !again.hasChanges)
        #expect(balance(after: again, history: saved) == 8_000)
    }

    @Test("Старую сумму в евро подтверждает точный повтор, соседняя покупка в BYN самостоятельна",
          arguments: [[0, 1, 2], [1, 0, 2], [0, 3, 1, 2], [0, 1, 3, 2]], [false, true])
    func reflowReviewOriginal(order: [Int], reverse: Bool) throws {
        let bank = BankParsersBY.belarusbank
        let old = try reviewPDF([("CAFE", 5411), ("MARKET", 5411)], euro: [0: "1.50"], wrap: 0)
        let first = try firstImport(old, bank: bank)
        let cafe = ("CAFE CENTRAL", 5411)
        let purchases = [cafe, cafe, ("MARKET", 5411), ("LUNA", 5411)]
        let index = try #require(order.firstIndex(of: 0))
        var file = try reviewPDF(order.map { purchases[$0] }, euro: [index: "1.50"])
        if reverse { file.rows.reverse() }
        let plan = replay(file, on: first.account, history: first.newTransactions, bank: bank)
        #expect(plan.duplicates == 2 && plan.statement.warnings.isEmpty)
        let expected = order.contains(3) ? ["CAFE CENTRAL", "LUNA"] : ["CAFE CENTRAL"]
        #expect(plan.newTransactions.map(\.merchantRaw).sorted() == expected.map { "Оплата товаров и услуг " + $0 })
        #expect(plan.newTransactions.compactMap(\.originalAmount).isEmpty)
        #expect(balance(after: plan, history: first.newTransactions) == file.closingBalance?.minorUnits)
        let again = replay(file, on: first.account, history: first.newTransactions + plan.newTransactions, bank: bank)
        #expect(again.duplicates == order.count && !again.hasChanges)
    }

    @Test("Прямой повтор со вторым MCC оставляет первый номер для восстановленной пары",
          arguments: [[0, 1, 2, 3, 4], [0, 2, 3, 4, 1], [3, 4, 1, 0, 2], [0, 3, 4, 1, 2], [1, 0, 2, 3, 4]],
          [false, true])
    func reflowReviewCodes(order: [Int], reverse: Bool) throws {
        let bank = BankParsersBY.belarusbank
        let second = [("CAFE", 5912), ("CENTRAL MARKET", 5912)]
        let old = try reviewPDF([("CAFE", 5411), ("CENTRAL MARKET", 5411)] + second)
        let first = try firstImport(old, bank: bank)
        var file = try reviewPDF([("CAFE CENTRAL", 5411), ("CAFE CENTRAL", 5912), ("MARKET", 5411)] + second)
        file.rows = order.map { file.rows[$0] }
        if reverse { file.rows.reverse() }
        let plan = replay(file, on: first.account, history: first.newTransactions, bank: bank)
        #expect(plan.duplicates == 4 && plan.statement.warnings.isEmpty)
        #expect(plan.newTransactions.map(\.mcc) == [5912])
        #expect(plan.newTransactions.map(\.merchantRaw) == ["Оплата товаров и услуг CAFE CENTRAL"])
        #expect(balance(after: plan, history: first.newTransactions) == 7_100)
        let again = replay(file, on: first.account, history: first.newTransactions + plan.newTransactions, bank: bank)
        #expect(again.duplicates == 5 && !again.hasChanges)
    }

    @Test("Если банк не указал исходную сумму, две разные суммы в евро неразличимы",
          arguments: [false, true])
    func reflowReviewMissingOriginal(reverse: Bool) throws {
        let bank = BankParsersBY.belarusbank
        let old = try reviewPDF([("CAFE", 5411), ("MARKET", 5411)], wrap: 0, samePrice: true)
        let first = try firstImport(old, bank: bank)
        var file = try reviewPDF(
            [("CAFE CEN TRAL", 5411), ("CAFE CENTRAL", 5411), ("MARKET", 5411)],
            euro: [0: "1.50", 1: "2.00"], samePrice: true
        )
        if reverse { file.rows.reverse() }
        let plan = replay(file, on: first.account, history: first.newTransactions, bank: bank)
        #expect(plan.newTransactions.isEmpty && plan.duplicates == 0)
        #expect(plan.statement.warnings.contains(ParseWarning(reason: .deferredTransactions(count: 3))))
    }

    enum IndependentPurchase: CaseIterable {
        case euro, byn, anotherEuro, anotherEuroWithoutDirect
    }

    @Test("При любом порядке строк после записи остаётся именно самостоятельная покупка",
          arguments: IndependentPurchase.allCases)
    func reflowReviewCurrencyRepeats(_ purchase: IndependentPurchase) async throws {
        let bank = BankParsersBY.belarusbank
        let direct = purchase == .euro ? [("CAFE", 5912)] : (purchase == .anotherEuro ? [("CAFE", 5411)] : [])
        let old = try reviewPDF(
            [("CAFE", 5411), ("MARKET", 5411)] + direct,
            euro: purchase == .euro ? [:] : [0: "1.50"], wrap: 0, samePrice: true
        )
        let split = purchase == .byn ? "CAFE CEN TRAL" : "CAFE CENTRAL"
        let twoAmounts = purchase == .anotherEuro || purchase == .anotherEuroWithoutDirect
        let file = try reviewPDF(
            [(split, 5411), ("CAFE CENTRAL", 5411), ("MARKET", 5411)] + direct,
            euro: twoAmounts ? [0: "1.50", 1: "2.00"] : [0: "1.50"], samePrice: true
        )
        let expected = purchase == .byn ? nil : Money(minorUnits: twoAmounts ? -200 : -150, currency: .eur)
        let first = try firstImport(old, bank: bank)
        // Переставляем обе одноимённые строки, в том числе через MARKET и прямой повтор.
        for i in file.rows.indices {
            for j in file.rows.indices where j != i {
                var current = file
                current.rows = Array(file.rows.dropFirst(2))
                current.rows.insert(file.rows[0], at: j < i ? i - 1 : i)
                current.rows.insert(file.rows[1], at: j)
                let db = try AppDatabase.inMemory()
                try await saveImport(first, in: db)
                let (plan, _) = try await storedReplay(current, in: db, bank: bank)
                let added = try #require(plan.newTransactions.first)
                try #require(plan.newTransactions.count == 1 && plan.duplicates == old.rows.count)
                #expect(plan.statement.warnings.isEmpty)
                #expect(added.merchantRaw == "Оплата товаров и услуг CAFE CENTRAL")
                #expect(added.originalAmount == expected && added.mcc == 5411)
                try await saveImport(plan, in: db)
                for reverse in [false, true] {
                    if reverse { current.rows.reverse() }
                    let (again, saved) = try await storedReplay(current, in: db, bank: bank)
                    #expect(again.duplicates == file.rows.count && !again.hasChanges && again.statement.warnings.isEmpty)
                    #expect(balance(after: again, history: saved) == file.closingBalance?.minorUnits)
                    let stored = saved.filter { $0.importBatchID == plan.batchID && $0.deletedAt == nil }
                    #expect(stored.map(\.id) == [added.id] && stored.first?.originalAmount == expected)
                }
            }
        }
    }

    private func reviewRow(_ name: String, at date: Date) -> ParsedRow {
        let cost: Int64 = name == "LUNA" ? -111 : (name.hasPrefix("CAFE") ? -500 : -700)
        let amount = Money(minorUnits: cost, currency: .byn)
        var row = ParsedRow(bookedAt: date, amount: amount, description: name, mcc: 5411)
        row.pageDetail = name
        row.pageOptionalPrefix = "Безналичная оплата"
        return row
    }

    @Test("Одинаковые названия в разные даты не требуют пересмотра всей истории для каждой пары")
    func reflowReviewSearch() throws {
        func checks(_ count: Int) throws -> Int {
            let start = Date(timeIntervalSince1970: 1_790_000_000)
            let dates = (0..<count).map { start.addingTimeInterval(Double(120 * $0)) }
            let rows = dates.map { reviewRow("CAFE CENTRAL", at: $0.addingTimeInterval(30)) }
                + dates.map { reviewRow("MARKET WEST", at: $0.addingTimeInterval(60)) }
            let old = dates.map { reviewRow("CAFE", at: $0) } + [reviewRow("CENTRAL MARKET WEST", at: start)] + rows
            let file = ParsedStatement(accountHint: AccountHint(currency: .byn), rows: old)
            let first = try firstImport(file)
            let history = first.newTransactions
            var calls = 0
            let result = ImportDeduplicator.resolve(
                rows + [reviewRow("LUNA", at: start)], accountID: first.account.id,
                existing: Set(history.compactMap(\.fingerprint)),
                accountHistory: history, checkCancellation: { calls += 1 }
            )
            #expect(result.new.map { $0.row.description } == ["LUNA"])
            #expect(result.duplicates.count == 2 * count && result.deferredCount == 0)
            return calls
        }
        let small = try checks(60)
        let medium = try checks(120)
        let large = try checks(240)
        #expect(medium < 5 * small && large < 5 * medium)
    }

    @Test("Отмена проверки большой истории прерывает поиск до сверки пар")
    func reflowReviewLargeHistory() throws {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        var old = (0..<12_000).map { i in
            var row = reviewRow("ТОЧКА \(i)", at: start.addingTimeInterval(Double(i * 120)))
            row.amount = Money(minorUnits: -100 - Int64(i), currency: .byn)
            return row
        }
        old += [reviewRow("CAFE", at: start), reviewRow("CENTRAL MARKET", at: start)]
        let first = try firstImport(ParsedStatement(accountHint: AccountHint(currency: .byn), rows: old))
        let keys = Set(first.newTransactions.compactMap(\.fingerprint))
        let rows = ["CAFE CENTRAL", "MARKET", "LUNA"].map { reviewRow($0, at: start) }
        var calls = 0
        #expect(throws: CancellationError.self) {
            _ = try ImportDeduplicator.resolve(
                rows, accountID: first.account.id, existing: keys, accountHistory: first.newTransactions,
                checkCancellation: {
                    calls += 1
                    if calls == 30_000 { throw CancellationError() }
                }
            )
        }
        let result = ImportDeduplicator.resolve(
            rows, accountID: first.account.id, existing: keys, accountHistory: first.newTransactions
        )
        #expect(result.duplicates.count == 2 && result.new.map { $0.row.description } == ["LUNA"])
    }
}
