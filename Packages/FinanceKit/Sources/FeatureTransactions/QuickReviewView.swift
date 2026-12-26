import Categorization
import DesignSystem
import Domain
import SwiftUI

/// Короткий разбор после импорта или из списка «Без категории».
/// Каждый успешный ответ уже в базе, поэтому анкету можно закрыть между вопросами.
struct QuickReviewView: View {
    @Environment(\.dismiss) private var dismiss
    let model: TransactionsViewModel
    @AppStorage("quickReview.introSeen") private var introSeen = false
    @State private var session: QuickReviewSession?
    @State private var loadFailed = false
    @State private var pickingCategory = false
    @State private var picked: FinanceCategory.ID?

    private var review: UncategorizedViewModel { model.review }

    var body: some View {
        NavigationStack {
            Group {
                if !introSeen {
                    intro
                } else if let session {
                    if let question = session.current {
                        VStack(alignment: .leading, spacing: 12) {
                            ProgressView(value: Double(session.index), total: Double(session.questions.count))
                            Text("\(session.index + 1) из \(session.questions.count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            card(question, session: session)
                                .id(question.id)
                        }
                        .padding()
                        .disabled(session.saving)
                    } else {
                        QuickReviewSummary(session: session)
                    }
                } else if loadFailed {
                    Button("Повторить") { Task { await load() } }
                } else {
                    ProgressView()
                }
            }
            .navigationTitle("Разбор трат")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if let session, !session.months.isEmpty {
                    ToolbarItem(placement: .principal) {
                        periodMenu(session)
                    }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }.disabled(session?.saving == true)
                }
            }
        }
        .environment(\.timeZone, ExchangeRateKey.minsk)
        .interactiveDismissDisabled(session?.saving == true)
        .task(id: introSeen) { if introSeen { await load() } }
        .errorAlert(Binding(get: { review.errorMessage }, set: { review.errorMessage = $0 }))
    }

    private func load() async {
        guard session == nil else { return }
        loadFailed = false
        session = await review.startSession()
        loadFailed = session == nil
    }

    private func periodMenu(_ active: QuickReviewSession) -> some View {
        Menu {
            Button("Вся история") { select(nil, in: active) }
            ForEach(active.months, id: \.start) { month in
                Button { select(month, in: active) } label: { monthTitle(month) }
            }
        } label: {
            HStack(spacing: 4) {
                if let month = active.month { monthTitle(month) } else { Text("Вся история") }
                Image(systemName: "chevron.down")
            }
        }
        .disabled(active.saving)
    }

    private func monthTitle(_ month: DateInterval) -> Text {
        Text(month.start, format: .dateTime.month(.wide).year())
    }

    private func select(_ month: DateInterval?, in active: QuickReviewSession) {
        guard month != active.month, !active.saving else { return }
        session = review.session(in: month, months: active.months)
    }

    private var intro: some View {
        ContentUnavailableView {
            Label("Разложим траты по категориям", systemImage: "square.grid.2x2")
        } description: {
            Text("До пяти вопросов за месяц. Категории магазинов запомнятся для следующих выписок. Платежи через банк разберём по одному. Для группового выбора открой «Вся история».")
        } actions: {
            Button("Начать") { introSeen = true }
                .buttonStyle(.borderedProminent)
        }
    }

    @ViewBuilder
    private func card(_ question: QuickReview.Question, session: QuickReviewSession) -> some View {
        switch question {
        case .merchant(let group):
            let categories = model.pickerCategories(isExpense: true)
            let visible = categories.map(\.category)
            let suggestions = review.suggestions(for: group, categories: visible)
            let chips = suggestions.compactMap { id in visible.first { $0.id == id } }
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ReviewHeader(
                        title: group.merchantKey?.capitalized ?? group.title,
                        count: group.transactions.count, totals: group.currencyTotals
                    )
                    ForEach(group.transactions.prefix(2)) { item in
                        Text(item.merchantRaw)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Text("Что это за место?")
                        .font(.headline)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150))], spacing: 8) {
                        ForEach(chips) { category in
                            Button {
                                Task { await session.answerMerchant(question.id, categoryID: category.id) }
                            } label: {
                                Label(category.displayName, systemImage: category.systemImage)
                                    .frame(maxWidth: .infinity, minHeight: 36)
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                    Button("Другая") { pickingCategory = true }
                        .disabled(categories.isEmpty)
                    Group {
                        if session.month == nil {
                            Text(FinanceCategory.Kind.expense.ruleScope(group.transactions.count))
                        } else {
                            Text("Выбор касается расходов и возвратов этого магазина за выбранный месяц на всех счетах.")
                        }
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    if let mcc = group.mcc {
                        Text("Ответ запомнится для этого магазина с кодом MCC \(String(mcc)).")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Ответ запомнится для следующих выписок.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Button("Не знаю") { session.skip() }
                        .foregroundStyle(.secondary)
                    Text("Вернёмся к этому магазину через 30 дней.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .sheet(isPresented: $pickingCategory, onDismiss: {
                guard let categoryID = picked else { return }
                picked = nil
                Task { await session.answerMerchant(question.id, categoryID: categoryID) }
            }) {
                CategoryListSheet(categories: categories) { picked = $0 }
            }
        case .channel(let channel), .payment(let channel, _):
            QuickReviewChannelCard(model: model, session: session, channel: channel, questionID: question.id)
        }
    }
}

/// Суммы располагаются вертикально, чтобы код валюты и длинные числа помещались и на iPhone.
struct ReviewHeader: View {
    let title: String
    let count: Int
    let totals: [ReviewTotal]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.title2.bold())
            Text("Операций: \(count)").foregroundStyle(.secondary)
            ForEach(totals, id: \.currency) { total in
                Text(total.reviewAmount).monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Код ISO однозначен и в локалях, где несколько валют обозначаются одним символом.
private func formattedReviewAmount(_ value: Decimal, in currency: Currency) -> String {
    value.formatted(.number.precision(.fractionLength(currency.minorUnitDigits))) + " " + currency.code
}

extension Money {
    /// Сумма отдельной операции в карточке канала.
    var reviewAmount: String { formattedReviewAmount(decimalValue, in: currency) }
}

extension ReviewTotal {
    /// Сумма группы или остатка со всеми разрядами независимо от диапазона Money.
    var reviewAmount: String { formattedReviewAmount(decimalValue, in: currency) }
}

/// Видимые категории расходов для кнопок «Другая» и «Оплата».
struct CategoryListSheet: View {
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
