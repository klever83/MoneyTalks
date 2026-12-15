import Categorization
import DesignSystem
import Domain
import SwiftUI

/// Ни одна строка не выбрана заранее. В режиме «Разные» у каждого платежа свой
/// черновик ответа, а у всей карточки одна кнопка сохранения.
struct QuickReviewChannelCard: View {
    private typealias Answer = QuickReview.ChannelAnswer
    private typealias Answers = [FinanceTransaction.ID: Answer]

    let model: TransactionsViewModel
    let session: QuickReviewSession
    let channel: QuickReview.ChannelGroup
    let questionID: String

    @State private var mixed = false
    @State private var order: QuickReview.ChannelGroup.PaymentOrder = .newest
    @State private var selected: Set<FinanceTransaction.ID> = []
    @State private var answers: Answers = [:]
    @State private var pickingCategory = false
    @State private var categoryRow: FinanceTransaction.ID?
    @State private var picked: FinanceCategory.ID?
    @State private var confirmation: Confirmation?

    private struct Confirmation {
        let own: QuickReview.ChannelGroup
        let answers: Answers
    }

    private var categories: [(category: FinanceCategory, depth: Int)] {
        model.pickerCategories(isExpense: true)
    }

    var body: some View {
        let marked = channel.selecting(mixed ? Set(answers.keys) : selected)
        VStack(spacing: 12) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ReviewHeader(title: channel.title, count: channel.transactions.count, totals: channel.currencyTotals)
                    Text("Отметь нужные платежи. Ответы не повлияют на следующие выписки. Деньги другим людям считаем расходом.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if channel.transactions.count > 1 {
                        Picker("Как разобрать платежи", selection: $mixed) {
                            Text("Один ответ").tag(false)
                            Text("Разные").tag(true)
                        }
                        .pickerStyle(.segmented)
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                sortPicker
                                Spacer()
                                selectionButton
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            VStack(alignment: .leading, spacing: 10) {
                                sortPicker
                                selectionButton
                            }
                        }
                        .font(.subheadline)
                        if order == .largest, channel.currencyTotals.count > 1 {
                            Text("Платежи сгруппированы по валюте. В каждой валюте сначала крупные суммы.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(channel.payments(in: order)) { item in
                        Divider()
                        if mixed {
                            paymentRow(item)
                            Menu {
                                actions(for: item.id)
                                if answers[item.id] != nil {
                                    Button("Снять отметку") { answers[item.id] = nil }
                                }
                            } label: {
                                Label(answerTitle(item.id), systemImage: answers[item.id] == nil ? "circle" : "checkmark.circle.fill")
                            }
                        } else {
                            Toggle(isOn: Binding(
                                get: { selected.contains(item.id) },
                                set: { on in
                                    if on { selected.insert(item.id) } else { selected.remove(item.id) }
                                }
                            )) { paymentRow(item) }
                        }
                    }
                }
            }
            Divider()
            if let marked {
                Text("Выбрано \(marked.transactions.count) из \(channel.transactions.count)")
                    .font(.subheadline.bold())
                Text(marked.currencyTotals.map(\.reviewAmount).joined(separator: " · "))
                    .font(.subheadline.monospacedDigit())
            } else {
                Text("Отметь платежи для разбора.")
                    .foregroundStyle(.secondary)
            }
            if mixed {
                Button("Сохранить") { submit(answers) }
                    .buttonStyle(.borderedProminent)
                    .disabled(marked == nil)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack { actions(for: nil) }
                    Menu("Выбрать ответ") { actions(for: nil) }
                }
                .font(.subheadline)
                .buttonStyle(.bordered)
                .disabled(marked == nil)
            }
            Button("Пропустить") { session.skip(questionID) }
                .foregroundStyle(.secondary)
        }
        .onChange(of: channel.transactions) { previous, current in
            // Состав канала мог сократиться, пока открыто подтверждение.
            // Не отправляем старую сумму и сохраняем выбор по неизменным строкам.
            let live = Set(current)
            let changed = Set(previous.filter { !live.contains($0) }.map(\.id))
            guard !changed.isEmpty else { return }
            selected.subtract(changed)
            answers = answers.filter { !changed.contains($0.key) }
            if let confirmation, !changed.isDisjoint(with: confirmation.answers.keys) {
                self.confirmation = nil
            }
            if pickingCategory {
                picked = nil
                pickingCategory = false
            }
        }
        .sheet(isPresented: $pickingCategory, onDismiss: {
            guard let categoryID = picked else { return }
            picked = nil
            choose(.expense(categoryID), row: categoryRow)
        }) {
            CategoryListSheet(categories: categories) { picked = $0 }
        }
        .confirmationDialog(
            "Подтвердить переводы на свои счета?",
            isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            titleVisibility: .visible,
            presenting: confirmation
        ) { choice in
            Button("Сохранить") { save(choice.answers) }
            Button("Отмена", role: .cancel) {}
        } message: { choice in
            Text(session.review.transfersSummary(choice.own))
        }
    }

    private var sortPicker: some View {
        Picker("Порядок платежей", selection: $order) {
            Text("Сначала новые").tag(QuickReview.ChannelGroup.PaymentOrder.newest)
            Text("Сначала крупные").tag(QuickReview.ChannelGroup.PaymentOrder.largest)
        }
        .pickerStyle(.menu)
    }

    @ViewBuilder
    private var selectionButton: some View {
        if !mixed {
            if selected.count == channel.transactions.count {
                Button("Снять отметки") { selected.removeAll() }
            } else {
                Button("Отметить все") { selected = Set(channel.transactions.map(\.id)) }
            }
        }
    }

    private func paymentRow(_ item: FinanceTransaction) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(item.amount.reviewAmount).font(.headline.monospacedDigit())
            Text(item.bookedAt, format: .dateTime.day().month().year().hour().minute())
            if item.isPending { Text("В обработке").foregroundStyle(.orange) }
            if let account = model.account(for: item) { Text(account.name) }
            Text(item.merchantRaw)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .font(.subheadline)
    }

    @ViewBuilder
    private func actions(for row: FinanceTransaction.ID?) -> some View {
        Button("На свои счета") { choose(.ownTransfer, row: row) }
        let people = FinanceCategory.systemID(for: "transfers_people")
        if categories.contains(where: { $0.category.id == people }) {
            Button("Другим людям") { choose(.expense(people), row: row) }
        }
        Button("Оплата") {
            categoryRow = row
            pickingCategory = true
        }
        .disabled(categories.isEmpty)
    }

    private func answerTitle(_ id: FinanceTransaction.ID) -> String {
        switch answers[id] {
        case .ownTransfer: String(localized: "На свои счета")
        case .expense(let categoryID):
            categories.first { $0.category.id == categoryID }?.category.displayName ?? String(localized: "Категория")
        case nil: String(localized: "Выбрать ответ")
        }
    }

    /// В режиме одного ответа берём только явный выбор пользователя, даже если на экране одна строка.
    private func choose(_ answer: Answer, row: FinanceTransaction.ID?) {
        if let row {
            answers[row] = answer
        } else {
            submit(Dictionary(uniqueKeysWithValues: selected.map { ($0, answer) }))
        }
    }

    /// На подтверждение выносим только суммы своих переводов. В запись пойдёт весь отмеченный набор.
    private func submit(_ choices: Answers) {
        let ids = Set(choices.compactMap { $0.value == .ownTransfer ? $0.key : nil })
        if let own = channel.selecting(ids) {
            confirmation = Confirmation(own: own, answers: choices)
        } else {
            save(choices)
        }
    }

    private func save(_ choices: Answers) {
        Task { await session.answerChannel(questionID, answers: choices) }
    }
}
