import DesignSystem
import Domain
import SwiftUI

/// Поля для одной попытки записи вместе со снимком счёта на момент его выбора.
struct ManualTransactionDraft: Sendable {
    /// Повтор использует тот же ID, чтобы даже запоздавший запрос не создал второй платёж.
    var id = FinanceTransaction.ID()
    var account: Account
    var isExpense: Bool
    var amount: Decimal?
    var title: String
    var categoryID: FinanceCategory.ID?
    var date: Date
    var note: String
}

/// Ручной ввод операции: в первую очередь для наличных.
struct AddTransactionForm: View {
    @Environment(\.dismiss) private var dismiss

    let accounts: [Account]
    let categories: [FinanceCategory]
    /// Завершается без ошибки только после записи. При отказе поля остаются в форме.
    let onSave: (ManualTransactionDraft) async throws -> Void

    @State private var draftID = FinanceTransaction.ID()
    @State private var account: Account?
    @State private var save = TransactionSaveState()
    @State private var isExpense = true
    /// Строка, а не `TextField(value:format:)`: тот обновляет значение только при подтверждении ввода,
    /// а у `.decimalPad` нет Return, и сумма терялась при сразу нажатом «Сохранить» (#35).
    @State private var amountText = ""
    @State private var title = ""
    @State private var categoryID: FinanceCategory.ID?
    @State private var date = Date.now
    @State private var note = ""

    private var availableCategories: [(category: FinanceCategory, depth: Int)] {
        FinanceCategory.tree(FinanceCategory.visible(categories).filter { $0.kind == (isExpense ? .expense : .income) })
    }

    /// Смена данных даже при прежнем ID требует явного выбора актуального счёта.
    private var selectedAccount: Account? {
        accounts.first { $0 == account }
    }

    private var amount: Decimal? {
        guard let account = selectedAccount else { return nil }
        return AmountInput.parse(amountText, currency: account.currency)
    }

    private var canSave: Bool {
        (amount ?? 0) != 0 && !title.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Тип", selection: $isExpense) {
                    Text("Расход").tag(true)
                    Text("Доход").tag(false)
                }
                .pickerStyle(.segmented)

                TextField("Сумма", text: $amountText)
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif

                if selectedAccount != nil && !amountText.isEmpty && amount == nil {
                    Text(AmountInput.invalidMessage).foregroundStyle(.red)
                }
                TextField("Описание", text: $title)

                Picker("Счёт", selection: Binding(get: { selectedAccount }, set: { account = $0 })) {
                    if selectedAccount == nil {
                        Text("Выберите счёт").tag(Account?.none)
                    }
                    ForEach(accounts) { account in
                        Text("\(account.name) · \(account.currency.code)").tag(Optional(account))
                    }
                }
                if account != nil && selectedAccount == nil {
                    Text("Счёт изменился или удалён. Выберите счёт заново.").foregroundStyle(.red)
                }

                TransactionCategoryPicker(selection: $categoryID, items: availableCategories)

                DatePicker("Дата", selection: $date)
                TextField("Заметка", text: $note, axis: .vertical)
            }
            .disabled(save.isSaving)
            .navigationTitle("Новая операция")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }.disabled(save.isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        guard canSave, let account = selectedAccount, save.begin() else { return }
                        let draft = ManualTransactionDraft(
                            id: draftID,
                            account: account,
                            isExpense: isExpense,
                            amount: amount,
                            title: title.trimmingCharacters(in: .whitespaces),
                            categoryID: categoryID,
                            date: date,
                            note: note
                        )
                        Task {
                            do {
                                try await onSave(draft)
                                dismiss()
                            } catch {
                                save.fail(error)
                            }
                        }
                    }
                    .disabled(!canSave || save.isSaving)
                }
            }
            .onAppear {
                // По умолчанию — счёт наличных, если он есть.
                account = account ?? accounts.first { $0.kind == .cash } ?? accounts.first
            }
            .onChange(of: isExpense) {
                categoryID = nil
            }
        }
        .interactiveDismissDisabled(save.isSaving)
        .errorAlert($save.errorMessage)
    }
}

/// У недоступной категории остаётся собственный пункт с прежним ID.
/// Так «Без категории» остаётся отдельным выбором, а обновление списка не меняет черновик.
struct TransactionCategoryPicker: View {
    @Binding var selection: FinanceCategory.ID?
    let items: [(category: FinanceCategory, depth: Int)]
    var showsOneOffRefunds = false
    var selectedRefundID: FinanceCategory.ID?

    var isOneOffRefund: Bool {
        guard let selection, showsOneOffRefunds || selection == selectedRefundID else { return false }
        return items.contains { $0.category.id == selection && $0.category.kind == .expense }
    }

    /// Пункт исчезает сразу после выбора другой категории или снятия привязки.
    var unavailableID: FinanceCategory.ID? {
        guard let selection, !items.contains(where: { $0.category.id == selection }) else { return nil }
        return selection
    }

    var body: some View {
        Picker("Категория", selection: $selection) {
            if let unavailableID {
                Text("Категория недоступна").tag(Optional(unavailableID)).disabled(true)
            }
            Text("Без категории").tag(FinanceCategory.ID?.none)
            if showsOneOffRefunds {
                Section("Доход") { categoryRows(kind: .income) }
                Section("Разовый возврат") { categoryRows(kind: .expense) }
            } else {
                categoryRows()
            }
        }
    }

    private func categoryRows(kind: FinanceCategory.Kind? = nil) -> some View {
        let rows = kind.map { side in items.filter { $0.category.kind == side } } ?? items
        return ForEach(rows, id: \.category.id) { item in
            CategoryPickerLabel(category: item.category, depth: item.depth).tag(Optional(item.category.id))
        }
    }
}
