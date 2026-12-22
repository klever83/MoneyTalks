import Domain
import Foundation
@testable import StatementImport
import Testing

extension ImportPlannerTests {
    /// Один сохранённый платёж похож сразу на две новые строки. Ни расстояние
    /// в сутки, ни порядок строк не доказывают, какая из них относится к нему.
    @Test("Спорный кандидат не расходует холд и не создаёт второе списание или кошелёк",
          arguments: ["ATM 123", "ATM LUNA", "", "123", "LUNA"], [false, true])
    func competingPayments(name: String, reverseFiles: Bool) throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let eur = Money(minorUnits: -1000, currency: .eur)
        var saved = row(reverseFiles ? -3498 : -3510, name, hours: 48, mcc: reverseFiles ? nil : 5812)
        saved.isPending = !reverseFiles
        saved.originalAmount = eur
        let key = ImportDeduplicator.fingerprint(for: saved, accountID: card.id, occurrence: 0)
        var first = row(reverseFiles ? -3510 : -3498, name, hours: reverseFiles ? 24 : 72)
        first.originalAmount = eur
        first.isPending = reverseFiles
        if reverseFiles { first.mcc = 5812 }
        // У обычного продавца только разные MCC не дают подтвердить пару.
        if name == "LUNA" {
            if reverseFiles { saved.mcc = 5411 } else { first.mcc = 5411 }
        }
        let history = saved.holdCandidate(accountID: card.id, fingerprint: key)
        var second = first
        second.bookedAt = start.addingTimeInterval(reverseFiles ? 0 : 96 * 3600)
        var other = first
        other.description = "NOVA"
        let period = DateInterval(start: start, duration: 40 * 86_400)
        for incomplete in [false, true] {
            let notices: [ParseWarning] = incomplete ? [.init(line: 9, reason: .unreadableAmount)] : []
            for rows in [[first, other], [first, other, second], [second, first, other], [other, second, first]] {
                let input = ParsedStatement(accountHint: AccountHint(currency: .byn), period: period,
                                            rows: rows, warnings: notices)
                let plan = ImportPlanner.plan(
                    statement: input, bank: bank, account: card, isNewAccount: false,
                    existingFingerprints: [key], existingAccounts: [card], earliestTransactionDate: start,
                    recentTransactions: [history], accountTransactions: [history], walletName: "Наличные"
                )
                let titles = plan.newTransactions.map(\.merchantRaw)
                #expect(titles == ["NOVA"])
                #expect(plan.supersededHolds.isEmpty && plan.duplicates == 0)
                #expect(plan.walletTransactions.isEmpty && plan.newWallets.isEmpty)
                #expect(plan.links.isEmpty && !plan.updatesOpeningBalance)
                let count = rows.count - 1
                let reason: ParseWarning.Reason = incomplete ? .deferredHolds(count: count) : .ambiguousHolds(count: count)
                #expect(plan.statement.warnings.last?.reason == reason)
            }
        }
    }

    enum DisputedPage: CaseIterable, Sendable {
        case none, hold, legacyReference
    }

    @Test("Конкретный спор защищает свой холд, а пропуск в истории защищает и независимые",
          arguments: [false, true], DisputedPage.allCases)
    func expiryWithDispute(incomplete: Bool, page: DisputedPage) {
        let pageDeferred = page != .none
        let skipped = page == .legacyReference
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let period = DateInterval(start: start, duration: 40 * 86_400)
        func hold(_ name: String) -> FinanceTransaction {
            var pending = row(-3510, name)
            pending.isPending = true
            let key = ImportDeduplicator.fingerprint(for: pending, accountID: card.id, occurrence: 0)
            return pending.holdCandidate(accountID: card.id, fingerprint: key)
        }
        let independent = hold("NOVA")
        var saved = [hold("LUNA"), independent]
        var rows = [row(-3510, "LUNA", hours: 12), row(-3510, "LUNA", hours: 24)]
        if pageDeferred {
            saved.append(hold("ORI ON"))
            var neighbor = row(-300, "VEGA ORI")
            neighbor.previousPageDescription = "VEGA"
            neighbor.previousPageBreaks = [2]
            var candidate = row(-3510, "ON", hours: 12)
            candidate.previousPageDescription = "ORI ON"
            candidate.previousPageBreaks = [2]
            // Раньше суффикс «#1» мог означать вторую строку с тем же
            // номером. Такой спор нельзя разрешить просто выбором холда.
            if skipped { candidate.bankReference = "SHOP#1" }
            rows += [neighbor, candidate]
        }
        let notices: [ParseWarning] = incomplete ? [.init(line: 9, reason: .unreadableAmount)] : []
        let input = ParsedStatement(accountHint: AccountHint(currency: .byn), period: period,
                                    rows: rows, warnings: notices)
        let plan = ImportPlanner.plan(
            statement: input, bank: bank, account: card, isNewAccount: false,
            existingFingerprints: Set(saved.compactMap(\.fingerprint)).union(skipped ? ["ref:SHOP#1"] : []),
            existingAccounts: [card],
            earliestTransactionDate: start, recentTransactions: saved, accountTransactions: saved, walletName: "Наличные"
        )
        // Ответ о конкретном проведении доступен на полной выписке.
        // Дубль с неоднозначным номером таким ответом подтвердить нельзя.
        let expected = incomplete || skipped ? [] : [independent.id]
        if pageDeferred {
            let positions = plan.holdReview?.rows.map(\.position) ?? []
            #expect(positions.contains(4) == (!incomplete && !skipped))
        }
        #expect(plan.cancelledHolds.map(\.id) == expected)
        #expect(plan.replacedHolds.isEmpty)
        let names = pageDeferred ? ["VEGA ORI"] : []
        #expect(plan.newTransactions.map(\.merchantRaw) == names)
        let reason = plan.statement.warnings.last?.reason
        if pageDeferred {
            #expect(reason == .deferredTransactions(count: 3))
        } else if incomplete {
            #expect(reason == .deferredHolds(count: 2))
        } else {
            #expect(reason == .ambiguousHolds(count: 2))
        }
    }

    @Test("Предупреждение объясняет риск двойного списания без совета повторить ту же выписку")
    func holdWarning() {
        let reasons: [ParseWarning.Reason] = [.ambiguousHolds(count: 2), .deferredTransactions(count: 2)]
        for reason in reasons {
            let message = ParseWarning(reason: reason).message
            #expect(message.contains("2") && message.contains("холд"))
            #expect(!message.contains("импорт") && !message.contains("Импортируйте"))
            #expect(message.contains("дважды"))
        }
    }
}

extension HoldMatcherTests {
    @Test("Противоречащий MCC при совпадении исходной суммы не снимает неопределённость даже без имени",
          arguments: ["", "ATM 123", "123", "LUNA"], [5411, 9999])
    func conflictingCodeWithoutName(name: String, code: Int) {
        let eur = Money(minorUnits: -1000, currency: .eur)
        var hold = transaction(-3510, name, pending: true, original: eur, fingerprint: "ph:one")
        hold.mcc = 5812
        var near = transaction(-3498, name, days: 1, original: eur, fingerprint: "h:two")
        near.mcc = code
        var later = transaction(-3488, name, days: 2, original: eur, fingerprint: "h:three")
        later.mcc = code
        var exact = transaction(-3510, name, original: eur, fingerprint: "h:one")
        exact.mcc = code
        for rows in [[near], [near, later], [later, near], [exact, later]] {
            let forward = HoldMatcher.resolve(new: rows, existing: [hold], statementFingerprints: [], period: nil)
            #expect(forward.deferred == Set(rows.map(\.id)))
            #expect(forward.replaced.isEmpty && forward.cancelled.isEmpty)
            let backward = HoldMatcher.resolve(new: [hold], existing: rows, statementFingerprints: [], period: nil)
            #expect(backward.deferred == [hold.id] && backward.alreadyPosted.isEmpty)
        }
    }

    @Test("Совпадение слабого имени и суммы на карте оставляет платёж для сверки",
          arguments: ["", "123", "ATM 123"], [nil, 5411, 9999] as [Int?])
    func noOriginalAndNoMerchant(_ name: String, code: Int?) {
        var hold = transaction(-700, name, pending: true)
        hold.mcc = 5812
        var one = transaction(-700, name, days: 1)
        var two = transaction(-700, name, days: 2)
        one.mcc = code
        two.mcc = code
        let other = transaction(-700, "NOVA", days: 1)
        let forward = HoldMatcher.resolve(new: [one, other, two], existing: [hold], statementFingerprints: [], period: nil)
        #expect(forward.deferred == [one.id, two.id] && forward.replaced.isEmpty)
        let back = HoldMatcher.resolve(new: [hold], existing: [one, two, other], statementFingerprints: [], period: nil)
        #expect(back.deferred == [hold.id] && back.alreadyPosted.isEmpty)
    }

    @Test("Даже совместимая строка не доказывает соответствие при наличии второго кандидата",
          arguments: ["LUNA", "LU NA", "другой MCC"], [false, true])
    func competingWithCompatible(alternative: String, reverseRows: Bool) {
        let eur = Money(minorUnits: -1000, currency: .eur)
        var hold = transaction(-3510, "LUNA", pending: true, original: eur)
        hold.mcc = 5812
        hold.note = "Оставить на холде"
        let one = transaction(-3498, "LUNA", days: 1, original: eur)
        var two = transaction(-3488, alternative == "LU NA" ? alternative : "LUNA", days: 2, original: eur)
        if alternative == "другой MCC" { two.mcc = 5411 }
        let rows: [FinanceTransaction] = reverseRows ? [one, two] : [two, one]
        let independent = transaction(-3498, "LUNA", days: 1, original: Money(minorUnits: -1200, currency: .eur))
        for incomplete in [false, true] {
            let forward = HoldMatcher.resolve(new: rows + [independent], existing: [hold], statementFingerprints: [],
                                              period: nil, incomplete: incomplete)
            #expect(forward.deferred == [one.id, two.id] && forward.replaced.isEmpty)
            let backward = HoldMatcher.resolve(new: [hold], existing: rows + [independent], statementFingerprints: [],
                                               period: nil, incomplete: incomplete)
            #expect(backward.deferred == [hold.id] && backward.alreadyPosted.isEmpty)
        }
    }

    @Test("Неоднозначность сохраняется до последнего кандидата за пределами ближайшей даты")
    func unresolvedAlternatives() {
        let one = transaction(-700, "LUNA", pending: true, fingerprint: "ph:one")
        let near = transaction(-700, "LU NA", days: 1, fingerprint: "h:near")
        let later = transaction(-700, "LU NA", days: 2, fingerprint: "h:later")
        let direct = transaction(-700, "LUNA", fingerprint: "h:one")
        let unrelated = transaction(-700, "NOVA", days: 1)
        let all = [near, direct, later, unrelated]
        let partial = HoldMatcher.resolve(new: all, existing: [one], statementFingerprints: [], period: nil, incomplete: true)
        #expect(partial.replaced.isEmpty)
        #expect(partial.deferred == [near.id, direct.id, later.id])
        let complete = HoldMatcher.resolve(new: all, existing: [one], statementFingerprints: [], period: nil)
        #expect(complete.replaced == [direct.id: one] && complete.deferred.isEmpty)
        let two = transaction(-700, "LUNA", pending: true, fingerprint: "ph:two")
        let unresolved = HoldMatcher.resolve(new: [near, later], existing: [two, one], statementFingerprints: [], period: nil)
        #expect(unresolved.replaced.isEmpty && unresolved.deferred == [near.id, later.id])
    }
}
