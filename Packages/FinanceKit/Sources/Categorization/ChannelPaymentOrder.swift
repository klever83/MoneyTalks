import Domain
import Foundation

extension QuickReview.ChannelGroup {
    /// Вариант показа внутри одного вопроса. Правила, отмеченные строки
    /// и порядок записи ответов от него не зависят.
    package enum PaymentOrder: CaseIterable, Hashable, Sendable {
        case newest
        case largest
        case frequent
    }

    /// Совпадение суммы помогает найти строки. Оно ничего не говорит о получателе.
    /// Ключи ограничены одним каналом, счётом, валютой и её точностью.
    private struct AmountKey: Hashable {
        let account: Account.ID
        let amount: Money
    }

    /// Явный выбор касается только показанного состава группы. Соседние строки
    /// и следующие выписки с той же суммой не получают отметок.
    package struct EqualPayments: Sendable {
        package let ids: Set<FinanceTransaction.ID>
        package let dates: ClosedRange<Date>

        /// В частично отмеченной группе доступны оба действия.
        package func setSelected(_ selected: Bool, in selection: inout Set<FinanceTransaction.ID>) {
            if selected { selection.formUnion(ids) } else { selection.subtract(ids) }
        }
    }

    /// Один плоский список сохраняет идентификаторы строк при смене порядка.
    /// Группа привязана к первой строке. Одиночные платежи остаются доступны.
    package struct PaymentList: Sendable {
        package fileprivate(set) var transactions: [FinanceTransaction]
        package fileprivate(set) var groups: [FinanceTransaction.ID: EqualPayments] = [:]
        package fileprivate(set) var firstSingle: FinanceTransaction.ID?
    }

    /// Возвращает все платежи канала, не пересчитывая их по курсу.
    package func payments(in order: PaymentOrder) -> [FinanceTransaction] {
        paymentList(in: order).transactions
    }

    /// Заголовки нужны только для повторов. Во всех режимах каждая строка показана один раз.
    package func paymentList(in order: PaymentOrder) -> PaymentList {
        switch order {
        case .newest:
            PaymentList(transactions: transactions)
        case .largest:
            PaymentList(transactions: transactions.sorted(by: Self.largerFirst))
        case .frequent:
            frequentFirst()
        }
    }

    /// Для равных сумм порядок определяют дата и идентификатор даже
    /// при выборе из нескольких каналов с разным порядком в исходном списке.
    static func largerFirst(_ left: FinanceTransaction, _ right: FinanceTransaction) -> Bool {
        let lhs = left.amount
        let rhs = right.amount
        if lhs.currency.code != rhs.currency.code {
            return lhs.currency.code < rhs.currency.code
        }
        if lhs.currency.minorUnitDigits != rhs.currency.minorUnitDigits {
            return lhs.currency.minorUnitDigits < rhs.currency.minorUnitDigits
        }
        if lhs != rhs { return lhs.minorUnits.magnitude > rhs.minorUnits.magnitude }
        if left.bookedAt != right.bookedAt { return left.bookedAt > right.bookedAt }
        return left.id.description < right.id.description
    }

    /// Сравниваем частоту, а при равенстве — позицию первой строки в исходном
    /// списке от новых к старым. Суммы в разных валютах между собой не сравниваем.
    private func frequentFirst() -> PaymentList {
        let grouped = Dictionary(grouping: transactions.indices) { index in
            AmountKey(account: transactions[index].accountID, amount: transactions[index].amount)
        }
        let repeated = grouped.values.filter { $0.count > 1 }.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0[0] < $1[0]
        }
        guard !repeated.isEmpty else { return PaymentList(transactions: transactions) }
        var result = PaymentList(transactions: [])
        result.transactions.reserveCapacity(transactions.count)
        for indices in repeated {
            let newest = transactions[indices[0]]
            let oldest = transactions[indices[indices.count - 1]]
            result.groups[newest.id] = EqualPayments(
                ids: Set(indices.lazy.map { transactions[$0].id }),
                dates: oldest.bookedAt...newest.bookedAt
            )
            result.transactions.append(contentsOf: indices.lazy.map { transactions[$0] })
        }
        for item in transactions {
            let key = AmountKey(account: item.accountID, amount: item.amount)
            guard grouped[key]?.count == 1 else { continue }
            if result.firstSingle == nil { result.firstSingle = item.id }
            result.transactions.append(item)
        }
        return result
    }
}
