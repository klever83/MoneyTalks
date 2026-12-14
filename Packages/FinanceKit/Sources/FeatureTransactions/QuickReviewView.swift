import Categorization
import DesignSystem
import Domain
import SwiftUI

/// Анкета «что это за место?»: по карточке на мерчанта, ответ в одно касание.
///
/// При открытии фиксируются порядок и состав вопросов. Причина конфликта
/// и подсказки относятся к текущему снимку операций и правил.
/// Каждый ответ по мерчанту сохраняется сразу как правило «всегда так»: анкету можно закрыть
/// в любой момент, сделанное не теряется.
struct QuickReviewView: View {
    @Environment(\.dismiss) private var dismiss
    let model: TransactionsViewModel
    @AppStorage("quickReview.introSeen") private var introSeen = false
    @State private var queue: Queue?
    @State private var index = 0
    @State private var startShare: Double?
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

    /// Очередь хранит только ссылки на операции. У одного мерчанта может быть
    /// несколько вопросов, а после ответа тип группы и причина конфликта могут
    /// измениться. Ищем карточку по составу, сохраняя пропуски и лимит сеанса.
    @MainActor
    struct Queue {
        private enum Slot {
            case channel(String, Set<FinanceTransaction.ID>)
            case merchant(String, Set<FinanceTransaction.ID>)
        }

        private let slots: [Slot]
        var count: Int { slots.count }

        init(_ review: UncategorizedViewModel) {
            let channels = review.channels.prefix(QuickReview.defaultLimit).map {
                Slot.channel($0.id, Set($0.transactions.map(\.id)))
            }
            let merchants = review.quickQueue().prefix(QuickReview.defaultLimit - channels.count).compactMap { group -> Slot? in
                guard let key = group.merchantKey else { return nil }
                return .merchant(key, Set(group.transactions.map(\.id)))
            }
            slots = channels + merchants
        }

        /// Уже разобранные вопросы пропускаем. Если состав группы изменился,
        /// оставляем её на следующий сеанс, чтобы в ответ не вошли новые строки
        /// или платежи из пропущенной карточки. У канала разрешён явный поднабор.
        func current(from index: Int, in review: UncategorizedViewModel) -> (position: Int, step: Step)? {
            for position in slots.indices.dropFirst(index) {
                switch slots[position] {
                case .channel(let id, let ids):
                    if let channel = review.channels.first(where: { $0.id == id })?.selecting(ids) {
                        return (position, .channel(channel))
                    }
                case .merchant(let key, let ids):
                    if let group = review.groups.first(where: {
                        $0.isExpense && $0.merchantKey == key && $0.transactions.count == ids.count
                            && $0.transactions.allSatisfy { ids.contains($0.id) }
                    }) {
                        return (position, .merchant(group))
                    }
                }
            }
            return nil
        }
    }

    private var current: (position: Int, step: Step)? {
        queue?.current(from: index, in: review)
    }

    var body: some View {
        NavigationStack {
            Group {
                if !introSeen {
                    intro
                } else if queue == nil {
                    ProgressView()
                } else if let queue, let current {
                    VStack(alignment: .leading, spacing: 16) {
                        ProgressView(value: Double(current.position), total: Double(queue.count))
                        Text("\(current.position + 1) из \(queue.count)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ScrollView {
                            card(for: current.step, at: current.position)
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
        .onChange(of: current?.position) {
            choosingRows = false
            selectedRows.removeAll()
        }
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
                persist(.channel(channel)) { await review.markAsTransfers(channel) }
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
    private func card(for step: Step, at position: Int) -> some View {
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
                    ForEach(chips(for: group)) { category in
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
                    index = position + 1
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
                Button("Пропустить") { index = position + 1 }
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
        guard queue == nil, review.isLoaded else { return }
        startShare = review.progress?.categorizedShare
        queue = Queue(review)
    }

    private func answer(_ step: Step, with categoryID: FinanceCategory.ID) {
        persist(step) {
            switch step {
            case .merchant(let group):
                return await review.assign(group, to: categoryID, always: true)
            case .channel(let channel):
                return await review.assign(channel, to: categoryID)
            }
        }
    }

    /// Успешная запись может убрать вопрос из модели ещё до возврата из await.
    /// Продвигаемся от исходной позиции, чтобы не перескочить следующую карточку.
    private func persist(_ step: Step, _ action: @escaping @MainActor () async -> Bool) {
        guard !saving, let current, current.step.id == step.id else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            if await action() { index = current.position + 1 }
        }
    }

    private func chips(for group: UncategorizedReview.Group) -> [FinanceCategory] {
        let allowed = model.pickerCategories(isExpense: group.isExpense).map(\.category)
        let ids = review.suggestions(for: group, categories: allowed)
        return ids.compactMap { id in allowed.first { $0.id == id } }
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
