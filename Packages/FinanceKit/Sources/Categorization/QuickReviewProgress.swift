import Domain

extension QuickReview {
    /// Доли и остаток списаний в одной валюте счёта. Суммы неотрицательны
    /// и сохраняют точность до минимальной единицы даже за пределами Int64.
    public struct CurrencyProgress: Equatable, Sendable, Identifiable {
        /// Число всех списаний, включая ещё не разобранные.
        public let count: Int
        /// Общая сумма в валюте счёта.
        public let amount: ReviewTotal
        /// Сколько списаний имеют категорию, в том числе назначенную вручную.
        public let categorizedCount: Int
        /// Сумма списаний с категорией.
        public let categorizedAmount: ReviewTotal
        /// Холды уже учтены в суммах, как в Обзоре.
        public let holdCount: Int
        /// Снятая вручную категория не возвращается в очередь, но и не считается назначенной.
        public let manuallyClearedCount: Int
        /// Сумма расходов, которые пользователь намеренно оставил без категории.
        public let manuallyClearedAmount: ReviewTotal

        /// В каждом снимке валюта счёта встречается ровно один раз.
        public var id: Currency { amount.currency }
        /// Полный остаток без категории, в том числе по решению пользователя.
        public var remainingCount: Int { count - categorizedCount }
        /// Не зависит от состава вопросов и временных пропусков.
        public var remainingAmount: ReviewTotal {
            ReviewTotal(minorUnits: amount.minorUnits - categorizedAmount.minorUnits, currency: id)
        }
        /// Сколько списаний ещё требует ответа в разделе «Без категории».
        public var needsReviewCount: Int { remainingCount - manuallyClearedCount }
        /// Ручное снятие категории уже является решением и не требует повторного разбора.
        public var needsReviewAmount: ReviewTotal {
            ReviewTotal(minorUnits: remainingAmount.minorUnits - manuallyClearedAmount.minorUnits, currency: id)
        }
        /// Проценты считаем только для непустых валют. В знаменателе всегда есть списание.
        public var countShare: Double { Double(categorizedCount) / Double(count) }
        /// Только доля для экрана использует Double. При ненулевом остатке даже
        /// потеря последнего разряда в отношении больших чисел не должна дать 100 %.
        public var amountShare: Double {
            guard categorizedAmount.minorUnits < amount.minorUnits else { return 1 }
            return min(Double(categorizedAmount.minorUnits) / Double(amount.minorUnits), Double(1).nextDown)
        }
    }

    /// Снимок для сравнения хранит признаки списаний и отдельное число возвратов
    /// без категории. Названия, реквизиты и курсы ему не нужны.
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

        /// Отдельный остаток возвратов, которым ещё нужна категория. В доли
        /// списаний они не входят, даже если у магазина нет других вопросов.
        public let pendingRefundCount: Int

        /// Подсказка о продолжении нужна и при полностью разобранных списаниях.
        public var needsReview: Bool {
            pendingRefundCount > 0 || byCurrency.contains { $0.needsReviewCount > 0 }
        }

        /// При обновлении экрана используем готовое сопоставление покупок и возвратов.
        package init(_ transactions: [FinanceTransaction], sides: MerchantSides) {
            pendingRefundCount = transactions.count { item in
                item.amount.minorUnits > 0 && item.transferPairID == nil
                    && UncategorizedReview.isPending(item) && sides.side(of: item) == .expense
            }
            var expenses: [FinanceTransaction.ID: Expense] = [:]
            for item in transactions where QuickReview.isExpense(item) {
                expenses[item.id] = Expense(
                    amount: item.amount, categorized: item.categoryID != nil,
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
                var total: Int128 = 0
                var categorized: Int128 = 0
                var count = 0
                var holds = 0
                var manuallyCleared = 0
                var clearedAmount: Int128 = 0
                for item in items {
                    // Сначала расширяем отрицательное списание и только потом меняем знак.
                    let units = -Int128(item.amount.minorUnits)
                    total += units
                    if item.categorized {
                        count += 1
                        categorized += units
                    }
                    if item.hold { holds += 1 }
                    if item.manuallyCleared {
                        manuallyCleared += 1
                        clearedAmount += units
                    }
                }
                return CurrencyProgress(
                    count: items.count, amount: ReviewTotal(minorUnits: total, currency: currency),
                    categorizedCount: count, categorizedAmount: ReviewTotal(minorUnits: categorized, currency: currency),
                    holdCount: holds, manuallyClearedCount: manuallyCleared,
                    manuallyClearedAmount: ReviewTotal(minorUnits: clearedAmount, currency: currency)
                )
            }.sorted { $0.id.code < $1.id.code }
        }
    }

    /// Охват по расходам за всю историю. Поступления не влияют на доли.
    /// Возвраты для отдельного счётчика распознаются так же, как при группировке.
    public static func progress(_ transactions: [FinanceTransaction]) -> Progress {
        Progress(transactions, sides: MerchantSides(transactions))
    }

    /// Один и тот же критерий для приоритета вопросов и статистики анкеты.
    static func isExpense(_ item: FinanceTransaction) -> Bool {
        item.deletedAt == nil && item.kind == .expense && item.transferPairID == nil && item.amount.isNegative
    }
}
