import DesignSystem
import Domain
import SwiftUI

/// Предложение «всегда так» после ручной смены категории.
struct AlwaysOffer: Identifiable {
    var id: CategoryRule.ID { rule.id }
    let rule: CategoryRule
    /// Мерчант для показа: `Evroopt`.
    let merchant: String
    let side: FinanceCategory.Kind
    let category: FinanceCategory
    /// Прошлые операции мерчанта, которым правило поменяет категорию.
    let past: [FinanceTransaction]
}

/// Карточка операции: просмотр, правка суммы, даты, названия, категории и заметки, удаление.
struct TransactionDetailView: View {
    @Environment(\.dismiss) private var dismiss

    let model: TransactionsViewModel
    let transactionID: FinanceTransaction.ID

    @State private var draft: Draft?
    @State private var offer: AlwaysOffer?
    @State private var isConfirmingDelete = false
    @State private var save = TransactionSaveState()

    /// Редактируемые поля. Сумма — строка без знака, знак задаёт `isExpense`.
    /// С первого изменения сохраняем показанные строки. Подписка не должна подменять
    /// основание правки или убирать форму, если операция исчезла из списка.
    struct Draft: Equatable {
        let original: FinanceTransaction
        let account: Account
        var amountText: String
        var isExpense: Bool {
            didSet {
                if isExpense { oneOffRefund = false }
            }
        }
        // Запоминаем явный выбор до сохранения, даже если подписка найдёт покупку.
        var oneOffRefund = false
        var title: String
        var categoryID: FinanceCategory.ID?
        var date: Date
        var note: String

        /// Снимки берём с экрана до ввода правок.
        init(_ transaction: FinanceTransaction, account: Account) {
            original = transaction
            self.account = account
            amountText = AmountInput.text(for: transaction.amount.decimalValue)
            isExpense = transaction.amount.isNegative
            title = transaction.merchantNormalized
            categoryID = transaction.categoryID
            date = transaction.bookedAt
            note = transaction.note
        }

        /// Операция с правками или `nil`, если сумма не разбирается или название пустое.
        func applied() -> FinanceTransaction? {
            guard let magnitude = AmountInput.money(amountText, currency: original.amount.currency),
                  !magnitude.isZero else { return nil }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            var result = original
            result.amount = isExpense ? magnitude.negated : magnitude
            result.merchantNormalized = trimmed
            result.categoryID = categoryID
            result.bookedAt = date
            result.note = note
            return result
        }
    }

    var body: some View {
        Group {
            if let transaction = draft?.original ?? model.transaction(id: transactionID) {
                if let account = draft?.account ?? model.account(for: transaction) {
                    form(for: transaction, account: account)
                } else {
                    ContentUnavailableView("Счёт недоступен", systemImage: "creditcard")
                }
            } else {
                ContentUnavailableView("Операция удалена", systemImage: "trash")
            }
        }
        .navigationTitle("Операция")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(save.isSaving)
        #endif
    }

    @ViewBuilder
    private func form(for transaction: FinanceTransaction, account: Account) -> some View {
        let binding = Binding<Draft>(
            get: { draft ?? Draft(transaction, account: account) },
            set: { draft = $0 }
        )
        let edited = binding.wrappedValue.applied()
        let stale = model.transaction(id: transactionID) != transaction || model.account(for: transaction) != account
        let isTransfer = transaction.kind == .transfer
        let item = edited ?? transaction
        let side = model.review.side(of: item)
        let picker = categoryPicker(for: binding, side: side)
        let isRefund = !item.amount.isNegative && (side == .expense || picker.isOneOffRefund)

        Form {
            if stale && !save.isSaving {
                Text("Операция или счёт изменились. Вернитесь к списку и проверьте данные.").foregroundStyle(.red)
            }
            Section {
                if isTransfer {
                    LabeledContent("Сумма") { MoneyText(transaction.amount) }
                } else {
                    Picker("Тип", selection: binding.isExpense) {
                        Text("Расход").tag(true)
                        if isRefund {
                            Text("Возврат").tag(false)
                        } else {
                            Text("Доход").tag(false)
                        }
                    }
                    .pickerStyle(.segmented)
                    LabeledContent("Сумма") {
                        TextField("0", text: binding.amountText)
                            .multilineTextAlignment(.trailing)
                            #if os(iOS)
                            .keyboardType(.decimalPad)
                            #endif
                        Text(transaction.amount.currency.code)
                            .foregroundStyle(.secondary)
                    }
                }
                if !isTransfer, !binding.wrappedValue.amountText.isEmpty,
                   AmountInput.money(binding.wrappedValue.amountText, currency: transaction.amount.currency) == nil {
                    Text(AmountInput.invalidMessage).foregroundStyle(.red)
                }
                if let original = transaction.originalAmount {
                    LabeledContent("В валюте покупки") { MoneyText(original) }
                }
            } footer: {
                if transaction.isStaleHold() {
                    Text("Операция в обработке больше месяца: скорее всего, банк её отменил или провёл с другой суммой. Если проведённая версия уже есть в списке, удалите эту, иначе остаток будет неверным.")
                } else if transaction.isPending {
                    Text("Операция в обработке у банка. Когда она проведётся, следующая выписка заменит её проведённой.")
                }
            }

            Section {
                TextField("Название", text: binding.title)
                if isTransfer {
                    LabeledContent("Категория", value: String(localized: "Перевод между счетами"))
                } else {
                    picker
                }
                DatePicker("Дата", selection: binding.date)
                TextField("Заметка", text: binding.note, axis: .vertical)
            } footer: {
                if picker.isOneOffRefund, let edited {
                    Text("Возврат уменьшает расходы на \(edited.amount.reviewAmount). В доходы эта сумма не входит.")
                } else if picker.showsOneOffRefunds && binding.categoryID.wrappedValue == nil {
                    Text("Чтобы учесть разовый возврат, выберите категорию расхода.")
                }
            }

            if isTransfer, transaction.transferPairID == nil {
                Section {
                    Button("Это не перевод") {
                        draft = nil
                        Task { await model.undoTransfer(transaction) }
                    }
                } footer: {
                    Text("Операция вернётся в доходы и расходы, и для неё можно будет выбрать категорию.")
                }
            }

            Section {
                LabeledContent("Счёт", value: account.name)
                if transaction.source == .imported, transaction.merchantRaw != binding.wrappedValue.title {
                    LabeledContent("В выписке", value: transaction.merchantRaw)
                }
                if let mcc = transaction.mcc {
                    LabeledContent("MCC", value: String(mcc))
                }
            }

            Section {
                Button("Удалить операцию", role: .destructive) { isConfirmingDelete = true }
            }
        }
        .disabled(save.isSaving || stale)
        .errorAlert($save.errorMessage)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Сохранить") {
                    // SwiftUI может ещё показывать разрешённую кнопку от прошлого ввода.
                    // Для записи проверяем актуальную привязку повторно.
                    let current = binding.wrappedValue
                    guard !stale, let edited = current.applied(), edited != current.original,
                          save.begin() else { return }
                    Task {
                        do {
                            if let result = try await saveChanges(edited, from: current) {
                                offer = result
                            } else {
                                dismiss()
                            }
                        } catch {
                            save.fail(error)
                        }
                    }
                }
                .disabled(edited == nil || edited == transaction || save.isSaving || stale)
            }
        }
        .confirmationDialog(
            "Удалить операцию?",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("Удалить", role: .destructive) {
                Task {
                    await model.delete(transaction)
                    dismiss()
                }
            }
        }
        .confirmationDialog(
            alwaysTitle,
            isPresented: Binding(get: { offer != nil }, set: { if !$0 { offer = nil; dismiss() } }),
            titleVisibility: .visible,
            presenting: offer
        ) { offer in
            if !offer.past.isEmpty {
                Button("Всегда, и для прошлых (\(offer.past.count))") { accept(offer, applyToPast: true) }
            }
            Button(offer.past.isEmpty ? "Всегда так" : "Всегда, только для новых") { accept(offer, applyToPast: false) }
            Button("Только эту операцию", role: .cancel) {}
        } message: { offer in
            Text(offer.side.ruleScope(offer.past.count))
        }
    }

    func saveChanges(_ edited: FinanceTransaction, from draft: Draft) async throws -> AlwaysOffer? {
        try await model.save(
            edited, original: draft.original, account: draft.account, oneOffRefund: draft.oneOffRefund
        )
    }

    /// Привязка и список используют один выбор черновика. При смене стороны
    /// действующая категория сохраняет своё название, а удалённая требует замены или снятия.
    func categoryPicker(for binding: Binding<Draft>, side: FinanceCategory.Kind?) -> TransactionCategoryPicker {
        let draft = binding.wrappedValue
        let original = draft.original
        // Смена знака покупки не открывает разовый возврат. Для зачисления из выписки
        // ждём полный снимок, иначе можно пропустить пару за пределами ленты.
        let allowRefund = original.amount.minorUnits > 0 && !draft.isExpense
            && original.kind == .income && original.transferPairID == nil && !original.isPending
            && side != .expense && (original.importBatchID == nil || model.review.isLoaded)
            && (original.categoryID == nil || model.category(for: original)?.kind == .expense)
        let items = model.pickerCategories(kind: allowRefund ? nil : side, current: draft.categoryID)
        let selection = Binding<FinanceCategory.ID?>(
            get: { binding.wrappedValue.categoryID },
            set: { id in
                var current = binding.wrappedValue
                current.categoryID = id
                // Новая покупка из подписки не меняет разовый выбор при смене расходной категории.
                let oneOff = allowRefund || current.oneOffRefund
                current.oneOffRefund = oneOff && !current.isExpense && items.contains {
                    $0.category.id == id && $0.category.kind == .expense
                }
                binding.wrappedValue = current
            }
        )
        return TransactionCategoryPicker(
            selection: selection, items: items, showsOneOffRefunds: allowRefund,
            selectedRefundID: draft.oneOffRefund ? draft.categoryID : nil
        )
    }

    private var alwaysTitle: String {
        guard let offer else { return "" }
        let category = offer.category.displayName
        return String(localized: "Всегда относить «\(offer.merchant)» к «\(category)»?")
    }

    /// Диалог закрывается сам и закрывает карточку (см. `isPresented`), а сохранение правила
    /// доводит view model, которая живёт дольше карточки.
    private func accept(_ offer: AlwaysOffer, applyToPast: Bool) {
        Task { await model.acceptAlways(offer, applyToPast: applyToPast) }
    }
}

extension FinanceCategory.Kind {
    func ruleScope(_ count: Int) -> String {
        switch self {
        case .expense:
            String(localized: "Расходы и возвраты на всех счетах. Подходящих операций в истории: \(count).")
        case .income:
            String(localized: "Поступления без возвратов на всех счетах. Подходящих операций в истории: \(count).")
        }
    }
}
