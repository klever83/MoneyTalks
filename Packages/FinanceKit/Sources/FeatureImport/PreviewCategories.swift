import Domain

/// Список для меню строится один раз на превью. Имя уже назначенной категории
/// (например, у проведённого холда) показываем, даже если её скрыли.
struct PreviewCategories {
    typealias Item = (category: FinanceCategory, depth: Int)

    let all: [FinanceCategory]
    private let expenses: [Item]
    private let incomeAndRefunds: [Item]

    init(_ categories: [FinanceCategory]) {
        all = categories
        let visible = FinanceCategory.visible(categories)
        expenses = FinanceCategory.tree(visible.filter { $0.kind == .expense })
        // Поступление может быть возвратом покупки и уменьшать расходы по её категории.
        incomeAndRefunds = FinanceCategory.tree(visible.filter { $0.kind == .income }) + expenses
    }

    func category(for transaction: FinanceTransaction) -> FinanceCategory? {
        guard let id = transaction.categoryID else { return nil }
        return all.first { $0.id == id }
    }

    func options(for kind: FinanceTransaction.Kind) -> [Item] {
        switch kind {
        case .expense: expenses
        case .income: incomeAndRefunds
        case .transfer: []
        }
    }
}

/// Отсутствие правки и явный выбор «Без категории» — разные состояния.
struct PreviewCategoryEdit {
    let categoryID: FinanceCategory.ID?
    let originalHold: FinanceTransaction?

    @discardableResult
    func apply(to transaction: inout FinanceTransaction, categories: PreviewCategories) -> Bool {
        guard transaction.kind != .transfer else { return false }
        if let categoryID, !categories.options(for: transaction.kind).contains(where: { $0.category.id == categoryID }) {
            return false
        }
        transaction.categoryID = categoryID
        transaction.categoryLocked = true
        return true
    }
}
