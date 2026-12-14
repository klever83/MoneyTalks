import Domain

extension QuickReview {
    /// Доли и остаток списаний в одной валюте счёта. Денежные суммы положительны.
    public struct CurrencyProgress: Equatable, Sendable, Identifiable {
        /// Число и сумма всех списаний, включая ещё не разобранные.
        public let count: Int
        /// Общая сумма в валюте счёта.
        public let amount: Money
        /// Сколько списаний имеют категорию, в том числе назначенную вручную.
        public let categorizedCount: Int
        /// Сумма списаний с категорией.
        public let categorizedAmount: Money
        /// Холды уже учтены в суммах, как в Обзоре.
        public let holdCount: Int
        /// Снятая вручную категория не возвращается в очередь, но и не считается назначенной.
        public let manuallyClearedCount: Int

        /// Сумма расходов, которые пользователь намеренно оставил без категории.
        public let manuallyClearedAmount: Money

        /// В каждом снимке валюта счёта встречается ровно один раз.
        public var id: Currency { amount.currency }
        /// Полный остаток без категории, в том числе по решению пользователя.
        public var remainingCount: Int { count - categorizedCount }
        /// Не зависит от состава вопросов и временных пропусков.
        public var remainingAmount: Money {
            Money(minorUnits: amount.minorUnits - categorizedAmount.minorUnits, currency: id)
        }
        /// Сколько списаний ещё требует ответа в разделе «Без категории».
        public var needsReviewCount: Int { remainingCount - manuallyClearedCount }
        /// Ручное снятие категории уже является решением и не требует повторного разбора.
        public var needsReviewAmount: Money {
            Money(minorUnits: remainingAmount.minorUnits - manuallyClearedAmount.minorUnits, currency: id)
        }
        /// Проценты считаем только для непустых валют. В знаменателе всегда есть списание.
        public var countShare: Double { Double(categorizedCount) / Double(count) }
        /// В долю преобразуется отношение сумм, сами суммы хранятся в минимальных единицах.
        public var amountShare: Double { Double(categorizedAmount.minorUnits) / Double(amount.minorUnits) }
    }

    /// Снимок для сравнения хранит только признаки расхода. Названия, реквизиты и курсы ему не нужны.
    public struct Progress: Equatable, Sendable {
        private struct Expense: Equatable, Sendable {
            let amount: Money
            let categorized: Bool
            let hold: Bool
            let manuallyCleared: Bool
        }

        private let expenses: [FinanceTransaction.ID: Expense]
        /// По одной строке на валюту, включая валюты без неразобранных списаний.
        public let byCurrency: [CurrencyProgress]

        fileprivate init(_ transactions: [FinanceTransaction]) {
            var expenses: [FinanceTransaction.ID: Expense] = [:]
            for item in transactions where QuickReview.isExpense(item) {
                expenses[item.id] = Expense(
                    amount: item.amount.absolute, categorized: item.categoryID != nil,
                    hold: item.isPending, manuallyCleared: item.categoryLocked && item.categoryID == nil
                )
            }
            self.expenses = expenses
            byCurrency = Self.summarize(expenses.values)
        }

        /// Возвращает начало сессии на том же наборе списаний, что сейчас. Превратившиеся
        /// в переводы и удалённые строки исключены с обеих сторон. Если появились новые
        /// расходы или изменилась сумма, для этой валюты показываем только текущий итог.
        public func baseline(from start: Progress) -> [Currency: CurrencyProgress] {
            var original: [Expense] = []
            var changed: Set<Currency> = []
            for (id, current) in expenses {
                guard let previous = start.expenses[id], previous.amount == current.amount else {
                    changed.insert(current.amount.currency)
                    continue
                }
                original.append(previous)
            }
            let comparable = Self.summarize(original).filter { !changed.contains($0.id) }
            return Dictionary(uniqueKeysWithValues: comparable.map { ($0.id, $0) })
        }

        private static func summarize(_ expenses: some Sequence<Expense>) -> [CurrencyProgress] {
            Dictionary(grouping: expenses, by: \.amount.currency).map { currency, items in
                var total = Money.zero(currency)
                var categorized = Money.zero(currency)
                var count = 0
                var holds = 0
                var manuallyCleared = 0
                var clearedAmount = Money.zero(currency)
                for item in items {
                    total.minorUnits += item.amount.minorUnits
                    if item.categorized {
                        count += 1
                        categorized.minorUnits += item.amount.minorUnits
                    }
                    if item.hold { holds += 1 }
                    if item.manuallyCleared {
                        manuallyCleared += 1
                        clearedAmount.minorUnits += item.amount.minorUnits
                    }
                }
                return CurrencyProgress(
                    count: items.count, amount: total,
                    categorizedCount: count, categorizedAmount: categorized,
                    holdCount: holds, manuallyClearedCount: manuallyCleared, manuallyClearedAmount: clearedAmount
                )
            }.sorted { $0.id.code < $1.id.code }
        }
    }

    /// Охват по расходам за всю историю. Поступления, включая возвраты, не влияют на доли.
    public static func progress(_ transactions: [FinanceTransaction]) -> Progress {
        Progress(transactions)
    }

    /// Один и тот же критерий для приоритета вопросов и статистики анкеты.
    static func isExpense(_ item: FinanceTransaction) -> Bool {
        item.deletedAt == nil && item.kind == .expense && item.transferPairID == nil && item.amount.isNegative
    }
}
