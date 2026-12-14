import Domain

/// Раскладывает по категориям уже сохранённые операции без категории.
///
/// Встроенные правила обновляются вместе с приложением, а импорт категоризирует только новые
/// операции. Без этого прошлые выписки так и остались бы «Без категории». Операции, у которых
/// пользователь сам выбрал или убрал категорию (`categoryLocked`), и переводы не трогаются.
public enum CategoryBackfill {
    /// Переводы на свой счёт, которые банк так и назвал (`OwnTransfers`), становятся переводом.
    /// - Returns: сколько операций получили категорию или стали переводом.
    @discardableResult
    public static func run(
        transactions: any TransactionRepository,
        categorizer: any TransactionCategorizer
    ) async throws -> Int {
        let all = try await transactions.transactions(TransactionQuery())
        let pending = all.filter(RuleBasedTransactionCategorizer.needsCategory)
        guard !pending.isEmpty else { return 0 }
        // Переводы на свой счёт без второй стороны: не расход, категория им не нужна.
        let own = pending.filter(OwnTransfers.shouldMark)
        let marked = try await transactions.markTransfers(own.map(\.id))
        let ownIDs = Set(own.map(\.id))
        // Покупки с уже назначенной категорией нужны для распознавания возвратов.
        // В запись допускаем только строки, ожидавшие выбора в исходном снимке.
        let targets = Set(pending.map(\.id)).subtracting(ownIDs)
        guard !targets.isEmpty else { return marked }
        let result = try await categorizer.categorize(all.filter { !ownIDs.contains($0.id) })
        var categories: [FinanceTransaction.ID: FinanceCategory.ID] = [:]
        for transaction in result where targets.contains(transaction.id) {
            categories[transaction.id] = transaction.categoryID
        }
        // Только категория и только у тех, кто её всё ещё ждёт: раскладка идёт при запуске,
        // и пользователь может в это время править операции.
        return try await marked + transactions.fillCategories(categories)
    }
}
