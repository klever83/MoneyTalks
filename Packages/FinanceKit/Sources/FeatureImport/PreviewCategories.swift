import Domain
import Foundation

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
    let kind: FinanceTransaction.Kind
    let originalHold: FinanceTransaction?
    /// Привязка к счёту сохраняется и при временном исчезновении строки из превью.
    let accountID: Account.ID
    /// Назначение при снятой связи возвращается свободной строке после подбора.
    /// Пропуск повтора не превращает его в новый запрет на автоматическую пару.
    let isDeferred: Bool

    /// Скрытые и удалённые категории больше нельзя закрепить. Явное снятие категории
    /// сохраняет силу и при изменении справочника.
    func isAvailable(in categories: PreviewCategories) -> Bool {
        guard kind != .transfer else { return false }
        guard let categoryID else { return true }
        return categories.options(for: kind).contains { $0.category.id == categoryID }
    }

    /// Применяет правку сразу при выборе или после снятия ранее показанной связи.
    @discardableResult
    func apply(to transaction: inout FinanceTransaction, categories: PreviewCategories) -> Bool {
        guard transaction.kind == kind, isAvailable(in: categories) else { return false }
        transaction.categoryID = categoryID
        transaction.categoryLocked = true
        return true
    }
}
