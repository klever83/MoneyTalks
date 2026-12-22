import Categorization
import DesignSystem
import Domain
import SwiftUI

/// Состояние одной открытой формы. Успешная запись остаётся заблокированной
/// до закрытия, в том числе во время предложения «Всегда так».
struct TransactionSaveState {
    private(set) var isSaving = false
    var errorMessage: String?

    /// Вызывается синхронно в кнопке до создания задачи, пока SwiftUI ещё может принять второе нажатие.
    mutating func begin() -> Bool {
        guard !isSaving, errorMessage == nil else { return false }
        isSaving = true
        return true
    }

    /// Разрешает повтор только при отказе записи. Недоступную категорию пользователь
    /// снимает или заменяет сам. Ошибки правила после записи сюда не попадают.
    mutating func fail(_ error: any Error) {
        isSaving = false
        errorMessage = switch error {
        case is InvalidTransactionAmount:
            AmountInput.invalidMessage
        case MoneyError.outOfRange:
            String(localized: "После операции остаток на счёте выйдет за допустимые пределы. Исправьте сумму и повторите попытку.")
        case CategoryError.unavailable:
            String(localized: "Эта категория больше недоступна. Выберите другую или «Без категории» и повторите попытку.")
        case AccountEditError.changed:
            String(localized: "Счёт изменился или удалён. Проверьте счёт перед повторной попыткой.")
        case TransactionReviewError.changed:
            String(localized: "Операция изменилась или удалена. Вернитесь к списку и проверьте её.")
        default:
            String(localized: "Не удалось сохранить операцию. Проверьте данные и повторите попытку.")
        }
    }
}

/// Отказ до обращения к базе. Введённую сумму нужно отличать от переполнения остатка при записи.
struct InvalidTransactionAmount: Error {}

@MainActor
@Observable
final class TransactionsViewModel {
    private(set) var transactions: [FinanceTransaction] = []
    private(set) var accounts: [Account] = []
    private(set) var categories: [FinanceCategory] = []
    var errorMessage: String?
    /// Разбор операций без категории.
    let review: UncategorizedViewModel

    private let transactionRepository: any TransactionRepository
    private let accountRepository: any AccountRepository
    private let categoryRepository: any CategoryRepository
    private let categorizer: any TransactionCategorizer
    private let ruleRepository: any CategoryRuleRepository

    init(
        transactions: any TransactionRepository,
        accounts: any AccountRepository,
        categories: any CategoryRepository,
        categorizer: any TransactionCategorizer,
        rules: any CategoryRuleRepository
    ) {
        transactionRepository = transactions
        accountRepository = accounts
        categoryRepository = categories
        self.categorizer = categorizer
        ruleRepository = rules
        review = UncategorizedViewModel(transactions: transactions, rules: rules)
    }

    /// Операции, сгруппированные по дню, новые сверху.
    var days: [(day: Date, items: [FinanceTransaction])] {
        let calendar = Calendar.current
        let grouped = Dictionary(grouping: transactions) { calendar.startOfDay(for: $0.bookedAt) }
        return grouped.keys.sorted(by: >).map { ($0, grouped[$0] ?? []) }
    }

    func category(for transaction: FinanceTransaction) -> FinanceCategory? {
        categories.first { $0.id == transaction.categoryID }
    }

    /// Видимые категории расходов или доходов деревом: для выбора категории.
    func pickerCategories(isExpense: Bool) -> [(category: FinanceCategory, depth: Int)] {
        pickerCategories(kind: isExpense ? .expense : .income)
    }

    /// У зачисления доступны доходы и возвраты. Совместимый выбор черновика
    /// показываем даже после скрытия категории. Удалённых категорий в списке нет.
    func pickerCategories(
        kind: FinanceCategory.Kind?, current: FinanceCategory.ID? = nil
    ) -> [(category: FinanceCategory, depth: Int)] {
        let hidden = FinanceCategory.hiddenIDs(categories)
        return FinanceCategory.tree(categories.filter {
            (kind == nil || $0.kind == kind) && ($0.id == current || !hidden.contains($0.id))
        })
    }

    func observe() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.observeTransactions() }
            group.addTask { await self.observeAccounts() }
            group.addTask { await self.observeCategories() }
            group.addTask { await self.review.observe() }
        }
    }

    private func observeTransactions() async {
        do {
            for try await items in transactionRepository.observeTransactions(TransactionQuery(limit: 500)) {
                transactions = items
            }
        } catch {
            errorMessage = String(localized: "Не удалось загрузить операции.")
        }
    }

    private func observeAccounts() async {
        do {
            for try await items in accountRepository.observeAccounts() {
                accounts = items
            }
        } catch {
            errorMessage = String(localized: "Не удалось загрузить счета.")
        }
    }

    private func observeCategories() async {
        do {
            for try await items in categoryRepository.observeCategories() {
                categories = items
            }
        } catch {
            errorMessage = String(localized: "Не удалось загрузить категории.")
        }
    }

    /// Возвращается без ошибки только после записи. Счёт берём из формы до подбора категории,
    /// чтобы за время ожидания сумма не оказалась в другой валюте или на удалённом счёте.
    func addManual(_ draft: ManualTransactionDraft) async throws {
        guard let value = draft.amount,
              let magnitude = Money(exactly: value < 0 ? -value : value, currency: draft.account.currency),
              !magnitude.isZero else { throw InvalidTransactionAmount() }
        let amount = draft.isExpense ? magnitude.negated : magnitude
        let transaction = FinanceTransaction(
            id: draft.id,
            accountID: draft.account.id,
            bookedAt: draft.date,
            amount: amount,
            merchantRaw: draft.title,
            categoryID: draft.categoryID,
            categoryLocked: draft.categoryID != nil,
            note: draft.note,
            source: .manual
        )
        // Категорию, выбранную вручную, правила не трогают; без неё — подсказка по описанию.
        let categorized = try await categorizer.categorize([transaction])
        guard let item = categorized.first, categorized.count == 1, item.id == transaction.id else {
            throw TransactionReviewError.changed
        }
        try await transactionRepository.saveFromForm(item, replacing: nil, in: draft.account)
    }

    func transaction(id: FinanceTransaction.ID) -> FinanceTransaction? {
        transactions.first { $0.id == id }
    }

    func account(for transaction: FinanceTransaction) -> Account? {
        accounts.first { $0.id == transaction.accountID }
    }

    /// Если знак изменили до загрузки категорий, разрешаем сброс категории
    /// покупки только после чтения каталога. Удалённый ID дойдёт до проверки
    /// при записи, а действующий не превратит зачисление в возврат без согласия.
    func save(_ draft: TransactionDetailView.Draft) async throws -> AlwaysOffer? {
        let catalog = draft.needsPurchaseCategoryCheck ? try await categoryRepository.categories() : categories
        guard let edited = draft.applied(categories: catalog) else { throw InvalidTransactionAmount() }
        return try await save(edited, original: draft.original, account: draft.account)
    }

    /// Черновик передаёт явный выбор, включая повторное назначение и снятие, через
    /// `categoryLocked`. При поздней проверке списания отбрасываем несовместимый
    /// доход вместе с закреплением. Недоступный ID проверяет сама транзакция записи.
    /// Ошибка оставляет черновик в форме. После записи сбой подбора правила
    /// сообщаем отдельно, чтобы не предлагать повторную запись платежа.
    /// «Всегда так» предлагаем лишь при смене категории и совпадении сторон по
    /// выписке и по категории. Возврат без признаков в выписке остаётся разовым.
    func save(
        _ edited: FinanceTransaction, original: FinanceTransaction, account: Account
    ) async throws -> AlwaysOffer? {
        var edited = edited
        if edited.kind != .transfer {
            if edited.amount.isNegative, let id = edited.categoryID,
               !original.amount.isNegative || id != original.categoryID {
                let category = try await categoryRepository.categories().first { $0.id == id }
                if category?.kind == .income {
                    edited.categoryID = nil
                    edited.categoryLocked = false
                }
            }
            edited.kind = edited.amount.isNegative ? .expense : .income
        }
        let categoryChanged = edited.categoryID != original.categoryID
        if categoryChanged, edited.categoryID != nil { edited.categoryLocked = true }
        try await transactionRepository.saveFromForm(edited, replacing: original, in: account)
        do {
            guard categoryChanged, let categoryID = edited.categoryID,
                  let key = AlwaysRule.merchantKey(for: edited) else { return nil }
            // Подписка на каталог может ещё не доставить категорию или её скрытие.
            let catalog = try await categoryRepository.categories()
            guard let category = FinanceCategory.visible(catalog).first(where: { $0.id == categoryID }) else { return nil }
            let all = try await transactionRepository.transactions(TransactionQuery())
            guard let side = MerchantSides(all).side(of: edited), category.kind == side else { return nil }
            let rules = try await ruleRepository.rules()
            guard let rule = AlwaysRule.make(
                for: [edited], side: side, categoryID: categoryID, existing: rules
            ) else { return nil }
            let categoryKinds = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0.kind) })
            let past = AlwaysRule.affected(by: rule, in: all, existing: rules, categoryKinds: categoryKinds)
            return AlwaysOffer(
                rule: rule,
                merchant: key.capitalized(with: Locale(identifier: "ru_BY")),
                side: side,
                category: category,
                past: past
            )
        } catch {
            errorMessage = String(localized: "Операция сохранена, но не удалось подобрать правило категории.")
            return nil
        }
    }

    /// «Всегда так»: сохраняет правило и, если попросили, меняет категорию прошлых операций мерчанта.
    /// Перед записью повторно проверяем прежние решения по актуальным типам категорий.
    /// На прошлых операциях сохраняем основание правила без ручного закрепления.
    /// При отказе правила исходная ручная правка уже сохранена и не повторяется.
    func acceptAlways(_ offer: AlwaysOffer, applyToPast: Bool) async {
        do {
            guard applyToPast, !offer.past.isEmpty else {
                try await ruleRepository.save(offer.rule)
                return
            }
            // За время показа диалога операцию могли закрепить или удалить.
            let shown = Set(offer.past.map(\.id))
            let past = AlwaysRule.affected(
                by: offer.rule, in: try await transactionRepository.transactions(TransactionQuery()),
                existing: try await ruleRepository.rules(), categoryKinds: try await ruleRepository.categoryKinds()
            )
            let matching = past.filter { shown.contains($0.id) }
            let updated = matching.map { $0.applying(offer.rule.evidence(userConfirmed: true)) }
            try await transactionRepository.saveReview(updated, replacing: matching, rule: offer.rule)
        } catch TransactionReviewError.changed {
            errorMessage = String(localized: "Операции изменились. Откройте список заново.")
        } catch {
            errorMessage = String(localized: "Операция сохранена, но не удалось применить правило категории.")
        }
    }

    /// «Это не перевод» для перевода без пары: операция возвращается в доходы и расходы,
    /// правила раскладывают её заново, а без подходящего правила она попадает в «Без категории».
    /// Результат пересчёта актуален только для показанной версии перевода.
    func undoTransfer(_ transaction: FinanceTransaction) async {
        guard let restored = QuickReview.undoTransfer(transaction) else { return }
        do {
            let updated = try await categorizer.categorize([restored])
            try await transactionRepository.saveReview(updated, replacing: [transaction], rule: nil)
        } catch TransactionReviewError.changed {
            errorMessage = String(localized: "Операции изменились. Откройте список заново.")
        } catch {
            errorMessage = String(localized: "Не удалось снять отметку о переводе.")
        }
    }

    func delete(_ transaction: FinanceTransaction) async {
        do {
            try await transactionRepository.delete(transaction.id)
        } catch {
            errorMessage = String(localized: "Не удалось удалить операцию.")
        }
    }
}

public struct TransactionsScreen: View {
    @State private var model: TransactionsViewModel
    @State private var isAdding = false
    /// Анкета разбора трат: её открывает и экран импорта после сохранения выписки.
    @Binding private var isQuickReviewPresented: Bool

    public init(
        transactions: any TransactionRepository,
        accounts: any AccountRepository,
        categories: any CategoryRepository,
        categorizer: any TransactionCategorizer,
        rules: any CategoryRuleRepository,
        isQuickReviewPresented: Binding<Bool> = .constant(false)
    ) {
        _isQuickReviewPresented = isQuickReviewPresented
        _model = State(initialValue: TransactionsViewModel(
            transactions: transactions,
            accounts: accounts,
            categories: categories,
            categorizer: categorizer,
            rules: rules
        ))
    }

    public var body: some View {
        NavigationStack {
            List {
                if model.review.count > 0 {
                    Section {
                        NavigationLink(value: UncategorizedRoute()) {
                            Label {
                                VStack(alignment: .leading) {
                                    Text("Разобрать без категории")
                                    Group {
                                        Text("Операций: \(model.review.count)")
                                        ForEach(model.review.progress.byCurrency) { row in
                                            if row.needsReviewCount > 0 {
                                                Text("Расходы к разбору \(row.needsReviewCount) · \(row.needsReviewAmount.reviewAmount)")
                                            }
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                }
                            } icon: {
                                Image(systemName: "tray.full")
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
                ForEach(model.days, id: \.day) { day in
                    Section {
                        ForEach(day.items) { transaction in
                            NavigationLink(value: transaction.id) {
                                TransactionRow(transaction: transaction, category: model.category(for: transaction))
                            }
                            .swipeActions {
                                Button("Удалить", systemImage: "trash", role: .destructive) {
                                    Task { await model.delete(transaction) }
                                }
                            }
                        }
                    } header: {
                        Text(day.day, format: .dateTime.day().month(.wide).weekday(.wide))
                    }
                }
            }
            .overlay {
                if model.transactions.isEmpty {
                    FinanceEmptyState(
                        Text("Операций пока нет"),
                        systemImage: "list.bullet.rectangle",
                        description: Text("Импортируйте выписку или добавьте операцию вручную")
                    )
                }
            }
            .navigationTitle("Операции")
            .navigationDestination(for: FinanceTransaction.ID.self) { id in
                TransactionDetailView(model: model, transactionID: id)
            }
            .navigationDestination(for: UncategorizedRoute.self) { _ in
                UncategorizedScreen(model: model)
            }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Добавить", systemImage: "plus") { isAdding = true }
                        .disabled(model.accounts.isEmpty)
                }
            }
            .sheet(isPresented: $isQuickReviewPresented) {
                QuickReviewView(model: model)
            }
            .sheet(isPresented: $isAdding) {
                AddTransactionForm(accounts: model.accounts, categories: model.categories, onSave: model.addManual)
            }
            .errorAlert($model.errorMessage)
            .task { await model.observe() }
        }
    }
}

/// Переход на экран «Без категории».
private struct UncategorizedRoute: Hashable {}

/// Подпись и значок перевода определяет тип операции независимо от суммы и наличия пары.
struct TransactionRow: View {
    private let transaction: FinanceTransaction
    private let color: Color
    /// Видимый текст входит в общую подпись VoiceOver вместе с названием, суммой и статусом.
    let subtitle: String
    /// Декоративный символ дублирует подпись, поэтому VoiceOver его пропускает.
    let systemImage: String

    init(transaction: FinanceTransaction, category: FinanceCategory?) {
        self.transaction = transaction
        if transaction.kind == .transfer {
            subtitle = String(localized: "Перевод")
            systemImage = "arrow.left.arrow.right"
            color = .secondary
        } else {
            subtitle = category?.displayName ?? String(localized: "Без категории")
            systemImage = category?.systemImage ?? "questionmark.circle"
            color = category?.color ?? .secondary
        }
    }

    var body: some View {
        FinanceRow(
            title: Text(transaction.merchantNormalized), detail: Text(subtitle),
            symbol: systemImage, tint: color
        ) {
            MoneyText(transaction.amount)
            if transaction.isStaleHold() {
                Text("Давно в обработке")
                    .font(.caption)
                    .foregroundStyle(FinanceTone.debt)
            } else if transaction.isPending {
                Text("В обработке")
                    .font(.caption)
                    .foregroundStyle(FinanceTone.pending)
            }
        }
    }
}
