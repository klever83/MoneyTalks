import Domain
import Foundation
@testable import StatementImport
import Testing

extension TransferMatcherTests {
    /// Контроль для одной валюты, равной суммы, разных счетов с каждой стороны
    /// и всех дат в пределах окна. Каждый раз заново проверяем все пары.
    private func exhaustivePairs(
        _ outgoing: [FinanceTransaction], _ incoming: [FinanceTransaction]
    ) -> [TransferMatcher.Pair] {
        var pairs: [(out: Int, into: Int, distance: TimeInterval)] = []
        for (i, debit) in outgoing.enumerated() {
            for (j, credit) in incoming.enumerated() {
                let distance = abs(credit.bookedAt.timeIntervalSince(debit.bookedAt))
                pairs.append((i, j, distance))
            }
        }
        pairs.sort { $0.distance < $1.distance }
        var usedOut = Set<Int>()
        var usedIn = Set<Int>()
        var result: [TransferMatcher.Pair] = []
        for pair in pairs {
            guard !usedOut.contains(pair.out), !usedIn.contains(pair.into) else { continue }
            let conflict = pairs.contains { other in
                guard abs(pair.distance - other.distance) < 60,
                      !usedOut.contains(other.out), !usedIn.contains(other.into) else { return false }
                if pair.out == other.out {
                    return incoming[pair.into].accountID != incoming[other.into].accountID
                }
                if pair.into == other.into {
                    return outgoing[pair.out].accountID != outgoing[other.out].accountID
                }
                return false
            }
            if !conflict {
                usedOut.insert(pair.out)
                usedIn.insert(pair.into)
                result.append(.init(outgoing: outgoing[pair.out].id, incoming: incoming[pair.into].id))
            }
        }
        return result
    }

    @Test("В обоих направлениях и в разном порядке пары совпадают с исчерпывающим поиском")
    func allCompetitors() {
        let sources = [card, Account.ID(), Account.ID()]
        let targets = [deposit, Account.ID(), Account.ID()]
        let offsets = [0, 0, 1, 2, 59, 60, 61, 119, 120, 121, 179, 301]
        // Одни и те же сценарии на каждой машине. Время и номер счёта
        // меняются независимо, поэтому при равенстве дат возможны разные счета.
        var state: UInt32 = 197
        func next(_ count: Int) -> Int {
            state = state &* 1_664_525 &+ 1_013_904_223
            return Int(state >> 8) % count
        }
        func entries(_ accounts: [Account.ID], value: Int64) -> [FinanceTransaction] {
            let count = next(3) + 1
            return (0..<(next(6) + 2)).map { _ in
                var item = transaction(accounts[next(count)], value)
                item.bookedAt = start.addingTimeInterval(Double(offsets[next(offsets.count)]))
                return item
            }
        }
        for scenario in 0..<96 {
            let debits = entries(sources, value: -500)
            let credits = entries(targets, value: 500)
            for reverse in [false, true] {
                let left = reverse ? Array(debits.reversed()) : debits
                let right = reverse ? Array(credits.reversed()) : credits
                let expected = exhaustivePairs(left, right)
                let actual = TransferMatcher.pairs(in: left + right)
                #expect(actual == expected, "Набор \(scenario), обратный порядок \(reverse)")
            }
        }
    }

    @Test("Конкурента в конце длинной серии ищем одним проходом")
    func lateCompetitor() {
        let count = 500
        var options = TransferMatcher.Competition()
        options.indices = Array(0..<count)
        var visits = 0
        for index in options.indices {
            let competing = options.hasCompetitor(account: index < count - 1 ? card : deposit, distance: 0) { i in
                visits += 1
                return (0, i < count - 1 ? card : deposit, false)
            }
            #expect(competing)
        }
        // По одной проверке первого и второго счёта на вызов, плюс
        // один поиск второго счёта в хвосте серии из 500 операций.
        #expect(visits <= count * 3)
    }

    @Test("Во время длинного прохода можно отменить поиск до конца ряда")
    func interruptCompetition() {
        var options = TransferMatcher.Competition()
        options.indices = Array(0..<2_000)
        var visits = 0
        #expect(throws: CancellationError.self) {
            _ = try options.hasCompetitor(
                account: card, distance: 0, checkCancellation: { throw CancellationError() },
                option: { _ in
                    visits += 1
                    return (0, card, false)
                }
            )
        }
        #expect(visits > 0 && visits < 2_000)
    }
}
