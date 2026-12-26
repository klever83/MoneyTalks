import BankParsersBY
import Domain
import Foundation
import StatementImport
import Testing

/// При повторе PDF банк может заодно изменить курс, статус, состав строк
/// и пробелы. Проверяем каждое подмножество холдов отдельно от порядка печати.
@Suite("Полный повтор после серии переносов")
struct ReflowCombinationTests {
    private let date = Date(timeIntervalSince1970: 1_790_000_000)
    private let bank = BankParsersBY.bnb

    private enum Change: CaseIterable {
        case none, noCode, noOriginal, noDetails, splitName, added, splitAndAdded, splitShop, joined
    }

    /// Пропущенный пробел на самом стыке даёт повод для предупреждения.
    /// При отсутствии подтверждения нельзя считать всю сумму новым расходом.
    private func updated(_ source: [ParsedRow], change: Change) -> [ParsedRow] {
        var rows = source
        for index in rows.indices {
            if change == .noCode || change == .noDetails { rows[index].mcc = nil }
            if change == .noOriginal || change == .noDetails { rows[index].originalAmount = nil }
            let name = rows[index].description
            switch change {
            case .splitName, .splitAndAdded:
                rows[index].description = name.replacingOccurrences(of: "NAME", with: "NA ME")
            case .splitShop:
                rows[index].description = name.replacingOccurrences(of: "SHOP", with: "SH OP")
            case .joined:
                rows[index].description = name.replacingOccurrences(of: " NAME", with: "NAME")
            default:
                break
            }
            rows[index].pageDetail = rows[index].description
        }
        if change == .added || change == .splitAndAdded {
            var extra = ParsedRow(bookedAt: date.addingTimeInterval(380),
                                  amount: Money(minorUnits: -111, currency: .byn), description: "ADDED")
            extra.pageDetail = extra.description
            rows.insert(extra, at: 1)
        }
        return rows
    }

    private func replay(_ rows: [ParsedRow], on account: Account, history: [FinanceTransaction]) -> ImportPlan {
        let file = ParsedStatement(accountHint: AccountHint(maskedNumber: "1234", currency: .byn), rows: rows)
        return ImportPlanner.plan(
            statement: file, bank: bank, account: account, isNewAccount: history.isEmpty,
            existingFingerprints: Set(history.compactMap(\.fingerprint)), existingAccounts: [account],
            earliestTransactionDate: history.map(\.bookedAt).min(), recentTransactions: [],
            accountTransactions: history, walletName: "Наличные"
        )
    }

    private func check(lines: Int, mask: Int, foreign: Bool, delay: TimeInterval, reverse: Bool) throws {
        var modern: [ParsedRow] = []
        var old: [ParsedRow] = []
        for index in 0..<lines {
            let time = date.addingTimeInterval(Double(index * 600))
            let hold = mask & (1 << index) != 0
            let total = -Int64(500 + index * 19)
            let original = foreign ? Money(minorUnits: -Int64(96 + index), currency: .eur) : nil
            let name = "SHOP\(index) NAME\(index)"
            var source = ParsedRow(bookedAt: time, amount: Money(minorUnits: total, currency: .byn),
                                   originalAmount: original, description: name, mcc: 5411)
            source.pageDetail = name
            var prior = source
            let prefix = index == 0 ? "" : "NAME\(index - 1) "
            let suffix = index == lines - 1 ? " NAME\(index)" : ""
            prior.description = prefix + "SHOP\(index)" + suffix
            prior.isPending = hold
            old.append(prior)
            if hold {
                source.bookedAt.addTimeInterval(delay)
                if foreign { source.amount = Money(minorUnits: total + 2, currency: .byn) }
            }
            modern.append(source)
        }
        let account = Account(name: "Тест", kind: .card, currency: .byn)
        var history = replay(old, on: account, history: []).newTransactions
        if reverse { modern.reverse() }
        let first = replay(modern, on: account, history: history)
        let holds = history.filter(\.isPending)
        try #require(first.newTransactions.count == holds.count && first.duplicates == lines - holds.count)
        try #require(Set(first.supersededHolds) == Set(holds.map(\.id)))
        // То же состояние истории после сохранения партии, включая архивные
        // строки. Фактическая запись и откат проверяются в ReflowMatrixTests.
        for index in history.indices where history[index].isPending {
            history[index].deletedAt = date
            history[index].supersededByBatchID = first.batchID
        }
        history += first.newTransactions
        for change in Change.allCases {
            let current = updated(modern, change: change)
            let repeated = replay(current, on: account, history: history)
            let added = change == .added || change == .splitAndAdded
            let expected = added ? ["ADDED"] : []
            let info = "Холды \(mask), валюта \(foreign), задержка \(delay), обратный порядок \(reverse), правка \(change)"
            #expect(repeated.newTransactions.map(\.merchantRaw) == expected, "\(info)")
            #expect(repeated.supersededHolds.isEmpty, "\(info)")
            if repeated.duplicates != lines {
                let pending = lines - repeated.duplicates
                let warned = repeated.statement.warnings.contains {
                    $0.reason == .deferredTransactions(count: pending) && !$0.isInformational
                }
                #expect(pending > 0 && warned, "\(info)")
            }
        }
    }

    @Test("Сохраняются только новые покупки, а неразрешённые совпадения видны", arguments: [2, 3, 4])
    func previousLayoutCombined(lines: Int) throws {
        for mask in 0..<(1 << lines) {
            for foreign in [false, true] {
                for delay in [0.0, 60.0] {
                    for reverse in [false, true] {
                        try check(lines: lines, mask: mask, foreign: foreign, delay: delay, reverse: reverse)
                    }
                }
            }
        }
    }
}
