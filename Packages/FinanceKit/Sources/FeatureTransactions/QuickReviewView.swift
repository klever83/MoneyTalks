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
                            HStack(spacing: 12) {
                                ProgressView(value: Double(session.index), total: Double(session.questions.count))
                                    .accessibilityHidden(true)
                                Text("\(session.index + 1) из \(session.questions.count)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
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
            let choices = suggestions.compactMap { id in visible.first { $0.id == id } }
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    MerchantPurchases(group: group)
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Категория").font(.headline)
                        VStack(spacing: 0) {
                            ForEach(choices) { category in
                                Button {
                                    Task { await session.answerMerchant(question.id, categoryID: category.id) }
                                } label: {
                                    choiceRow(Text(category.displayName), icon: category.systemImage)
                                }
                                Divider().padding(.leading, 50)
                            }
                            Button { pickingCategory = true } label: {
                                choiceRow(Text("Другая категория"), icon: "square.grid.2x2", opensList: true)
                            }
                            .disabled(categories.isEmpty)
                        }
                        .buttonStyle(.plain)
                        .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
                        scope(for: group, monthly: session.month != nil)
                    }
                    Button { session.skip() } label: {
                        Label("Отложить на 30 дней", systemImage: "clock")
                            .font(.subheadline.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }
                .padding(.bottom)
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

    private func choiceRow(_ title: Text, icon: String, opensList: Bool = false) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(Color.accentColor)
                .frame(width: 24)
                .accessibilityHidden(true)
            title.multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            if opensList {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
    }

    private func scope(for group: UncategorizedReview.Group, monthly: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if monthly {
                Text("Расходы и возвраты за выбранный месяц на всех счетах.")
            } else {
                Text("Расходы и возвраты за всё время на всех счетах.")
            }
            if let mcc = group.mcc {
                Text("Запомним для этого магазина с MCC \(String(mcc)) в следующих выписках.")
            } else {
                Text("Запомним выбор для следующих выписок.")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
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

/// Видимые категории расходов для кнопок «Другая категория» и «Оплата».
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
