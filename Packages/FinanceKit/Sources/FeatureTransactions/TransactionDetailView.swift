import DesignSystem
import Domain
import SwiftUI

/// Предложение «всегда так» для видимой категории, совместимой с правилом мерчанта.
struct AlwaysOffer: Identifiable {
    var id: CategoryRule.ID { rule.id }
    let rule: CategoryRule
    /// Мерчант для показа: `Evroopt`.
    let merchant: String
    let side: FinanceCategory.Kind
    /// Сторона выбранной категории совпадает с областью предлагаемого правила.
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
    @State private var isSaving = false

    /// Редактируемые поля. Сумма — строка без знака, знак задаёт `isExpense`.
    struct Draft: Equatable {
        var amountText: String
        private(set) var isExpense: Bool
        /// Видимое название из карточки. Смена типа не заменяет его описанием банка.
        var title: String
        /// Категория для текущего типа. При смене типа несовместимый выбор
        /// временно скрывается до возврата к исходному знаку или нового выбора.
        private(set) var categoryID: FinanceCategory.ID?
        var date: Date
        var note: String

        /// Закрепление относится к выбранному значению, включая явное «Без категории».
        /// Переключение типа может скрыть выбор, но не меняет его и не закрепляет сброс.
        private struct Selection: Equatable {
            let id: FinanceCategory.ID?
            let isExpense: Bool
            let explicit: Bool
        }
        private var selection: Selection

        init(_ transaction: FinanceTransaction) {
            amountText = AmountInput.text(for: transaction.amount.decimalValue)
            isExpense = transaction.amount.isNegative
            title = transaction.merchantNormalized
            categoryID = transaction.categoryID
            selection = Selection(id: transaction.categoryID, isExpense: transaction.amount.isNegative, explicit: false)
            date = transaction.bookedAt
            note = transaction.note
        }

        /// Повторный выбор того же ID и явное «Без категории» закрепляют решение
        /// даже при совпадении с исходным значением.
        mutating func selectCategory(_ id: FinanceCategory.ID?) {
            selection = Selection(id: id, isExpense: isExpense, explicit: true)
            categoryID = id
        }

        /// Покупка не становится возвратом при переходе к доходу. В обратную сторону
        /// расходная категория возврата подходит списанию. До загрузки каталога
        /// сохраняем её вместе с MCC и откладываем проверку до записи.
        mutating func setExpense(_ value: Bool, categories: [FinanceCategory]) {
            guard isExpense != value else { return }
            isExpense = value
            categoryID = selection.id
            guard value != selection.isExpense, let id = selection.id else { return }
            if !value || categories.first(where: { $0.id == id })?.kind == .income {
                categoryID = nil
            }
        }

        /// Заново проверяет текущий ввод, в том числе перед сохранением. Пустое название,
        /// ноль и сумма вне диапазона или точности валюты счёта дают `nil`.
        /// Знак задаёт переключатель. Закрепление сохраняется только для самого выбора.
        /// При несовместимом типе пустое значение не наследует даже прежнее закрепление.
        func applied(to transaction: FinanceTransaction) -> FinanceTransaction? {
            guard let magnitude = AmountInput.money(amountText, currency: transaction.amount.currency),
                  !magnitude.isZero else { return nil }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            var result = transaction
            result.amount = isExpense ? magnitude.negated : magnitude
            result.merchantNormalized = trimmed
            result.categoryID = categoryID
            let keptLock = transaction.categoryLocked && transaction.categoryID == categoryID
            result.categoryLocked = selection.id == categoryID && (selection.explicit || keptLock)
            result.bookedAt = date
            result.note = note
            return result
        }
    }

    /// В карточке положительная сумма допускает и доход, и возврат. Расходы
    /// уменьшает только выбранная расходная категория, как в аналитике.
    /// Пометка банка или связанная покупка могут подсказать тип до выбора.
    @MainActor
    struct CategoryChoice {
        /// У перевода нет выбора категории. У поступления доступны обе стороны.
        let options: [(category: FinanceCategory, depth: Int)]
        let isCredit: Bool
        /// У операции есть категория, но каталог ещё не сообщил её тип.
        /// До этого момента нельзя подменять выбор подсказкой из выписки.
        let categoryKindPending: Bool
        /// Подпись положительной суммы с учётом уже выбранной категории.
        let isRefund: Bool
        /// Сумма уменьшения расходов. Без категории зачисление пока входит в доходы.
        let expenseReduction: Money?
        /// Зачисление без категории входит в доходы даже при пометке возврата.
        /// При неизвестном типе выбранной категории пока не показываем итог.
        let countsAsIncome: Bool

        /// Пока сумма или название пусты, показываем варианты для текущего
        /// переключателя и выбора в черновике. Итог считаем только для готовой правки.
        init(_ item: FinanceTransaction?, model: TransactionsViewModel, draft: Draft? = nil) {
            let current = item?.categoryID ?? draft?.categoryID
            let kind = model.categories.first { $0.id == current }?.kind
            isCredit = item.map { $0.amount.minorUnits > 0 && $0.kind != .transfer } ?? (draft?.isExpense == false)
            categoryKindPending = current != nil && kind == nil
            let knownCredit = isCredit && !categoryKindPending
            isRefund = knownCredit && (kind ?? item.flatMap { model.review.side(of: $0) }) == .expense
            expenseReduction = knownCredit && kind == .expense ? item?.amount : nil
            countsAsIncome = knownCredit && item != nil && kind != .expense
            options = item?.kind == .transfer ? [] : model.pickerCategories(
                kind: isCredit ? nil : .expense, current: current
            )
        }
    }

    var body: some View {
        Group {
            if let transaction = model.transaction(id: transactionID) {
                form(for: transaction)
            } else {
                ContentUnavailableView("Операция удалена", systemImage: "trash")
            }
        }
        .navigationTitle("Операция")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    @ViewBuilder
    private func form(for transaction: FinanceTransaction) -> some View {
        let binding = Binding<Draft>(
            get: { draft ?? Draft(transaction) },
            set: { draft = $0 }
        )
        let isExpense = Binding(
            get: { binding.wrappedValue.isExpense },
            set: { binding.wrappedValue.setExpense($0, categories: model.categories) }
        )
        let current = binding.wrappedValue
        let edited = current.applied(to: transaction)
        let isTransfer = transaction.kind == .transfer
        let choice = CategoryChoice(edited, model: model, draft: current)

        Form {
            Section {
                if isTransfer {
                    LabeledContent("Сумма") { MoneyText(transaction.amount) }
                } else {
                    Picker("Тип", selection: isExpense) {
                        Text("Расход").tag(true)
                        if choice.isCredit && choice.categoryKindPending {
                            Text("Зачисление").tag(false)
                        } else if choice.isRefund {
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
                    categoryMenu(choice, draft: binding)
                }
                DatePicker("Дата", selection: binding.date)
                TextField("Заметка", text: binding.note, axis: .vertical)
            } footer: {
                if let amount = choice.expenseReduction {
                    Text("Возврат уменьшает расходы на \(amount.reviewAmount). В доходах эта сумма не учитывается.")
                } else if choice.countsAsIncome {
                    Text("Сейчас сумма входит в доходы. Чтобы учесть возврат, выбери категорию расхода.")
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
                if let account = model.account(for: transaction) {
                    LabeledContent("Счёт", value: account.name)
                }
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
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Сохранить") {
                    // SwiftUI может ещё показывать разрешённую кнопку от прошлого ввода.
                    // Для записи проверяем актуальную привязку повторно.
                    guard !isSaving,
                          let edited = binding.wrappedValue.applied(to: transaction),
                          edited != transaction else { return }
                    isSaving = true
                    Task {
                        let result = await model.save(edited, original: transaction)
                        isSaving = false
                        draft = nil
                        if let result { offer = result } else { dismiss() }
                    }
                }
                .disabled(edited == nil || edited == transaction || isSaving)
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

    /// У каждого пункта своё действие, чтобы нажатие на уже выбранную категорию
    /// тоже дошло до черновика. Изменение типа не вызывает эти действия.
    private func categoryMenu(_ choice: CategoryChoice, draft: Binding<Draft>) -> some View {
        let current = draft.wrappedValue.categoryID
        let selected = choice.options.first { $0.category.id == current }
        return LabeledContent("Категория") {
            Menu {
                Button { draft.wrappedValue.selectCategory(nil) } label: {
                    if selected == nil && !choice.categoryKindPending {
                        Label("Без категории", systemImage: "checkmark")
                    } else {
                        Text("Без категории")
                    }
                }
                if choice.isCredit {
                    Section("Доходы") { categoryRows(choice, draft: draft, kind: .income) }
                    Section("Возврат") { categoryRows(choice, draft: draft, kind: .expense) }
                } else {
                    categoryRows(choice, draft: draft, kind: .expense)
                }
            } label: {
                if let selected {
                    Text(selected.category.displayName)
                } else if choice.categoryKindPending {
                    ProgressView()
                } else {
                    Text("Без категории")
                }
            }
        }
    }

    /// В меню возвратов используются те же расходные категории, что у покупок.
    private func categoryRows(_ choice: CategoryChoice, draft: Binding<Draft>, kind: FinanceCategory.Kind) -> some View {
        ForEach(choice.options.filter { $0.category.kind == kind }, id: \.category.id) { item in
            Button { draft.wrappedValue.selectCategory(item.category.id) } label: {
                if item.category.id == draft.wrappedValue.categoryID {
                    Label(item.category.displayName, systemImage: "checkmark")
                } else {
                    CategoryPickerLabel(category: item.category, depth: item.depth)
                }
            }
        }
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
    /// Предупреждаем об области действия правила до сохранения ответа.
    func ruleScope(_ count: Int) -> String {
        switch self {
        case .expense:
            String(localized: "Расходы и возвраты. На других счетах правило действует при совпадении продавца и отсутствии противоречий. Подходящих операций в истории — \(count).")
        case .income:
            String(localized: "Поступления без возвратов. На других счетах правило действует при совпадении отправителя и отсутствии противоречий. Подходящих операций в истории — \(count).")
        }
    }
}
