import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    @Test("Повтор исходного файла после отмены банком или удаления проведения", arguments: [false, true])
    func archivedHoldAfterReplay(userDeletion: Bool) async throws {
        let bank = BankInfo(id: "by.bnb", name: "БНБ-Банк", country: "BY")
        func shop(_ mcc: Int, pending: Bool = false) -> ParsedRow {
            var row = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: -500, currency: .byn),
                                description: "SHOP", mcc: mcc, isPending: pending)
            row.pageDetail = row.description
            row.pageOptionalPrefix = "Безналичная оплата"
            return row
        }
        let payment = shop(5411)
        let hold = shop(5812, pending: true)
        let old = FakeParser(bank: bank, rows: [payment, hold],
                             period: DateInterval(start: Self.day, duration: 86400))
        let file1 = try file("old.csv", "Учебная выписка 1")
        let first = makeModel(old)
        await first.open(file1)
        await first.confirm()
        try #require(first.phase == .done(imported: 2))

        let rows = userDeletion ? [payment, shop(5812)] : [payment]
        let later = makeModel(FakeParser(bank: bank, rows: rows,
                                         period: DateInterval(start: Self.day, duration: 31 * 86400)))
        let observer = Task { await later.observeAccounts() }
        defer { observer.cancel() }
        try await waitUntil { later.accounts.count == 1 }
        await later.open(try file("later.csv", "Учебная выписка 2"))
        let cleared = try #require(later.plan)
        try #require(cleared.supersededHolds.count == 1)
        await later.confirm()
        try #require(later.phase == .done(imported: userDeletion ? 1 : 0))
        if userDeletion {
            let item = try #require(cleared.newTransactions.first { $0.mcc == 5812 })
            try await transactions.delete(item.id)
        }
        let before = try await transactions.transactions(TransactionQuery())
        try #require(before.compactMap(\.mcc) == [5411])
        let repeated = makeModel(old)
        let again = Task { await repeated.observeAccounts() }
        defer { again.cancel() }
        try await waitUntil { repeated.accounts.count == 1 }
        await repeated.open(file1)
        let plan = try #require(repeated.plan)
        let duplicate = plan.newTransactions.compactMap(\.mcc)
        let allowed = repeated.canConfirm
        if allowed { await repeated.confirm() }
        let after = try await transactions.transactions(TransactionQuery())
        let balance = after.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(!allowed)
        #expect(duplicate.isEmpty)
        #expect(balance == -500)
    }

    @Test("Удалённая блокировка и две соседние покупки", arguments: [false, true])
    func shiftedDeletion(reverse: Bool) async throws {
        let bank = BankInfo(id: "by.bnb", name: "БНБ-Банк", country: "BY")
        func shop(_ mcc: Int, pending: Bool = false) -> ParsedRow {
            var row = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: -500, currency: .byn),
                                description: "SHOP", mcc: mcc, isPending: pending)
            row.pageDetail = row.description
            row.pageOptionalPrefix = "Безналичная оплата"
            return row
        }
        let a = shop(5411, pending: true)
        let b = shop(5812, pending: true)
        let paid = [shop(5411), shop(5999)]
        let period = DateInterval(start: Self.day, duration: 86400)
        let first = makeModel(FakeParser(bank: bank, rows: reverse ? [b, a] : [a, b], period: period))
        await first.open(try file("initial.csv", "Учебная выписка 1"))
        await first.confirm()
        try #require(first.phase == .done(imported: 2))
        let initial = try await transactions.transactions(TransactionQuery())
        let deleted = try #require(initial.first { $0.mcc == 5812 })
        try await transactions.delete(deleted.id)

        let later = makeModel(FakeParser(bank: bank, rows: paid, period: period))
        let observer = Task { await later.observeAccounts() }
        defer { observer.cancel() }
        try await waitUntil { later.accounts.count == 1 }
        await later.open(try file("later.csv", "Учебная выписка 2"))
        let cleared = try #require(later.plan)
        try #require(cleared.supersededHolds.count == 1)
        await later.confirm()
        try #require(later.phase == .done(imported: 2))
        let before = try await transactions.transactions(TransactionQuery())
        try #require(before.compactMap(\.mcc).sorted() == [5411, 5999])

        let repeated = makeModel(FakeParser(bank: bank, rows: paid + [b], period: period))
        let again = Task { await repeated.observeAccounts() }
        defer { again.cancel() }
        try await waitUntil { repeated.accounts.count == 1 }
        await repeated.open(try file("third.csv", "Учебная выписка 3"))
        let plan = try #require(repeated.plan)
        let duplicate = plan.newTransactions.compactMap(\.mcc)
        let allowed = repeated.canConfirm
        if allowed { await repeated.confirm() }
        let after = try await transactions.transactions(TransactionQuery())
        let balance = after.reduce(Int64.zero) { $0 + $1.amount.minorUnits }
        #expect(!allowed)
        #expect(duplicate.isEmpty)
        #expect(balance == -1000)
    }
}
