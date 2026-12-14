import Domain
import Foundation

/// Приорбанк и Альфа могут оставить от возврата только название торговой точки.
/// Сравниваем полное описание в одной выписке, включая номер точки, а не ключ сети.
package struct MerchantSides {
    private struct Purchase: Hashable {
        let batch: UUID
        let account: Account.ID
        let currency: Currency
        let raw: String

        init?(_ item: FinanceTransaction, explicitRefund: Bool) {
            guard item.source == .imported, let batch = item.importBatchID, item.mcc == nil || explicitRefund,
                  item.deletedAt == nil, !item.isPending, item.kind != .transfer, item.transferPairID == nil,
                  !item.amount.isZero else { return nil }
            self.batch = batch
            account = item.accountID
            currency = item.amount.currency
            // Убираем разделители у пометки банка, сохраняя номера и знаки внутри названия.
            let name = explicitRefund
                ? item.merchantRaw.replacing(/(?i)\b(?:возврат(?:\s+(?:покупки|товара))?|refund)\b/, with: " ")
                : item.merchantRaw
            raw = name.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ":.,–—-")))
                .split(whereSeparator: \.isWhitespace).joined(separator: " ").uppercased()
        }
    }

    private var refunds: Set<FinanceTransaction.ID> = []
    private var uncertain: Set<FinanceTransaction.ID> = []

    package init(_ transactions: [FinanceTransaction]) {
        var purchases: [Purchase: [(date: Date, amount: UInt64)]] = [:]
        var credits: [Purchase: [(id: FinanceTransaction.ID, date: Date, amount: UInt64)]] = [:]
        var lastRefund: [Purchase: Date] = [:]
        for item in transactions {
            let explicit = !item.amount.isNegative && item.merchantSide == .expense
            guard let key = Purchase(item, explicitRefund: explicit) else { continue }
            let amount = item.amount.minorUnits.magnitude
            if explicit {
                lastRefund[key] = max(lastRefund[key] ?? .distantPast, item.bookedAt)
            } else if item.amount.isNegative {
                purchases[key, default: []].append((item.bookedAt, amount))
            } else if !key.raw.contains(/(?i)\b(?:зачисление|поступление|зарплата|salary|income)\b/) {
                credits[key, default: []].append((item.id, item.bookedAt, amount))
            }
        }

        for (key, incoming) in credits {
            guard let debits = purchases[key], let start = debits.map(\.date).min() else { continue }
            uncertain.formUnion(incoming.filter { $0.date > start }.map(\.id))
            for debit in debits {
                // Банк уже указал возврат. Без ссылки на исходную покупку
                // не используем предшествующие списания для новых предположений.
                if let confirmed = lastRefund[key], confirmed >= debit.date { continue }
                // Одно списание подтверждает максимум один возврат. Полное совпадение
                // сильнее частичного, при равных вариантах оставляем выбор человеку.
                let eligible = incoming.filter { $0.date > debit.date && $0.amount <= debit.amount }
                let exact = eligible.filter { $0.amount == debit.amount }
                let candidates = exact.isEmpty ? eligible : exact
                if candidates.count == 1, let match = candidates.first {
                    refunds.insert(match.id)
                }
            }
        }
        uncertain.subtract(refunds)
    }

    /// Спорное зачисление нельзя автоматически считать ни возвратом, ни доходом.
    package func side(of transaction: FinanceTransaction) -> FinanceCategory.Kind? {
        if transaction.amount.isNegative { return .expense }
        if uncertain.contains(transaction.id) { return nil }
        return refunds.contains(transaction.id) ? .expense : transaction.merchantSide
    }

    func groupID(for transaction: FinanceTransaction) -> UncategorizedReview.Group.ID? {
        guard let side = side(of: transaction), let key = AlwaysRule.merchantKey(for: transaction) else { return nil }
        return side == .expense ? .merchant(key) : .income(key)
    }
}
