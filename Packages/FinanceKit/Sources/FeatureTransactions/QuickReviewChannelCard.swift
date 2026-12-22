import Categorization
import DesignSystem
import Domain
import SwiftUI

/// Состав вопроса и порядок показа не зависят от отметок. При каждом нажатии
/// на строку не нужно заново группировать и сортировать всю историю.
struct QuickReviewChannelCard: View {
    let model: TransactionsViewModel
    let session: QuickReviewSession
    let channel: QuickReview.ChannelGroup
    let questionID: String
    @State private var order: QuickReview.ChannelGroup.PaymentOrder = .newest

    var body: some View {
        if let available = channel.unchanged(in: session.review.channels) {
            ChannelPaymentForm(
                model: model, session: session, channel: available, questionID: questionID,
                initialCount: channel.transactions.count, accountTitles: ChannelAccountTitles(model.accounts),
                list: available.paymentList(in: order), order: $order
            )
        } else {
            Text("Операции изменились. Откройте список заново.")
            Button("Пропустить") {
                if session.current?.id == questionID { session.skip() }
            }
        }
    }
}

/// Ни одна строка не выбрана заранее. В режиме «Разные» у каждого платежа свой
/// черновик ответа, а у всей карточки одна кнопка сохранения.
private struct ChannelPaymentForm: View {
    private typealias Answer = QuickReview.ChannelAnswer
    private typealias Answers = ChannelPaymentReply.Answers

    let model: TransactionsViewModel
    let session: QuickReviewSession
    let channel: QuickReview.ChannelGroup
    let questionID: String
    let initialCount: Int
    let accountTitles: ChannelAccountTitles
    let list: QuickReview.ChannelGroup.PaymentList
    @Binding var order: QuickReview.ChannelGroup.PaymentOrder

    @Environment(\.dynamicTypeSize) private var size
    @State private var mixed = false
    @State private var selected: Set<FinanceTransaction.ID> = []
    @State private var answers: Answers = [:]
    @State private var categoryTarget: ChannelAnswerTarget?
    @State private var confirmation: ChannelPaymentReply?

    private var categories: [(category: FinanceCategory, depth: Int)] {
        model.pickerCategories(isExpense: true)
    }

    var body: some View {
        let marked = channel.selecting(mixed ? Set(answers.keys) : selected)
        VStack(spacing: 12) {
            if session.month != nil, let item = channel.transactions.first {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        paymentRow(item)
                        Text("Кому ушли деньги?").font(.headline)
                        actions(for: .selection([item.id]))
                        Text("Ответ касается только этого платежа.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                groupForm(marked: marked)
            }
            Button("Пропустить") { session.skip() }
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
            if categoryTarget?.isAffected(by: changed) == true { categoryTarget = nil }
        }
        .sheet(item: $categoryTarget) { target in
            CategoryListSheet(categories: categories) { category in
                guard categoryTarget == target else { return }
                choose(.expense(category), for: target)
            }
        }
        .confirmationDialog(
            "Подтвердить переводы на свои счета?",
            isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            titleVisibility: .visible,
            presenting: confirmation
        ) { choice in
            Button("Сохранить") { save(choice) }
            Button("Отмена", role: .cancel) {}
        } message: { choice in
            if let own = choice.own { Text(session.review.transfersSummary(own)) }
        }
    }

    @ViewBuilder
    private func groupForm(marked: QuickReview.ChannelGroup?) -> some View {
        GeometryReader { space in
            VStack(spacing: 12) {
                ScrollView { rows }
                Divider()
                ChannelPaymentSummary(
                    marked: marked, count: channel.transactions.count, availableHeight: space.size.height
                )
            }
        }
        if mixed {
            Button("Сохранить") { submit(answers) }
                .buttonStyle(.borderedProminent)
                .disabled(marked == nil)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack { actions(for: .selection(selected)) }.fixedSize()
                Menu("Выбрать ответ") { actions(for: .selection(selected)) }
            }
            .font(.subheadline)
            .buttonStyle(.bordered)
            .disabled(marked == nil)
        }
    }

    private var rows: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            ReviewHeader(title: channel.title, count: channel.transactions.count, totals: channel.currencyTotals)
            Text("Отметь нужные платежи. Ответы не повлияют на следующие выписки. Деньги другим людям считаем расходом.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if channel.transactions.count != initialCount {
                Text("Часть платежей изменилась. Открой разбор заново, чтобы увидеть обновлённый список.")
                    .font(.subheadline)
            }
            if initialCount > 1 { controls }
            ForEach(list.transactions) { item in
                VStack(alignment: .leading, spacing: 8) {
                    Divider()
                    if let group = list.groups[item.id] {
                        ChannelPaymentGroupHeader(
                            group: group, amount: item.amount, account: accountTitles[item.accountID],
                            selection: mixed ? nil : $selected
                        )
                    } else if list.firstSingle == item.id {
                        Text("Остальные платежи")
                            .font(.headline)
                            .accessibilityAddTraits(.isHeader)
                    }
                    payment(item)
                }
            }
        }
    }

    @ViewBuilder
    private var controls: some View {
        let mode = Picker("Как разобрать платежи", selection: $mixed) {
            Text("Один ответ").tag(false)
            Text("Разные").tag(true)
        }
        if size.isAccessibilitySize {
            mode.pickerStyle(.menu)
        } else {
            mode.pickerStyle(.segmented)
        }
        Group {
            if !mixed, order != .frequent {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        sortPicker.fixedSize()
                        Spacer(minLength: 20)
                        selectionButton.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        sortPicker
                        selectionButton
                    }
                }
            } else {
                sortPicker
            }
        }
        .font(.subheadline)
        Group {
            if order == .largest, channel.currencyTotals.count > 1 {
                Text("Платежи сгруппированы по валюте. В каждой валюте сначала крупные суммы.")
            } else if order == .frequent {
                if list.groups.isEmpty {
                    Text("На каждом счёте все суммы разные.")
                } else {
                    Text("У платежей на одну сумму могут быть разные получатели. Проверь счёт и даты перед выбором.")
                }
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }

    private var sortPicker: some View {
        Menu {
            Picker("Порядок платежей", selection: $order) {
                ForEach(QuickReview.ChannelGroup.PaymentOrder.allCases, id: \.self) { option in
                    option.title.tag(option)
                }
            }
        } label: {
            Label { order.title } icon: { Image(systemName: "arrow.up.arrow.down") }
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 44)
        }
        .accessibilityLabel("Порядок платежей")
        .accessibilityValue(order.title)
    }

    @ViewBuilder
    private var selectionButton: some View {
        if selected.count == channel.transactions.count {
            Button("Снять отметки") { selected.removeAll() }
        } else {
            Button("Отметить все") { selected = Set(channel.transactions.map(\.id)) }
        }
    }

    @ViewBuilder
    private func payment(_ item: FinanceTransaction) -> some View {
        if mixed {
            paymentRow(item)
            Menu {
                actions(for: .row(item.id))
                if answers[item.id] != nil {
                    Button("Снять отметку") { answers[item.id] = nil }
                }
            } label: {
                Label(answerTitle(item.id), systemImage: answers[item.id] == nil ? "circle" : "checkmark.circle.fill")
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 44)
            }
            .accessibilityValue(Text(verbatim: accountTitles[item.accountID] ?? ""))
        } else {
            Toggle(isOn: Binding(
                get: { selected.contains(item.id) },
                set: { on in
                    if on { selected.insert(item.id) } else { selected.remove(item.id) }
                }
            )) { paymentRow(item) }
        }
    }

    private func paymentRow(_ item: FinanceTransaction) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(item.amount.reviewAmount).font(.headline.monospacedDigit())
            Text(item.bookedAt, format: Date.FormatStyle(timeZone: ExchangeRateKey.minsk).day().month().year().hour().minute())
            if item.isPending { Text("В обработке").foregroundStyle(.orange) }
            if let title = accountTitles[item.accountID] { Text(verbatim: title) }
            Text(item.merchantRaw)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .font(.subheadline)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func actions(for target: ChannelAnswerTarget) -> some View {
        Button("На свои счета") { choose(.ownTransfer, for: target) }
        let people = FinanceCategory.systemID(for: "transfers_people")
        if categories.contains(where: { $0.category.id == people }) {
            Button("Другим людям") { choose(.expense(people), for: target) }
        }
        Button("Оплата") { categoryTarget = target }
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
    private func choose(_ answer: Answer, for target: ChannelAnswerTarget) {
        switch target {
        case .row(let id):
            answers[id] = answer
        case .selection(let ids):
            submit(Dictionary(uniqueKeysWithValues: ids.map { ($0, answer) }))
        }
    }

    private func submit(_ choices: Answers) {
        guard let reply = ChannelPaymentReply(choices, in: channel) else { return }
        if reply.own != nil {
            confirmation = reply
        } else {
            save(reply)
        }
    }

    private func save(_ reply: ChannelPaymentReply) {
        Task { await reply.save(in: session, questionID: questionID) }
    }
}

/// Сначала ограничиваем высоту длинного итога, затем запрашиваем его естественную
/// высоту. Так короткая строка не растягивается до предела при первом показе.
struct ChannelPaymentSummary: View {
    let marked: QuickReview.ChannelGroup?
    let count: Int
    let availableHeight: CGFloat

    var body: some View {
        ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }
                .scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxHeight: availableHeight * 0.4)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var content: some View {
        VStack(spacing: 6) {
            if let marked {
                Text("Выбрано \(marked.transactions.count) из \(count)")
                    .font(.subheadline.bold())
                Text(marked.currencyTotals.map(\.reviewAmount).joined(separator: " · "))
                    .font(.subheadline.monospacedDigit())
            } else {
                Text("Отметь платежи для разбора.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Для индивидуальных ответов не передаём выбор группы. Счёт, даты и число
/// платежей остаются доступны в обоих режимах, в том числе через VoiceOver.
struct ChannelPaymentGroupHeader: View {
    let group: QuickReview.ChannelGroup.EqualPayments
    let amount: Money
    let account: String?
    let selection: Binding<Set<FinanceTransaction.ID>>?

    var body: some View {
        let title = Text("Платежей по \(amount.reviewAmount) · \(group.ids.count)")
        let dates = group.dates.lowerBound..<group.dates.upperBound
        return VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                title.font(.headline)
                if let account { Text(account) }
                Text(dates, format: .interval.day().month(.abbreviated).year())
            }
            .font(.subheadline)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if let selection {
                let selected = selection.wrappedValue
                let count = group.ids.count { selected.contains($0) }
                let progress = Text("Выбрано \(count) из \(group.ids.count)")
                let context = Text(verbatim: [account, amount.reviewAmount].compactMap { $0 }.joined(separator: " · "))
                let value = Text("\(context) · \(progress)")
                if count > 0 && count < group.ids.count {
                    progress.font(.subheadline)
                }
                if count < group.ids.count {
                    Button {
                        group.setSelected(true, in: &selection.wrappedValue)
                    } label: {
                        Label("Отметить группу", systemImage: "checkmark.circle")
                            .frame(minHeight: 44)
                    }
                    .accessibilityValue(value)
                }
                if count > 0 {
                    Button {
                        group.setSelected(false, in: &selection.wrappedValue)
                    } label: {
                        Label("Снять отметки в группе", systemImage: "minus.circle")
                            .frame(minHeight: 44)
                    }
                    .accessibilityValue(value)
                }
            }
        }
        .buttonStyle(.bordered)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private extension QuickReview.ChannelGroup.PaymentOrder {
    var title: Text {
        switch self {
        case .newest: Text("Сначала новые")
        case .largest: Text("Сначала крупные")
        case .frequent: Text("Сначала частые суммы")
        }
    }
}
