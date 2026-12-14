import Categorization
import DesignSystem
import Domain
import SwiftUI

/// Анкета «что это за место?»: по карточке на мерчанта, ответ в одно касание.
///
/// Очередь фиксируется при открытии, чтобы карточки не прыгали, пока ответы сохраняются.
/// Каждый ответ по мерчанту сохраняется сразу как правило «всегда так»: анкету можно закрыть
/// в любой момент, сделанное не теряется.
struct QuickReviewView: View {
    @Environment(\.dismiss) private var dismiss
    let model: TransactionsViewModel
    @AppStorage("quickReview.introSeen") private var introSeen = false
    @State private var steps: [Step]?
    @State private var index = 0
    @State private var startShare: Double?
    @State private var chips: [FinanceCategory] = []
    @State private var pickingCategoryFor: Step?
    /// Канал, для которого ждём подтверждения «Переводы на свои карты».
    @State private var confirmingTransfers: QuickReview.ChannelGroup?

    @State private var choosingRows = false
    @State private var selectedRows: Set<FinanceTransaction.ID> = []
    @State private var saving = false

    private var review: UncategorizedViewModel { model.review }

    enum Step: Identifiable {
        case channel(QuickReview.ChannelGroup)
        case merchant(UncategorizedReview.Group)

        var id: String {
            switch self {
            case .channel(let channel):
                return "channel-\(channel.id)"
            case .merchant(let group):
                return "merchant-\(group.snoozeKey ?? group.title)"
            }
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if !introSeen {
                    intro
                } else if steps == nil {
                    ProgressView()
                } else if let steps, index < steps.count {
                    VStack(alignment: .leading, spacing: 16) {
                        ProgressView(value: Double(index), total: Double(steps.count))
                        Text("\(index + 1) из \(steps.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ScrollView {
                            card(for: steps[index])
                        }
                    }
                    .padding()
                    .disabled(saving)
                } else {
                    done
                }
            }
            .navigationTitle("Разбор трат")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }.disabled(saving)
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .onAppear(perform: start)
        .onChange(of: review.isLoaded) { start() }
        .onChange(of: index) { updateChips() }
        .sheet(item: $pickingCategoryFor) { step in
            CategoryListSheet(categories: model.pickerCategories(isExpense: true)) { categoryID in
                answer(step, with: categoryID)
            }
        }
        .confirmationDialog(
            "Это переводы на свои карты?",
            isPresented: Binding(get: { confirmingTransfers != nil }, set: { if !$0 { confirmingTransfers = nil } }),
            titleVisibility: .visible,
            presenting: confirmingTransfers
        ) { channel in
            Button("Да, это переводы") {
                persist { await review.markAsTransfers(channel) }
            }
            Button("Отмена", role: .cancel) {}
        } message: { channel in
            Text(review.transfersSummary(channel))
        }
        .errorAlert(Binding(get: { review.errorMessage }, set: { review.errorMessage = $0 }))
    }

    // MARK: - Экраны

    private var intro: some View {
        ContentUnavailableView {
            Label("Разложим траты по категориям", systemImage: "square.grid.2x2")
        } description: {
            Text("Выбери категории для покупок. MoneyTalks запомнит твои ответы и переспросит, если данные банков расходятся. Всё остаётся на телефоне.")
        } actions: {
            Button("Начать") { introSeen = true }
                .buttonStyle(.borderedProminent)
        }
    }

    private var done: some View {
        ContentUnavailableView {
            Label(
                review.count == 0 ? String(localized: "Всё разложено") : String(localized: "Готово"),
                systemImage: "checkmark.circle"
            )
        } description: {
            if let share = review.progress?.categorizedShare {
                if let startShare, startShare < share {
                    Text("Разобрано \(percent(share)) трат, было \(percent(startShare)).")
                } else {
                    Text("Разобрано \(percent(share)) трат.")
                }
            }
            if review.count > 0 {
                Text("Без категории осталось операций: \(review.count)")
            }
        } actions: {
            Button("Готово") { dismiss() }
                .buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder
    private func card(for step: Step) -> some View {
        switch step {
        case .merchant(let group):
            VStack(alignment: .leading, spacing: 16) {
                header(title: group.merchantKey?.capitalized ?? group.title, count: group.transactions.count, totals: group.totals)
                if let conflict = group.conflict {
                    MerchantConflictNotice(group: group, model: model, conflict: conflict)
                }
                samples(group.transactions)
                Text(FinanceCategory.Kind.expense.ruleScope(group.transactions.count))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("Что это за место?")
                    .font(.headline)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150))], spacing: 8) {
                    ForEach(chips) { category in
                        Button {
                            answer(step, with: category.id)
                        } label: {
                            Label(category.displayName, systemImage: category.systemImage)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                Button("Другая категория…") { pickingCategoryFor = step }
                Button("Не знаю") {
                    review.snooze(group)
                    next()
                }
                .foregroundStyle(.secondary)
                Text("Ответ запомнится для следующих выписок.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        case .channel(let channel):
            VStack(alignment: .leading, spacing: 16) {
                header(title: channel.title, count: channel.transactions.count, totals: channel.totals)
                Text("Банк указал только канал платежа. Ответ изменит текущие операции. Для будущих платежей правило не создаётся.")
                if choosingRows {
                    LazyVStack(alignment: .leading) {
                        ForEach(channel.transactions) { item in
                            Toggle(isOn: Binding(
                                get: { selectedRows.contains(item.id) },
                                set: { on in
                                    if on { selectedRows.insert(item.id) } else { selectedRows.remove(item.id) }
                                }
                            )) { paymentRow(item) }
                        }
                    }
                } else {
                    ForEach(channel.transactions.prefix(2)) { item in paymentRow(item) }
                    Button("Разные — выбрать операции") { choosingRows = true }
                }
                if let target = choosingRows ? channel.selecting(selectedRows) : channel {
                    if choosingRows {
                        header(title: String(localized: "Выбрано"), count: target.transactions.count, totals: target.totals)
                    }
                    channelActions(target)
                }
                Button("Пропустить") { next() }
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func paymentRow(_ item: FinanceTransaction) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(item.bookedAt, format: .dateTime.day().month().year().hour().minute())
                Spacer()
                MoneyText(item.amount)
            }
            if let account = model.account(for: item) {
                Text(account.name).font(.subheadline)
            }
            Text(item.merchantRaw)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func channelActions(_ target: QuickReview.ChannelGroup) -> some View {
        Button {
            confirmingTransfers = target
        } label: {
            VStack(alignment: .leading) {
                Text("Переводы на свои карты")
                Text("Не попадут в доходы и расходы")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
        if let people = transfersToPeople {
            Button {
                answer(.channel(target), with: people.id)
            } label: {
                VStack(alignment: .leading) {
                    Text("Переводы другим людям")
                    Text("Расход в категории «\(people.displayName)»")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.bordered)
        }
        Button {
            pickingCategoryFor = .channel(target)
        } label: {
            VStack(alignment: .leading) {
                Text("Оплата или что-то одно")
                Text("Назначить категорию")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.bordered)
    }

    private func header(title: String, count: Int, totals: [Money]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.title2.bold())
            HStack {
                Text("Операций: \(count)")
                Spacer()
                ForEach(totals, id: \.currency) { total in
                    MoneyText(total)
                }
            }
            .foregroundStyle(.secondary)
        }
    }

    /// Строки из выписки: город и точка часто подсказывают, что это за место.
    private func samples(_ transactions: [FinanceTransaction]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(transactions.prefix(2)) { transaction in
                Text(transaction.merchantRaw)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    // MARK: - Действия

    private func start() {
        guard steps == nil, review.isLoaded else { return }
        startShare = review.progress?.categorizedShare
        steps = Array((review.channels.map(Step.channel) + review.quickQueue().map(Step.merchant)).prefix(QuickReview.defaultLimit))
        updateChips()
    }

    private func answer(_ step: Step, with categoryID: FinanceCategory.ID) {
        persist {
            switch step {
            case .merchant(let group):
                return await review.assign(group, to: categoryID, always: true)
            case .channel(let channel):
                return await review.assign(channel, to: categoryID)
            }
        }
    }

    private func persist(_ action: @escaping @MainActor () async -> Bool) {
        guard !saving else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            if await action() { next() }
        }
    }

    private func next() {
        choosingRows = false
        selectedRows.removeAll()
        index += 1
    }

    private func updateChips() {
        guard let steps, index < steps.count, case .merchant(let group) = steps[index] else {
            chips = []
            return
        }
        let allowed = model.pickerCategories(isExpense: group.isExpense).map(\.category)
        let ids = review.suggestions(for: group, categories: allowed)
        chips = ids.compactMap { id in allowed.first { $0.id == id } }
    }

    /// Системная категория «Переводы людям», если она видна: ответ для платежей через приложение банка.
    private var transfersToPeople: FinanceCategory? {
        let id = FinanceCategory.systemID(for: "transfers_people")
        return model.pickerCategories(isExpense: true).map(\.category).first { $0.id == id }
    }

    private func percent(_ share: Double) -> String {
        share.formatted(.percent.precision(.fractionLength(0)))
    }
}

/// Полный список категорий для «Другая категория…».
private struct CategoryListSheet: View {
    @Environment(\.dismiss) private var dismiss
    let categories: [(category: FinanceCategory, depth: Int)]
    let onPick: (FinanceCategory.ID) -> Void

    var body: some View {
        NavigationStack {
            List(categories, id: \.category.id) { item in
                Button {
                    onPick(item.category.id)
                    dismiss()
                } label: {
                    CategoryPickerLabel(category: item.category, depth: item.depth)
                        .foregroundStyle(.primary)
                }
            }
            .navigationTitle("Категория")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
            }
        }
    }
}
