import Domain
import Foundation
@testable import StatementImport
import Testing

extension ImportPlannerTests {
    @Test("Сходство с холдом только по старой разбивке страниц не удваивает списание",
          arguments: [false, true], [false, true])
    func weakPageHold(incomingHold: Bool, repriced: Bool) throws {
        try checkPageHold("LUNA", incomingHold: incomingHold, repriced: repriced)
    }

    @Test("Старое описание совпало дословно без подтверждения стыка. Сдвиг времени не доказывает отдельную покупку",
          arguments: [false, true], [false, true])
    func matchingOldPageName(incomingHold: Bool, incomplete: Bool) throws {
        try checkPageHold("LU NA", incomingHold: incomingHold, repriced: false, incomplete: incomplete)
    }

    @Test("Разные MCC при той же исходной сумме требуют сверки прежнего описания",
          arguments: [false, true], [false, true])
    func pageHoldConflictingMCC(incomingHold: Bool, incomplete: Bool) throws {
        for name in ["LU NA", "LUNA"] {
            try checkPageHold(name, incomingHold: incomingHold, repriced: true, incomplete: incomplete, code: 5411)
        }
    }

    @Test("При совпадении только номера и суммы разные MCC не доказывают независимость на стыке",
          arguments: [false, true], [false, true])
    func pageHoldWithoutMerchant(incomingHold: Bool, incomplete: Bool) throws {
        try checkPageHold("123 456", incomingHold: incomingHold, repriced: false, incomplete: incomplete,
                          code: 5411, split: ("123", "456"))
    }

    @Test("Точный повтор снимает спор о разных MCC только для своего холда",
          arguments: [false, true], [2, 3])
    func pageHoldExactPeers(incomingHold: Bool, count: Int) {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let euro = Money(minorUnits: -1000, currency: .eur)
        let direction: Double = incomingHold ? -1 : 1
        var neighbor = row(-300, "NOVA LU")
        neighbor.previousPageDescription = "NOVA"
        neighbor.previousPageBreaks = [2]
        var candidate = row(-3498, "NA", hours: direction * 12, mcc: 5411)
        candidate.originalAmount = euro
        candidate.previousPageDescription = "LU NA"
        candidate.previousPageBreaks = [2]
        candidate.isPending = incomingHold

        var saved: [FinanceTransaction] = []
        var exact: [ParsedRow] = []
        for index in 0..<count {
            let time = index == 0 ? 0 : direction * Double(12 + index)
            var item = row(-3510, "LU NA", hours: time, mcc: 5812)
            item.originalAmount = euro
            item.isPending = !incomingHold
            let key = ImportDeduplicator.fingerprint(for: item, accountID: card.id, occurrence: 0)
            saved.append(item.holdCandidate(accountID: card.id, fingerprint: key))
            item.isPending = incomingHold
            exact.append(item)
        }
        let keys = Set(saved.compactMap(\.fingerprint))
        for order in [false, true] {
            for missing in 0...count {
                let peers = Array(exact.dropFirst(missing))
                let page = [neighbor, candidate]
                let rows = order ? peers + page : page + peers
                func plan(_ history: [FinanceTransaction], rows: [ParsedRow], partial: Bool = false) -> ImportPlan {
                    let warnings: [ParseWarning] = partial ? [.init(line: 9, reason: .unreadableAmount)] : []
                    let file = ParsedStatement(accountHint: AccountHint(currency: .byn), rows: rows, warnings: warnings)
                    return ImportPlanner.plan(
                        statement: file, bank: bank, account: card, isNewAccount: false,
                        existingFingerprints: keys, existingAccounts: [card], earliestTransactionDate: start,
                        recentTransactions: history, accountTransactions: history, walletName: "Наличные"
                    )
                }
                // Уже занятый сосед может быть без MCC или с кодом самой
                // спорной строки. Наличие его пары не закрывает первый холд.
                for code: Int? in [5812, nil, 5411, 9999] {
                    var history = saved
                    for index in missing..<count { history[index].mcc = code }
                    var input = rows
                    for index in input.indices where input[index].description == "LU NA" {
                        input[index].mcc = code
                    }
                    let result = plan(history, rows: input)
                    let new = result.newTransactions.map(\.merchantRaw)
                    let scenario = "MCC \(String(describing: code)), без пары \(missing), перестановка \(order)"
                    #expect(new.contains(neighbor.description), "\(scenario)")
                    #expect(new.contains(candidate.description) == (missing == 0))
                    #expect(result.statement.warnings.isEmpty == (missing == 0))
                    if missing > 0 {
                        #expect(result.statement.warnings.last?.reason == .deferredTransactions(count: 1))
                    }
                    let expected = incomingHold ? [] : Array(saved.dropFirst(missing)).map(\.id)
                    #expect(Set(result.replacedHolds.map(\.id)) == Set(expected))
                    #expect(result.cancelledHolds.isEmpty && result.walletTransactions.isEmpty)
                    #expect(result.duplicates == (incomingHold ? peers.count : 0))
                }
                if !incomingHold, missing > 0 {
                    let partial = plan(saved, rows: rows, partial: true)
                    #expect(partial.replacedHolds.isEmpty && partial.cancelledHolds.isEmpty)
                    #expect(partial.newTransactions.map(\.merchantRaw) == [neighbor.description])
                    #expect(partial.statement.warnings.last?.reason == .deferredTransactions(count: 1 + peers.count))
                }
            }
            saved.reverse()
            exact.reverse()
        }
    }

    private func checkPageHold(
        _ name: String, incomingHold: Bool, repriced: Bool, incomplete: Bool = false, code: Int? = nil,
        split: (String, String) = ("LU", "NA")
    ) throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let eur = Money(minorUnits: -1000, currency: .eur)
        var saved = row(-3510, name, mcc: 5812)
        saved.isPending = !incomingHold
        saved.originalAmount = repriced ? eur : nil
        let key = ImportDeduplicator.fingerprint(for: saved, accountID: card.id, occurrence: 0)
        var existing = saved.holdCandidate(accountID: card.id, fingerprint: key)
        existing.note = "Сохранённая строка"

        var neighbor = row(-300, "NOVA " + split.0)
        neighbor.previousPageDescription = "NOVA"
        neighbor.previousPageBreaks = [2]
        var candidate = row(repriced ? -3498 : -3510, split.1, hours: incomingHold ? -12 : 12)
        candidate.originalAmount = saved.originalAmount
        candidate.mcc = code
        candidate.isPending = incomingHold
        candidate.previousPageDescription = split.0 + " " + split.1
        candidate.previousPageBreaks = [2]
        func plan(_ rows: [ParsedRow]) -> ImportPlan {
            let warnings: [ParseWarning] = incomplete ? [.init(line: 9, reason: .unreadableAmount)] : []
            let input = ParsedStatement(accountHint: AccountHint(currency: .byn), rows: rows, warnings: warnings)
            return ImportPlanner.plan(
                statement: input, bank: bank, account: card, isNewAccount: false,
                existingFingerprints: [key], existingAccounts: [card], earliestTransactionDate: start,
                recentTransactions: [existing], accountTransactions: [existing], walletName: "Наличные"
            )
        }
        let pending = plan([neighbor, candidate])
        #expect(pending.newTransactions.map(\.merchantRaw) == [neighbor.description])
        #expect(pending.statement.warnings.last?.reason == .deferredTransactions(count: 1))
        #expect(pending.duplicates == 0 && pending.supersededHolds.isEmpty)

        #expect(pending.links.isEmpty && pending.walletTransactions.isEmpty)
        guard !incomplete else { return }
        // Отдельное точное проведение занимает соответствующий холд.
        // Та же старая разбивка уже не повод пропускать соседнюю покупку.
        var exact = saved
        exact.isPending = incomingHold
        let resolved = plan([neighbor, candidate, exact])
        #expect(resolved.statement.warnings.isEmpty)
        #expect(resolved.newTransactions.contains { $0.merchantRaw == candidate.description })
        #expect(resolved.newTransactions.contains { $0.merchantRaw == neighbor.description })
    }

    @Test("Совпадение суммы с чужим стыком не мешает точному проведению другого холда",
          arguments: [false, true])
    func independentReviewOffPage(withBreak: Bool) {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let source = [row(-3510, "LUNA"), row(-500, "ORION")]
        let holds = source.map { item in
            var pending = item
            pending.isPending = true
            let key = ImportDeduplicator.fingerprint(for: pending, accountID: card.id, occurrence: 0)
            return pending.holdCandidate(accountID: card.id, fingerprint: key)
        }
        var rows = [row(-300, "VEGA SKY"), row(-3510, "LYRA"), row(-3510, "LU NA", hours: 12), source[1]]
        if withBreak {
            rows[0].previousPageDescription = "VEGA"
            rows[1].previousPageDescription = "SKY LYRA"
            rows[0].previousPageBreaks = [2]
            rows[1].previousPageBreaks = [2]
        }
        let input = ParsedStatement(accountHint: AccountHint(currency: .byn), rows: rows)
        let plan = ImportPlanner.plan(
            statement: input, bank: bank, account: card, isNewAccount: false,
            existingFingerprints: Set(holds.compactMap(\.fingerprint)), existingAccounts: [card],
            earliestTransactionDate: start, recentTransactions: holds, accountTransactions: holds, walletName: "Наличные"
        )
        #expect(plan.newTransactions.map(\.merchantRaw) == ["VEGA SKY", "LYRA", "ORION"])
        #expect(plan.supersededHolds == [holds[1].id])
        #expect(plan.statement.warnings.last?.reason == .ambiguousHolds(count: 1))
    }

    @Test("Спорное проведение не удваивает списание и не создаёт кошелёк",
          arguments: [("ATM LUNA", "ATM LUNA"), ("LUNA", "LU NA")], [false, true])
    func repricedHold(names: (String, String), incomplete: Bool) throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let eur = Money(minorUnits: -1000, currency: .eur)
        var pending = row(-3510, names.0, mcc: 5812)
        pending.originalAmount = eur
        pending.isPending = true
        let key = ImportDeduplicator.fingerprint(for: pending, accountID: card.id, occurrence: 0)
        var hold = pending.holdCandidate(accountID: card.id, fingerprint: key)
        hold.categoryLocked = true
        hold.categoryID = FinanceCategory.ID()
        hold.note = "За подарок"
        var posted = row(-3498, names.1, hours: 24)
        posted.originalAmount = eur
        let other = row(-300, "NOVA", hours: 25)
        let warnings: [ParseWarning] = incomplete ? [ParseWarning(line: 3, reason: .unreadableAmount)] : []
        let later = DateInterval(start: posted.bookedAt, duration: 40 * 86_400)
        for rows in [[posted, other], [other, posted]] {
            let input = ParsedStatement(accountHint: AccountHint(currency: .byn), period: later,
                                        openingBalance: Money(minorUnits: 1200, currency: .byn),
                                        rows: rows, warnings: warnings)
            let plan = ImportPlanner.plan(
                statement: input, bank: bank, account: card, isNewAccount: false,
                existingFingerprints: [key], existingAccounts: [card], earliestTransactionDate: start,
                recentTransactions: [hold], accountTransactions: [hold], walletName: "Наличные"
            )
            #expect(plan.newTransactions.map(\.merchantRaw) == ["NOVA"])
            #expect(plan.supersededHolds.isEmpty && plan.duplicates == 0)
            #expect(plan.walletTransactions.isEmpty && plan.newWallets.isEmpty)
            #expect(!plan.updatesOpeningBalance && plan.links.isEmpty)
            let expected: ParseWarning.Reason = incomplete ? .deferredHolds(count: 1) : .ambiguousHolds(count: 1)
            #expect(plan.statement.warnings.last?.reason == expected)
        }
    }
}

extension HoldMatcherTests {
    @Test("В одной валюте проверяем смену признака наличных даже без ручного ответа",
          arguments: [5812, 9999], [false, true])
    func cashSignalAtSameAmount(code: Int, codeOnHold: Bool) {
        var hold = transaction(-700, "ATM LUNA", pending: true, fingerprint: "ph:one")
        var next = transaction(-700, "ATM LUNA", days: 1, fingerprint: "h:next")
        if codeOnHold { hold.mcc = code } else { next.mcc = code }
        let period = DateInterval(start: hold.bookedAt, duration: 40 * 86_400)
        for incomplete in [false, true] {
            let result = HoldMatcher.resolve(new: [next], existing: [hold], statementFingerprints: [],
                                             period: period, incomplete: incomplete)
            #expect(result.replaced.isEmpty && result.cancelled.isEmpty)
            #expect(result.deferred == [next.id])
        }
        let older = HoldMatcher.resolve(new: [hold], existing: [next], statementFingerprints: [], period: nil)
        #expect(older.alreadyPosted.isEmpty && older.deferred == [hold.id])
        var exact = next
        exact.bookedAt = hold.bookedAt
        exact.fingerprint = "h:one"
        #expect(HoldMatcher.matches(hold: hold, posted: exact))
        // С одинаковым кодом в обеих выписках причина отсрочки исчезает.
        hold.mcc = code
        next.mcc = code
        #expect(HoldMatcher.matches(hold: hold, posted: next))
    }

    @Test("Слабая связь откладывается в обоих порядках. Точная пара освобождает соседнюю покупку",
          arguments: [false, true])
    func doubtfulHold(reverse: Bool) {
        var hold = transaction(-700, "LUNA", pending: true, fingerprint: "ph:one")
        hold.categoryLocked = true
        hold.categoryID = FinanceCategory.ID()
        hold.mcc = 5812
        let exact = transaction(-700, "LU NA", fingerprint: "h:one")
        var other = transaction(-700, "l uNa", days: 1, fingerprint: "h:other")
        func resolve(_ new: [FinanceTransaction], _ saved: [FinanceTransaction]) -> HoldMatcher.Resolution {
            HoldMatcher.resolve(new: new, existing: saved, statementFingerprints: [], period: nil)
        }
        let unmatched = resolve([other], [hold])
        #expect(unmatched.replaced.isEmpty && unmatched.deferred == [other.id])
        let older = resolve([hold], [other])
        #expect(older.alreadyPosted.isEmpty && older.deferred == [hold.id])
        let rows = reverse ? [exact, other] : [other, exact]
        let result = resolve(rows, [hold])
        #expect(result.replaced == [exact.id: hold])
        #expect(result.deferred.isEmpty)
        let back = resolve([hold], rows)
        #expect(back.alreadyPosted == [hold.id] && back.deferred.isEmpty)
        other.mcc = 5411
        #expect(resolve([other], [hold]).deferred.isEmpty)
        other.mcc = 5812
        #expect(resolve([other], [hold]).deferred == [other.id])
        let explicit = HoldMatcher.resolve(new: [other], existing: [hold], statementFingerprints: ["ph:one"], period: nil)
        #expect(explicit.deferred.isEmpty)
    }

    @Test("Две равноценные версии не переносят решение на произвольное проведение")
    func tiedHolds() {
        let one = transaction(-700, "LUNA", pending: true)
        let two = transaction(-700, "LUNA", pending: true)
        let posted = transaction(-700, "LUNA", days: 1)
        for holds in [[one, two], [two, one]] {
            let result = HoldMatcher.resolve(new: [posted], existing: holds, statementFingerprints: [], period: nil)
            #expect(result.replaced.isEmpty && result.deferred == [posted.id])
        }
    }
}
