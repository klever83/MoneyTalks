import Domain
import Foundation
import StatementImport
import Testing

extension ImportPlannerTests {
    private func holdPlan(_ input: ParsedStatement, on account: Account, saved: [FinanceTransaction]) -> ImportPlan {
        ImportPlanner.plan(
            statement: input, bank: bank, account: account, isNewAccount: false,
            existingFingerprints: Set(saved.compactMap(\.fingerprint)), existingAccounts: [account],
            earliestTransactionDate: saved.map(\.bookedAt).min(), recentTransactions: saved,
            accountTransactions: saved, walletName: "Наличные"
        )
    }

    @Test("Превью сообщает только о холдах, которые будут добавлены",
          arguments: [false, true])
    func plannedHoldWarning(addCafe: Bool) {
        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let hint = AccountHint(currency: .byn)
        let posted = ParsedStatement(accountHint: hint, rows: [row(-500, "SHOP", hours: 11)])
        let saved = holdPlan(posted, on: account, saved: []).newTransactions
        var rows = [row(-500, "SHOP", hours: 10), row(-500, "SHOP", hours: 12)]
        let cafe = row(-400, "CAFE", hours: 14)
        if addCafe { rows.append(cafe) }
        for index in rows.indices { rows[index].isPending = true }
        let info = ParseWarning(
            reason: .pendingTransactions(count: rows.count, earliest: rows[0].bookedAt), isInformational: true
        )
        let input = ParsedStatement(accountHint: hint, rows: rows, warnings: [info])
        let plan = holdPlan(input, on: account, saved: saved)
        #expect(plan.newHoldCount == (addCafe ? 1 : 0))
        #expect(plan.statement.warnings.filter(\.isInformational) == [info])
        #expect(plan.previewWarnings.contains(ParseWarning(reason: .ambiguousHolds(count: 2))))
        let expected = ParseWarning(reason: .pendingTransactions(count: 1, earliest: cafe.bookedAt),
                                    isInformational: true)
        #expect(plan.previewWarnings.filter(\.isInformational) == (addCafe ? [expected] : []))
    }

    @Test("При повторе старой выписки номер проведённого холда остаётся занятым",
          arguments: ["MOBILE BANK", "777", "SHOP"])
    func olderRepeatedHolds(name: String) {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let hint = AccountHint(currency: .byn)
        var item = row(-500, name, hours: 10, mcc: 5411)
        item.pageDetail = name
        let posted = holdPlan(ParsedStatement(accountHint: hint, rows: [item]), on: card, saved: []).newTransactions
        item.isPending = true
        let older = ParsedStatement(accountHint: hint, rows: [item, item])
        let first = holdPlan(older, on: card, saved: posted)
        #expect(first.newHoldCount == 1)
        let saved = posted + first.newTransactions
        let second = holdPlan(older, on: card, saved: saved)
        #expect(second.duplicates == 2 && !second.hasChanges)
        let active = saved + second.transactionsToSave
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(balance == -1_000)
    }

    @Test("Проведение холда при разных MCC в одну секунду не зависит от порядка строк",
          arguments: [false, true], [false, true])
    func repeatedShopWithDifferentCodes(reverse: Bool, olderFirst: Bool) throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let hint = AccountHint(currency: .byn)
        var a = row(-500, "SHOP", hours: 10, mcc: 5411)
        a.pageDetail = a.description
        var b = a
        b.mcc = 5812
        var later = a
        later.bookedAt = start.addingTimeInterval(11 * 3_600)
        var pending = a
        pending.isPending = true
        let holds = ParsedStatement(accountHint: hint, rows: [pending])
        let posted = ParsedStatement(accountHint: hint, rows: reverse ? [b, a, later] : [a, b, later])
        let saved = holdPlan(olderFirst ? holds : posted, on: card, saved: []).newTransactions
        let result = holdPlan(olderFirst ? posted : holds, on: card, saved: saved)
        let active = saved.filter { !result.supersededHolds.contains($0.id) } + result.transactionsToSave
        #expect(active.count == 3 && active.allSatisfy { !$0.isPending })
        #expect(result.statement.warnings.isEmpty)
        #expect(holdPlan(posted, on: card, saved: active).duplicates == 3)
    }

    @Test("Порядок проведений не меняет число покупок с пропуском MCC и одинаковыми повторами",
          arguments: [false, true])
    func repeatedShopWithMissingOrRepeatedCode(missing: Bool) {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let hint = AccountHint(currency: .byn)
        var pending = row(-500, "SHOP", hours: 10, mcc: 5411)
        pending.pageDetail = pending.description
        pending.isPending = true
        let saved = holdPlan(ParsedStatement(accountHint: hint, rows: [pending]), on: card, saved: []).newTransactions
        var a = pending
        a.isPending = false
        var b = a
        b.mcc = 5812
        var last = a
        if missing {
            a.mcc = nil
            last.bookedAt = start.addingTimeInterval(11 * 3_600)
        }
        let orders = [[a, b, last], [b, a, last], [last, a, b], [b, last, a]]
        for order in orders {
            let input = ParsedStatement(accountHint: hint, rows: order)
            let result = holdPlan(input, on: card, saved: saved)
            #expect(result.supersededHolds == saved.map(\.id))
            #expect(result.newTransactions.count == 3)
            let replay = holdPlan(input, on: card, saved: result.newTransactions)
            #expect(replay.duplicates == 3 && !replay.hasChanges)
        }
    }

    @Test("Полная выписка не добавляет третье списание при двух подходящих холдах",
          arguments: [11.0, 13.0], [false, true])
    func competingHoldsInFullStatement(hour: Double, reverse: Bool) {
        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let holds = [10.0, 12.0].map { hour in
            var pending = row(-500, "SHOP", hours: hour)
            pending.isPending = true
            return FinanceTransaction(
                accountID: account.id, bookedAt: pending.bookedAt, amount: pending.amount,
                merchantRaw: pending.description, source: .imported,
                fingerprint: ImportDeduplicator.fingerprint(for: pending, accountID: account.id, occurrence: 0),
                isPending: true
            )
        }
        let input = ParsedStatement(accountHint: AccountHint(currency: .byn),
                                    period: DateInterval(start: start, duration: 86_400),
                                    rows: [row(-500, "SHOP", hours: hour)])
        let plan = holdPlan(input, on: account, saved: reverse ? holds.reversed() : holds)
        let active = holds.filter { !plan.supersededHolds.contains($0.id) } + plan.transactionsToSave
        let balance = active.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(balance == -1_000)
        #expect(plan.transactionsToSave.count == 0)
        #expect(plan.supersededHolds.isEmpty && plan.duplicates == 0)
        #expect(plan.snapshot.supersededHolds.isEmpty)
        #expect(plan.statement.warnings == [ParseWarning(reason: .ambiguousHolds(count: 1))])
        #expect(!plan.hasChanges)
    }

    @Test("Спорные снятия не создают кошелёк, после записи отдельной покупки спор сохраняется",
          arguments: [false, true])
    func competingPostingsOnRepeat(reverse: Bool) throws {
        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let hint = AccountHint(currency: .byn)
        var pending = row(-500, "ATM SHOP", mcc: 6011)
        pending.isPending = true
        let first = holdPlan(ParsedStatement(accountHint: hint, rows: [pending]), on: account, saved: [])
        var hold = try #require(first.newTransactions.first)
        hold.note = "Только этот холд"
        hold.categoryLocked = true
        hold.categoryID = FinanceCategory.ID()
        hold.transferDeclined = true
        let rows = [row(-500, "ATM SHOP", hours: 24), row(-300, "CAFE"), row(-500, "ATM SHOP", hours: 48)]
        let input = ParsedStatement(accountHint: hint, period: DateInterval(start: start, duration: 40 * 86_400),
                                    openingBalance: Money(minorUnits: 2_000, currency: .byn),
                                    rows: reverse ? rows.reversed() : rows)
        let plan = holdPlan(input, on: account, saved: [hold])
        #expect(plan.newTransactions.map(\.merchantRaw) == ["CAFE"])
        #expect(plan.duplicates == 0)
        let purchase = try #require(plan.newTransactions.first)
        #expect(purchase.note.isEmpty && !purchase.categoryLocked && !purchase.transferDeclined)
        let repeated = holdPlan(input, on: account, saved: [hold, purchase])
        #expect(repeated.duplicates == 1 && !repeated.hasChanges)
        for result in [plan, repeated] {
            #expect(result.statement.warnings == [ParseWarning(reason: .ambiguousHolds(count: 2))])
            #expect(result.supersededHolds.isEmpty && result.snapshot.supersededHolds.isEmpty)
            #expect(result.walletTransactions.isEmpty && result.newWallets.isEmpty && result.links.isEmpty)
            #expect(!result.updatesOpeningBalance && result.proposedOpeningBalance == nil)
        }
    }
}

extension HoldMatcherTests {
    @Test("Срок отмены не разрешает спор. В неполной выписке защищён и посторонний холд",
          arguments: [false, true])
    func competingHoldsAtExpiry(incomplete: Bool) {
        let a = transaction(-500, "SHOP", pending: true)
        let b = transaction(-500, "SHOP", days: 1, pending: true)
        let other = transaction(-500, "CAFE", pending: true)
        let payment = transaction(-500, "SHOP", days: 2)
        let result = HoldMatcher.resolve(
            new: [payment], existing: [a, other, b], statementFingerprints: [],
            period: DateInterval(start: start, duration: 40 * day), incomplete: incomplete
        )
        #expect(result.deferred == [payment.id] && result.replaced.isEmpty)
        #expect(result.cancelled == (incomplete ? [] : [other]))
    }

    @Test("При обратном импорте спорные холды не добавляются поверх уже проведённых покупок",
          arguments: [false, true])
    func competingHoldsInOlderStatement(reverse: Bool) {
        let a = transaction(-500, "SHOP", pending: true)
        let b = transaction(-500, "SHOP", days: 1, pending: true)
        let one = transaction(-500, "SHOP", days: 2)
        let two = transaction(-500, "SHOP", days: 3)
        let independent = transaction(-500, "CAFE", pending: true)
        let manyHolds = HoldMatcher.resolve(
            new: reverse ? [b, independent, a] : [a, independent, b], existing: [one],
            statementFingerprints: [], period: nil
        )
        #expect(manyHolds.deferred == [a.id, b.id] && manyHolds.alreadyPosted.isEmpty)
        let manyPostings = HoldMatcher.resolve(
            new: [a, independent], existing: reverse ? [two, one] : [one, two],
            statementFingerprints: [], period: nil
        )
        #expect(manyPostings.deferred == [a.id] && manyPostings.alreadyPosted.isEmpty)
    }

    @Test("Точный отпечаток освобождает соседнюю покупку и сохраняет пару в обоих порядках импорта",
          arguments: [false, true])
    func exactBeforeCompetition(reverse: Bool) {
        let hold = transaction(-500, "SHOP", pending: true, fingerprint: "ph:one")
        let exact = transaction(-500, "SHOP", fingerprint: "h:one")
        let neighbor = transaction(-500, "SHOP", days: 1, fingerprint: "h:two")
        let rows = reverse ? [neighbor, exact] : [exact, neighbor]
        let forward = HoldMatcher.resolve(new: rows, existing: [hold], statementFingerprints: [], period: nil)
        #expect(forward.replaced == [exact.id: hold] && forward.deferred.isEmpty)
        let older = HoldMatcher.resolve(new: [hold], existing: rows, statementFingerprints: [], period: nil)
        #expect(older.alreadyPosted == [hold.id] && older.deferred.isEmpty)
        let partial = HoldMatcher.resolve(
            new: rows, existing: [hold], statementFingerprints: [], period: nil, incomplete: true
        )
        #expect(partial.replaced.isEmpty && partial.deferred == [exact.id, neighbor.id])
    }
}
