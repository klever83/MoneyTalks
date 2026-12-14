import Domain
import Foundation

/// Приорбанк и Альфа могут оставить от возврата только название торговой точки.
/// Ищем исходное списание в той же выписке по полному описанию, а не по общему ключу сети.
package struct MerchantSides {
    private struct Purchase: Hashable {
        let batch: UUID
        let account: Account.ID
        let currency: Currency
        let raw: String

        init?(_ item: FinanceTransaction) {
            guard item.source == .imported, let batch = item.importBatchID, item.mcc == nil else { return nil }
            self.batch = batch
            account = item.accountID
            currency = item.amount.currency
            raw = item.merchantRaw
        }
    }

    private var purchases: [Purchase: [(date: Date, amount: UInt64)]] = [:]

    package init(_ transactions: [FinanceTransaction]) {
        for item in transactions where item.amount.isNegative && item.deletedAt == nil && item.kind != .transfer {
            guard !item.isPending, let key = Purchase(item) else { continue }
            purchases[key, default: []].append((item.bookedAt, item.amount.minorUnits.magnitude))
        }
    }

    package func side(of transaction: FinanceTransaction) -> FinanceCategory.Kind {
        let side = transaction.merchantSide
        guard side == .income, !transaction.amount.isZero, let key = Purchase(transaction),
              let debits = purchases[key],
              !key.raw.contains(/(?i)\b(?:зачисление|поступление|зарплата|salary|income)\b/),
              debits.contains(where: { $0.date < transaction.bookedAt && $0.amount >= transaction.amount.minorUnits.magnitude })
        else { return side }
        return .expense
    }

    func groupID(for transaction: FinanceTransaction) -> UncategorizedReview.Group.ID? {
        guard let key = AlwaysRule.merchantKey(for: transaction) else { return nil }
        return side(of: transaction) == .expense ? .merchant(key) : .income(key)
    }
}
