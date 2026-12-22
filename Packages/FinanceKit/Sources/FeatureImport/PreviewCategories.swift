import Domain
import Foundation
import StatementImport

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

    /// У разового выбора и ответа «Всегда так» один признак для значка и
    /// VoiceOver. Само срабатывание правила на другой строке ответом не является.
    static func indicator(for transaction: FinanceTransaction) -> (symbol: String?, label: String) {
        if transaction.hasUserCategoryDecision {
            return ("lock.fill", String(localized: "Категория выбрана вручную"))
        }
        return (nil, String(localized: "Категория"))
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

    /// Одинаковый итоговый выбор даёт один и тот же контекст для соседних
    /// покупок при правке строки и при полном пересчёте превью.
    @discardableResult
    func apply(to plan: inout ImportPlan, at index: Int, categories: PreviewCategories) -> Bool {
        let row = plan.newTransactions[index]
        guard row.kind == kind, isAvailable(in: categories) else { return false }
        plan.newTransactions[index].categoryID = categoryID
        plan.newTransactions[index].categoryLocked = true
        if let originalHold {
            plan.newTransactions[index].retainDecisionContext(from: originalHold)
        }
        plan.snapshot.previewSelections[row.id] = categoryID
        return true
    }
}
