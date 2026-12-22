import DesignSystem
import Domain
import StatementImport
import SwiftUI
import UniformTypeIdentifiers

/// Вкладка импорта: выбор файла выписки, превью и сохранение.
public struct ImportScreen: View {
    @State private var model: ImportModel
    @State private var isPickingFile = false
    @State private var isVisible = false
    /// Диалог выбора может завершиться после ухода в фон.
    @State private var pickedFile: URL?
    private let canReadFiles: @MainActor () -> Bool
    /// Голова очереди из «Файлов». Во время блокировки и восстановления недоступна.
    @Binding private var incomingFile: URL?
    private let banks: [BankInfo]
    /// «Разложить по категориям» после импорта: открывает анкету разбора трат.
    private let onReviewCategories: (() -> Void)?

    /// Оба способа открытия ждут видимой вкладки и доступной базы.
    /// Запись nil подтверждает показ результата или явное закрытие запроса.
    public init(
        registry: ParserRegistry,
        banks: [BankInfo],
        accounts: any AccountRepository,
        transactions: any TransactionRepository,
        imports: any ImportRepository,
        categories: any CategoryRepository,
        categorizer: any TransactionCategorizer,
        canReadFiles: @escaping @MainActor () -> Bool = { true },
        incomingFile: Binding<URL?> = .constant(nil),
        onReviewCategories: (() -> Void)? = nil
    ) {
        self.banks = banks
        self.canReadFiles = canReadFiles
        self.onReviewCategories = onReviewCategories
        _incomingFile = incomingFile
        _model = State(initialValue: ImportModel(
            registry: registry,
            accounts: accounts,
            transactions: transactions,
            imports: imports,
            categories: categories,
            categorizer: categorizer
        ))
    }

    public var body: some View {
        NavigationStack {
            content
                .navigationTitle("Импорт")
                .toolbar { toolbar }
                .fileImporter(
                    isPresented: $isPickingFile,
                    allowedContentTypes: model.allowedContentTypes
                ) { result in
                    switch result {
                    case let .success(url):
                        model.filePickerSucceeded()
                        pickedFile = url
                    case let .failure(error):
                        model.filePickerFailed(error)
                    }
                }
        }
        .errorAlert($model.errorMessage)
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
        .onChange(of: nextRequest, initial: true) { _, id in
            if let id { openNextFile(id) }
        }
        .task(id: visibleResult) { [id = visibleResult] in
            guard let id else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            model.didPresent(id, visible: ready)
        }
        .task { await model.observeAccounts() }
        .task { await model.observeBatches() }
    }

    /// Одной готовности модели мало. Пользователь должен видеть активную вкладку.
    private var ready: Bool { isVisible && !isPickingFile && canReadFiles() }
    /// Для скрытого экрана подтверждение показа не создаётся.
    private var visibleResult: UUID? { ready ? model.resultID : nil }

    /// После возврата или разблокировки прерванное чтение начинается с того же запроса.
    private var nextRequest: UUID? {
        guard ready, pickedFile != nil || incomingFile != nil else { return nil }
        return model.idleID
    }

    /// Сброс и показ потребляют только голову очереди. Новое поступление не заменяет её.
    private func openNextFile(_ id: UUID) {
        Task {
            guard nextRequest == id, let url = pickedFile ?? incomingFile else { return }
            let source: ImportModel.FileSource = pickedFile == nil ? .openIn : .picker
            let file = source == .picker ? $pickedFile : $incomingFile
            await model.open(url, source: source, canRead: { ready }) {
                if file.wrappedValue == url { file.wrappedValue = nil }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .idle:
            SupportedBanksView(model: model, banks: banks) { isPickingFile = true }
        case .working:
            ProgressView("Читаю выписку…")
        case .choosingBank:
            List {
                Section {
                    ForEach(model.bankOptions) { option in
                        Button(option.name) {
                            Task { await model.choose(option) }
                        }
                    }
                } header: {
                    Text("Какого банка эта выписка?")
                } footer: {
                    Text("Банк не определился автоматически по содержимому файла.")
                }
            }
        case .preview:
            if let plan = model.plan {
                ImportPreviewView(model: model, plan: plan, fileName: model.fileName)
                    .task { await model.observePreviewCategories() }
                    .task(id: plan.batchID) { await model.checkAccountSelection(for: plan.batchID) }
            }
        case let .done(imported):
            ContentUnavailableView {
                Label("Импорт завершён", systemImage: "checkmark.circle")
            } description: {
                if let plan = model.plan, plan.onlyOpeningBalance {
                    Text("Начальный остаток изменён")
                    Text(plan.account.name)
                    Text(plan.account.openingBalance.formatted())
                } else {
                    Text("Добавлено операций: \(imported)")
                }
                if let plan = model.plan, !plan.excludedPostings.isEmpty {
                    Text("Пропущено по вашему выбору: \(plan.excludedPostings.count)")
                    Text(plan.account.name)
                }
            } actions: {
                if model.plan?.onlyPostingDecisions != true, model.plan?.onlyOpeningBalance != true,
                   let onReviewCategories {
                    Button("Разложить по категориям") {
                        model.reset()
                        onReviewCategories()
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button("Импортировать ещё") { model.reset() }
            }
        case let .failed(message, warnings):
            if warnings.isEmpty {
                ContentUnavailableView {
                    Label("Не получилось", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(message)
                } actions: {
                    retryButton
                }
            } else {
                List {
                    Section {
                        Text(message).font(.headline)
                        retryButton
                    }
                    ImportWarnings(warnings: warnings)
                }
            }
        }
    }

    /// Повтор доступен до списка ошибок, в том числе при крупном шрифте.
    @ViewBuilder
    private var retryButton: some View {
        if incomingFile != nil {
            Button("Импортировать ещё") { model.reset() }
        } else {
            Button("Выбрать другой файл") { isPickingFile = true }
        }
    }

    /// Даже без новых строк могут остаться изменения остатка, отмены холдов или решения по повторам.
    private var canFinishWithoutImport: Bool {
        model.target != .choose && !model.isPlanning && model.plan?.holdReview != nil
            && model.plan?.hasChanges == false
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        switch model.phase {
        case .preview where canFinishWithoutImport:
            ToolbarItem(placement: .primaryAction) {
                Button("Готово") {
                    guard canFinishWithoutImport else { return }
                    model.reset()
                }
                .accessibilityHint("Закрыть превью без импорта")
            }
        case .preview:
            ToolbarItem(placement: .cancellationAction) {
                Button("Отмена") { model.reset() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    Task { await model.confirm() }
                } label: {
                    if model.plan?.onlyOpeningBalance == true {
                        Text("Исправить")
                            .accessibilityLabel("Исправить остаток")
                    } else if model.plan?.onlyPostingDecisions == true {
                        Text("Сохранить выбор")
                    } else {
                        Text("Импортировать")
                    }
                }
                .disabled(!model.canConfirm)
            }
        case .choosingBank,
             .failed where model.hasIncomingRequest,
             .working where model.isPlanning:
            // Чтение и поиск пар можно прервать до записи в базу.
            ToolbarItem(placement: .cancellationAction) {
                Button("Отмена") { model.reset() }
            }
        default:
            ToolbarItem(placement: .primaryAction) {
                Button("Выбрать файл", systemImage: "doc.badge.plus") { isPickingFile = true }
                    .disabled(model.phase == .working)
            }
        }
    }
}

private struct SupportedBanksView: View {
    let model: ImportModel
    let banks: [BankInfo]
    let pickFile: () -> Void
    @State private var batchToRollback: ImportBatch?
    /// Счёт партии можно удалить вместе с откатом: проверяется при открытии диалога.
    @State private var canDeleteAccount = false

    var body: some View {
        List {
            Section {
                Button("Выбрать файл выписки", systemImage: "doc.badge.plus", action: pickFile)
            } footer: {
                if model.allowedContentTypes == [.pdf] {
                    Text("Выгрузите выписку в приложении или интернет-банке в PDF и выберите файл. Или нажмите «Поделиться» в приложении банка и откройте файл в MoneyTalks.")
                } else {
                    Text("Выгрузите выписку в приложении банка и поделитесь файлом с MoneyTalks.")
                }
            }
            if !model.batches.isEmpty {
                Section {
                    ForEach(model.batches) { batch in
                        BatchRow(batch: batch, accountName: model.accountName(for: batch))
                            .swipeActions {
                                Button("Отменить", systemImage: "arrow.uturn.backward", role: .destructive) {
                                    // Сначала проверка, потом диалог: открытый confirmationDialog не обязан
                                    // перерисовывать кнопки, а ответ для прошлой партии не попадёт в диалог новой.
                                    Task {
                                        canDeleteAccount = await model.canDeleteAccount(with: batch)
                                        batchToRollback = batch
                                    }
                                }
                            }
                    }
                } header: {
                    Text("История импорта")
                } footer: {
                    Text("Смахните запись влево, чтобы отменить изменения этого импорта.")
                }
            }
            Section("Поддерживаемые банки") {
                ForEach(banks, id: \.id) { bank in
                    Text(bank.displayName)
                }
            }
        }
        .confirmationDialog(
            "Отменить импорт?",
            isPresented: Binding(get: { batchToRollback != nil }, set: { if !$0 { batchToRollback = nil } }),
            titleVisibility: .visible,
            presenting: batchToRollback
        ) { batch in
            Button("Отменить импорт", role: .destructive) {
                Task { await model.rollback(batch) }
            }
            if canDeleteAccount {
                Button("Отменить и удалить счёт «\(model.accountName(for: batch))»", role: .destructive) {
                    Task { await model.rollback(batch, deleteAccount: true) }
                }
            }
        } message: { batch in
            if batch.isOpeningBalanceCorrection {
                Text("Если после этого импорта начальный остаток не меняли, вернётся прежняя сумма. Операции останутся на счёте.")
            } else if batch.transactionCount == 0, batch.duplicateCount > 0 {
                Text("При повторной загрузке «\(batch.fileName)» пропущенные платежи снова можно будет выбрать.")
            } else {
                Text("Операции из «\(batch.fileName)» (\(batch.transactionCount)) будут удалены. Переводы с операциями других выписок снимутся.")
            }
        }
    }
}

/// История показывает отдельное исправление остатка вместо счётчика с нулём операций.
private struct BatchRow: View {
    let batch: ImportBatch
    let accountName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(accountName)
            Text(batch.fileName)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            let result = batch.isOpeningBalanceCorrection
                ? Text("Начальный остаток изменён") : Text("операций: \(batch.transactionCount)")
            Text(batch.importedAt, format: .dateTime.day().month().year().hour().minute())
                + Text(" · ") + result
            if batch.duplicateCount > 0 {
                Text("Пропущено повторов: \(batch.duplicateCount)")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
    }
}

/// Список для превью и ошибки разбора. Одинаковые предупреждения из разных
/// мест документа должны оставаться отдельными строками в исходном порядке.
private struct ImportWarnings: View {
    let warnings: [ParseWarning]
    var offersHoldReview = false

    var body: some View {
        if !warnings.isEmpty {
            Section("Предупреждения") {
                ForEach(warnings.indices, id: \.self) { index in
                    let warning = warnings[index]
                    if offersHoldReview, warning.line == nil, case let .ambiguousHolds(count) = warning.reason {
                        Label("Чтобы не учесть платёж дважды, спорные строки (\(count)) пока не войдут в импорт. Проверьте доступные пары в разделе «Сверка с операциями в обработке».",
                              systemImage: "exclamationmark.triangle")
                            .foregroundStyle(FinanceTone.pending)
                    } else {
                        Label(warning.localizedMessage(), systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
    }
}

/// Показывает счёт, итоги, предупреждения, найденные переводы и операции.
/// При явной замене начального остатка показываем обе суммы у переключателя.
/// Покупка могла предшествовать выписке, которая учитывает её по проведению.
struct ImportPreviewView: View {
    let model: ImportModel
    let plan: ImportPlan
    let fileName: String
    @Environment(\.locale) private var locale

    /// При смене счёта старый план ещё виден до окончания пересчёта.
    private var holdReview: HoldReview? {
        guard model.target == .existing(plan.account.id),
              model.previousFileAccount == nil || model.previousFileAccount?.id == plan.account.id else { return nil }
        return plan.holdReview
    }

    private var deferredCount: Int {
        guard let holdReview else { return 0 }
        return holdReview.rows.count - holdReview.choices.count
    }

    var body: some View {
        let titles = PreviewAccountTitles(
            model.targetAccounts, proposed: model.proposedAccount, allAccounts: model.accounts,
            plan: model.target == .choose ? nil : plan, locale: locale
        )
        List {
            Section {
                LabeledContent("Банк", value: plan.bank.displayName)
                LabeledContent("Файл", value: fileName)
                if let period = plan.statement.period {
                    LabeledContent("Период") {
                        Text(period.start, format: .dateTime.day().month().year())
                            + Text(" – ")
                            + Text(period.end, format: .dateTime.day().month().year())
                    }
                }
                if let opening = plan.statement.openingBalance, let closing = plan.statement.closingBalance {
                    LabeledContent("Остаток") {
                        Text(opening.formatted()) + Text(" → ") + Text(closing.formatted())
                    }
                }
                if let batch = model.alreadyImported {
                    Label {
                        if model.previousFileAccount == nil {
                            Text("Файл уже загружен, но прежний счёт недоступен. При выборе другого счёта платежи могут повториться.")
                        } else if holdReview != nil {
                            Text("Этот файл уже импортирован \(batch.importedAt, format: .dateTime.day().month().year()). Проверьте выбор для платежей в обработке.")
                                .foregroundStyle(FinanceTone.pending)
                        } else {
                            Text("Этот файл уже импортирован \(batch.importedAt, format: .dateTime.day().month().year()). Повторные операции отсеются как дубли.")
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle")
                    }
                    .font(.footnote)
                    .foregroundStyle(.orange)
                }
                if plan.hasChanges && plan.updatesOpeningBalance && plan.proposedOpeningBalance == nil {
                    Text("Выписка начинается раньше операций счёта: начальный остаток счёта возьмётся из неё.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if plan.mayMissPeriod {
                    Text("Между концом выписки и первой операцией счёта больше недели. Если за это время были операции, остаток сойдётся после импорта недостающего периода.")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            Section("Счёт") {
                Picker("Счёт", selection: Binding(
                    get: { model.target },
                    set: { target in Task { await model.setTarget(target) } }
                )) {
                    if model.target == .choose {
                        Text("Выберите счёт").tag(ImportModel.Target.choose).disabled(true)
                    }
                    if let proposed = model.proposedAccount {
                        Text(titles[proposed]).tag(ImportModel.Target.new)
                    }
                    ForEach(titles.accounts) { account in
                        Text(titles[account]).tag(ImportModel.Target.existing(account.id))
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                if model.target == .choose {
                    Label("Выберите счёт из списка или создайте новый.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }

            if plan.statement.accountHint.source != nil {
                AccountHintSection(model: model, plan: plan, titles: titles)
            }

            if let holdReview {
                HoldReviewSection(model: model, review: holdReview, accountName: titles[plan.account])
            }
            if model.target != .choose { review(titles: titles) }
            ImportWarnings(warnings: plan.statement.warnings, offersHoldReview: deferredCount > 0)
            if model.target != .choose { operations(titles: titles) }
        }
        .task(id: model.postingQuery) { await model.observePostingMatches() }
    }

    /// Пропуски и итоги имеют смысл только после выбора получателя.
    /// Для прошлого файла и подтверждения берём те же подписи, что и в списке.
    @ViewBuilder private func review(titles: PreviewAccountTitles) -> some View {
        Group {
            if let previous = model.previousFileAccount, model.target != .existing(previous.id) {
                Section {
                    Text("Этот файл уже загружен на счёт «\(titles[previous])». Выберите его для повторного импорта.")
                    Button("Выбрать счёт «\(titles[previous])»") {
                        Task { await model.setTarget(.existing(previous.id)) }
                    }
                }
            } else if !model.overlaps.isEmpty {
                PostingReviewSections(model: model, plan: plan, titles: titles)
            }

            Section("Итог") {
                LabeledContent("Новых операций", value: plan.newTransactions.count, format: .number)
                if deferredCount > 0 {
                    LabeledContent("Отложено для сверки", value: deferredCount, format: .number)
                }
                if !plan.excludedPostings.isEmpty {
                    LabeledContent("Пропущено по вашему выбору", value: plan.excludedPostings.count, format: .number)
                    if plan.onlyPostingDecisions {
                        Text("Сохраним только выбор. Операции и остаток на счёте не изменятся.")
                            .font(.footnote)
                    }
                }
                if let review = model.postingMatches, review.possibleCount > model.postingSelection.count {
                    LabeledContent("Возможных повторов к добавлению",
                                   value: review.possibleCount - model.postingSelection.count, format: .number)
                        .foregroundStyle(.orange)
                }
                if let proposed = plan.proposedOpeningBalance, let original = plan.snapshot.account {
                    if plan.onlyOpeningBalance {
                        Text("Все операции уже на счёте. Можно исправить только начальный остаток.")
                            .font(.footnote)
                    }
                    Toggle(isOn: Binding(
                        get: { plan.updatesOpeningBalance },
                        set: { model.setOpeningBalanceFromStatement($0) }
                    )) {
                        Text("Заменить начальный остаток")
                        Text(original.openingBalance.formatted()) + Text(" → ") + Text(proposed.formatted())
                    }
                    .disabled(model.isPlanning)
                }
                if plan.newHoldCount > 0 {
                    LabeledContent("Из них в обработке", value: plan.newHoldCount, format: .number)
                }
                if plan.duplicates > 0 {
                    LabeledContent("Уже импортированы раньше", value: plan.duplicates, format: .number)
                }
                if !plan.replacedHolds.isEmpty {
                    LabeledContent("Проведены операции в обработке", value: plan.replacedHolds.count, format: .number)
                }
                if !plan.cancelledHolds.isEmpty {
                    LabeledContent("Отменены банком из обработки", value: plan.cancelledHolds.count, format: .number)
                }
                let transfers = plan.links.filter { $0.kind == .transfer && !$0.isExcluded }.count
                if transfers > 0 {
                    LabeledContent("Переводы между своими счетами", value: transfers, format: .number)
                }
                let cash = plan.links.filter { $0.kind == .cash && !$0.isExcluded }.count
                if cash > 0 {
                    LabeledContent("Снятие наличных", value: cash, format: .number)
                }
            }

            if !model.overlaps.isEmpty, model.previousFileAccount == nil || model.previousFileAccount?.id == plan.account.id {
                Section {
                    Toggle(isOn: Binding(
                        get: { model.overlapAccepted },
                        set: { model.overlapAccepted = $0 }
                    )) {
                        if plan.isNewAccount {
                            Text("Это другой счёт. Создать новый счёт «\(plan.account.name)»")
                        } else {
                            Text("Я проверил платежи и подтверждаю итог для счёта «\(titles[plan.account])»")
                        }
                    }
                    .disabled(model.isPlanning || (model.postingQuery != nil && model.postingMatches == nil))
                }
            }
        }
    }

    /// До явного выбора счёта не показываем временный расчёт для нового счёта.
    /// Для переводов используем те же подписи, что и при выборе получателя.
    @ViewBuilder private func operations(titles: PreviewAccountTitles) -> some View {
        Group {
            if !plan.links.isEmpty {
                Section {
                    ForEach(plan.links) { link in
                        Toggle(isOn: Binding(
                            get: { !link.isExcluded },
                            set: { included in Task { await model.setIncluded(included, link: link) } }
                        )) {
                            LinkRow(link: link, titles: titles)
                        }
                    }
                } header: {
                    Text("Переводы и наличные")
                } footer: {
                    Text("Не попадают в доходы и расходы. Снимите отметку, если это не перевод.")
                }
            }

            if !plan.newTransactions.isEmpty {
                // Две одинаковые покупки должны различаться и при выборе категории после сверки.
                let positions = Dictionary(uniqueKeysWithValues: (holdReview?.rows ?? []).map { ($0.id, $0.position) })
                Section("Операции") {
                    ForEach(plan.newTransactions) { transaction in
                        PreviewRow(model: model, transaction: transaction, position: positions[transaction.id])
                    }
                }
            }
        }
    }
}

private struct LinkRow: View {
    let link: ImportLink
    let titles: PreviewAccountTitles

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            (link.kind == .cash ? Text("Снятие наличных") : Text("Перевод"))
                .font(.subheadline.weight(.semibold))
            Text(titles.title(for: link))
                .font(.caption)
            HStack {
                Text(link.outgoing.bookedAt, format: .dateTime.day().month())
                MoneyText(link.outgoing.amount.absolute)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

private struct PreviewRow: View {
    @Environment(\.timeZone) private var timeZone
    let model: ImportModel
    let transaction: FinanceTransaction
    let position: Int?

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                if let position {
                    Text("Строка \(position)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    MoneyText(transaction.amount)
                }
                Text(transaction.merchantRaw)
                    .lineLimit(position == nil ? 2 : nil)
                HStack(spacing: 6) {
                    Text(transaction.bookedAt, format: .dateTime.day().month())
                        .environment(\.timeZone, position == nil ? timeZone : ExchangeRateKey.minsk)
                    if transaction.kind == .transfer {
                        Text("перевод")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if transaction.kind != .transfer {
                    categoryMenu
                        .disabled(model.isPlanning)
                }
            }
            if position == nil {
                Spacer()
                MoneyText(transaction.amount)
            }
        }
    }

    private var categoryMenu: some View {
        let name = model.categories.category(for: transaction)?.displayName ?? String(localized: "Без категории")
        let indicator = PreviewCategories.indicator(for: transaction)
        return Menu {
            Button("Без категории") { model.setCategory(nil, for: transaction.id) }
            ForEach(model.categories.options(for: transaction.kind), id: \.category.id) { item in
                Button {
                    model.setCategory(item.category.id, for: transaction.id)
                } label: {
                    CategoryPickerLabel(category: item.category, depth: item.depth)
                }
            }
        } label: {
            HStack(spacing: 4) {
                if let symbol = indicator.symbol {
                    Image(systemName: symbol)
                }
                Text(name)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .font(.subheadline)
        .accessibilityLabel(Text(indicator.label))
        .accessibilityValue(Text(name))
    }
}
