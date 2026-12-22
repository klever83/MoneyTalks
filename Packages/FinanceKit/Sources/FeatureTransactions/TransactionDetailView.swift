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
    @State private var save = TransactionSaveState()

    /// Редактируемые поля. Сумма — строка без знака, знак задаёт `isExpense`.
    /// С первого изменения сохраняем показанные строки. Подписка не должна подменять
    /// основание правки или убирать форму, если операция исчезла из списка.
    struct Draft: Equatable {
        let original: FinanceTransaction
        let account: Account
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

        /// Снимки берём с экрана до ввода правок.
        init(_ transaction: FinanceTransaction, account: Account) {
            original = transaction
            self.account = account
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

        /// При исправлении знака покупки переносим в возврат только явный выбор
        /// этой формы. При возврате к исходному зачислению выбор для временного
        /// списания не меняет его на возврат. В обратную сторону расходная категория
        /// подходит списанию. Неизвестную исходную категорию до проверки каталога
        /// сохраняем вместе с закреплением и MCC в обоих направлениях.
        mutating func setExpense(_ value: Bool, categories: [FinanceCategory]) {
            guard isExpense != value else { return }
            isExpense = value
            categoryID = selection.id
            categoryID = compatibleCategory(in: categories)
        }

        /// Прежде чем сбросить унаследованную категорию покупки, проверяем,
        /// что она ещё существует. Смена знака сама по себе не исправляет старую ссылку.
        var needsPurchaseCategoryCheck: Bool {
            !isExpense && selection.isExpense && !selection.explicit && categoryID != nil
        }

        /// Переключатель, меню, пояснение и запись используют одну проверку.
        /// Недоступный ID оставляем для явной замены или снятия. Выбор в самой
        /// форме уже был доступен в меню при нажатии.
        func compatibleCategory(in categories: [FinanceCategory]) -> FinanceCategory.ID? {
            guard let id = categoryID, selection.isExpense != isExpense else { return categoryID }
            let category = categories.first { $0.id == id }
            if isExpense { return category?.kind == .income ? nil : id }
            if selection.explicit && original.amount.isNegative { return id }
            if categories.isEmpty && selection.explicit { return nil }
            return category == nil ? id : nil
        }

        /// Заново проверяет текущий ввод, в том числе перед сохранением. Пустое название,
        /// ноль и сумма вне диапазона или точности валюты счёта дают `nil`.
        /// Знак задаёт переключатель. Закрепление сохраняется только для самого выбора.
        /// При несовместимом типе пустое значение не наследует даже прежнее закрепление.
        /// Без каталога результат предварительный. Для записи передаём сам черновик
        /// в модель, чтобы она проверила ещё не разрешённую ссылку на категорию.
        func applied(categories: [FinanceCategory] = []) -> FinanceTransaction? {
            guard let magnitude = AmountInput.money(amountText, currency: original.amount.currency),
                  !magnitude.isZero else { return nil }
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            var result = original
            result.amount = isExpense ? magnitude.negated : magnitude
            result.merchantNormalized = trimmed
            let categoryID = compatibleCategory(in: categories)
            result.categoryID = categoryID
            let keptLock = original.categoryLocked && original.categoryID == categoryID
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
        /// Для выбранного ID ещё нет данных или категорию удалили.
        /// В обоих случаях не подменяем выбор подсказкой из выписки.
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
            let current = if let draft { draft.compatibleCategory(in: model.categories) } else { item?.categoryID }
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
        let isExpense = Binding(
            get: { binding.wrappedValue.isExpense },
            set: { binding.wrappedValue.setExpense($0, categories: model.categories) }
        )
        let current = binding.wrappedValue
        let edited = current.applied(categories: model.categories)
        let stale = model.transaction(id: transactionID) != transaction || model.account(for: transaction) != account
        let isTransfer = transaction.kind == .transfer
        let choice = CategoryChoice(edited, model: model, draft: current)

        Form {
            if stale && !save.isSaving {
                Text("Операция или счёт изменились. Вернитесь к списку и проверьте данные.").foregroundStyle(.red)
            }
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
                    categoryPicker(for: binding, choice: choice)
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
                    guard !stale, let edited = current.applied(categories: model.categories),
                          edited != current.original, save.begin() else { return }
                    Task {
                        do {
                            if let result = try await model.save(current) {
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

    /// Меню читает и меняет тот же выбор черновика, по которому построен список.
    /// Повторное нажатие на выбранный пункт тоже передаём как явное решение.
    func categoryPicker(for draft: Binding<Draft>, choice: CategoryChoice) -> TransactionCategoryPicker {
        let selection = Binding(
            get: { draft.wrappedValue.compatibleCategory(in: model.categories) },
            set: { draft.wrappedValue.selectCategory($0) }
        )
        return TransactionCategoryPicker(
            selection: selection, items: choice.options,
            style: .detail(isCredit: choice.isCredit, loading: model.categories.isEmpty)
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

extension TransactionCategoryPicker {
    /// В карточке зачисления доступны доходы и возвраты. Не считаем
    /// исчезновение пункта из списка согласием на снятие категории.
    func detailMenu(isCredit: Bool, loading: Bool) -> some View {
        LabeledContent("Категория") {
            Menu {
                if unavailableID != nil { Text("Категория недоступна") }
                Button { selection = nil } label: {
                    if selection == nil { Label("Без категории", systemImage: "checkmark") }
                    else { Text("Без категории") }
                }
                if isCredit {
                    Section("Доходы") { categoryRows(kind: .income) }
                    Section("Возврат") { categoryRows(kind: .expense) }
                } else {
                    categoryRows(kind: .expense)
                }
            } label: {
                if let selected {
                    Text(selected.displayName)
                } else if selection != nil && loading {
                    ProgressView()
                } else if unavailableID != nil {
                    Text("Категория недоступна")
                } else {
                    Text("Без категории")
                }
            }
        }
    }

    /// Для возвратов используем те же расходные категории, что для покупок.
    private func categoryRows(kind: FinanceCategory.Kind) -> some View {
        ForEach(items.filter { $0.category.kind == kind }, id: \.category.id) { item in
            Button { selection = item.category.id } label: {
                if item.category.id == selection {
                    Label(item.category.displayName, systemImage: "checkmark")
                } else {
                    CategoryPickerLabel(category: item.category, depth: item.depth)
                }
            }
        }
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
