import Domain

extension QuickReview.ChannelGroup {
    /// Вариант показа внутри одного вопроса. Правила, отмеченные строки
    /// и порядок записи ответов от него не зависят.
    package enum PaymentOrder: Hashable, Sendable {
        case newest
        case largest
    }

    /// Возвращает все платежи канала, не пересчитывая их по курсу.
    ///
    /// У разных валют и точностей свои группы. При равной сумме стабильная
    /// сортировка сохраняет исходный порядок по дате и идентификатору.
    package func payments(in order: PaymentOrder) -> [FinanceTransaction] {
        guard order == .largest else { return transactions }
        return transactions.sorted { left, right in
            let lhs = left.amount
            let rhs = right.amount
            if lhs.currency.code != rhs.currency.code {
                return lhs.currency.code < rhs.currency.code
            }
            if lhs.currency.minorUnitDigits != rhs.currency.minorUnitDigits {
                return lhs.currency.minorUnitDigits < rhs.currency.minorUnitDigits
            }
            return lhs.minorUnits.magnitude > rhs.minorUnits.magnitude
        }
    }
}
