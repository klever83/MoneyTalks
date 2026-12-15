import Domain
import Foundation
import StatementImport
import Testing

@Suite("Приорбанк: совпадения между выписками по дате проведения")
struct PostingMatchesTests {
    let account = Account(name: "Карта", kind: .card, currency: .byn)
    let batch = UUID()
    let day = Date(timeIntervalSince1970: 1_790_000_000)

    func row(_ amount: Int64 = -1250) -> FinanceTransaction {
        FinanceTransaction(
            accountID: account.id, bookedAt: day, postedAt: day,
            amount: Money(minorUnits: amount, currency: .byn), merchantRaw: "SHOP",
            source: .imported, importBatchID: batch
        )
    }

    @Test("Отмена во время просмотра истории прерывает сверку до выдачи групп")
    func interruptPostingMatches() {
        let saved = (0..<128).map { _ in row() }
        var checks = 0
        #expect(throws: CancellationError.self) {
            _ = try PostingMatches(
                incoming: [row()], saved: saved, accounts: [batch: account.id],
                target: account.id, statementFingerprints: []
            ) {
                checks += 1
                if checks == 16 { throw CancellationError() }
            }
        }
    }

    @Test("Суммы сравниваются по одной на каждую выписку с учётом знака, валюты и дня Минска")
    func datesAndAmounts() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = ExchangeRateKey.minsk
        let start = calendar.startOfDay(for: day)
        var incoming = row()
        incoming.bookedAt = start.addingTimeInterval(-5 * 86400)
        incoming.merchantRaw = "Покупка"
        incoming.postedAt = start.addingTimeInterval(23 * 3600)
        var tomorrow = row()
        tomorrow.postedAt = start.addingTimeInterval(86400)
        var foreign = row()
        foreign.amount.currency = Currency(code: "USD")
        var wallet = row()
        wallet.accountID = Account(name: "Кошелёк", kind: .cash, currency: .byn).id
        var pending = row()
        pending.isPending = true
        var deleted = row()
        deleted.deletedAt = day
        var legacy = row()
        legacy.postedAt = nil
        var manual = row()
        manual.source = .manual
        var unknown = row()
        unknown.importBatchID = UUID()
        let otherID = UUID()
        var other = row()
        other.importBatchID = otherID
        let targets = [batch: account.id, otherID: account.id]
        let skipped = [row(1250), row(-1251), tomorrow, foreign, wallet, pending, deleted, legacy, manual, unknown]
        #expect(PostingMatches.counts(incoming: [incoming], saved: skipped, accounts: targets).isEmpty)
        #expect(PostingMatches.counts(incoming: [pending, legacy, deleted, manual], saved: [row()], accounts: targets).isEmpty)
        let saved = skipped + [row(), row(), other]
        #expect(PostingMatches.counts(incoming: [incoming], saved: saved, accounts: targets) == [batch: 1, otherID: 1])
        #expect(PostingMatches.counts(incoming: [incoming, row(), row()], saved: saved, accounts: targets) == [batch: 2, otherID: 1])
    }
}
