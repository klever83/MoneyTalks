import DesignSystem
import Domain
import StatementImport
import SwiftUI

/// Выбор живёт в плане. После пересчёта показываем только ответы из нового снимка.
struct HoldReviewSection: View {
    let model: ImportModel
    let review: HoldReview
    let accountName: String

    var body: some View {
        let numbers = holdNumbers
        let hidden = FinanceCategory.hiddenIDs(model.categories.all)
        Section("Сверка с операциями в обработке") {
            Text("Сравните каждую строку выписки с платежами на счёте «\(accountName)». Выбор действует только для этой строки и не создаёт правила.")
                .font(.footnote)
            if review.needsMoreChoices {
                Label("Импорт пока недоступен. Выбранный платёж подходит и другой строке. Выберите для неё свободный платёж или «Отдельная операция». Чтобы снять первый выбор, нажмите «Отложить» в той строке.",
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(FinanceTone.pending)
            }
        }
        ForEach(review.rows) { row in
            HoldPostingSection(model: model, review: review, row: row, numbers: numbers, hiddenCategories: hidden)
        }
        .disabled(model.isPlanning)
        .environment(\.timeZone, ExchangeRateKey.minsk)
    }

    /// Один и тот же холд сохраняет номер во всех строках, даже если у них разные списки кандидатов.
    private var holdNumbers: [FinanceTransaction.ID: Int] {
        var numbers: [FinanceTransaction.ID: Int] = [:]
        for row in review.rows {
            for hold in row.candidates where numbers[hold.id] == nil {
                numbers[hold.id] = numbers.count + 1
            }
        }
        return numbers
    }
}

private struct HoldPostingSection: View {
    let model: ImportModel
    let review: HoldReview
    let row: HoldReview.Row
    let numbers: [FinanceTransaction.ID: Int]
    let hiddenCategories: Set<FinanceCategory.ID>

    private var choice: HoldDecision? { review.choices[row.id] }

    /// Отложенная строка с уже занятым холдом требует ответа. Снять выбор можно у его владельца.
    private var needsAnswer: Bool {
        choice == nil && review.needsMoreChoices && row.candidates.contains { !review.canUse(hold: $0.id, for: row.id) }
    }

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HoldPaymentDetails(payment: row.posted)
                status.font(.subheadline.weight(.medium))
            }
            ForEach(row.candidates) { hold in
                if let number = numbers[hold.id] {
                    candidate(hold, number: number)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                answer(.separate, title: Text("Отдельная операция"), context: Text("Строка \(row.position)"))
                if choice == .separate, model.postingSelection[row.id] != nil {
                    Text("Вы отметили эту строку как повтор. Чтобы добавить её, снимите отметку в разделе «Сравнить платежи».")
                        .font(.footnote)
                        .foregroundStyle(FinanceTone.pending)
                } else {
                    Text("Добавить строку как новый платёж. Правки с операций в обработке не переносятся.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if !needsAnswer {
                VStack(alignment: .leading, spacing: 4) {
                    answer(nil, title: Text("Отложить"), context: Text("Строка \(row.position)"))
                    Text("Пропустить строку без изменений на счёте. К сверке можно вернуться позже.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Строка \(row.position) · Проведено")
        } footer: {
            if choice != nil {
                Text("При смене ответа сбросится выбранная в превью категория этой строки.")
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        switch choice {
        case let .same(id):
            if let number = numbers[id] {
                Label("Выбран платёж в обработке №\(number)", systemImage: "checkmark.circle")
            }
        case .separate:
            Label("Отдельная операция", systemImage: "checkmark.circle")
        case nil:
            if needsAnswer {
                Label("Для этой строки нужен ответ", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(FinanceTone.pending)
            } else {
                Label("Отложено", systemImage: "clock")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func candidate(_ hold: FinanceTransaction, number: Int) -> some View {
        let decision = HoldDecision.same(hold.id)
        let available = review.canUse(hold: hold.id, for: row.id)
        return VStack(alignment: .leading, spacing: 6) {
            Text("В обработке №\(number)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(FinanceTone.pending)
                .accessibilityAddTraits(.isHeader)
            HoldPaymentDetails(payment: hold)
            if let difference = difference(from: hold.amount) {
                HoldAmount(title: Text("Разница для счёта · \(difference.currency.code)"), amount: difference)
            }
            personalEdits(hold)
            if available {
                Text("При совпадении строка \(row.position) заменит платёж №\(number) и сохранит ваши правки.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if let other = review.rows.first(where: { review.choices[$0.id] == decision }) {
                Text("Этот платёж уже выбран для строки \(other.position). Чтобы выбрать его здесь, отложите решение в той строке.")
                    .font(.footnote)
                    .foregroundStyle(FinanceTone.pending)
            }
            answer(decision, title: Text("Это тот же платёж"),
                   context: Text("Строка \(row.position), платёж в обработке №\(number)"))
                .disabled(!available)
        }
    }

    /// Корректировка остатка — проведение минус уже учтённый холд, со знаком и без пересчёта курса.
    private func difference(from held: Money) -> Money? {
        let posted = row.posted.amount
        guard posted.currency == held.currency,
              let delta = Int64(exactly: Int128(posted.minorUnits) - Int128(held.minorUnits)) else { return nil }
        return Money(minorUnits: delta, currency: posted.currency)
    }

    /// Автоматические назначения пересчитываются. Имя закреплённой категории берём и из скрытых.
    @ViewBuilder
    private func personalEdits(_ hold: FinanceTransaction) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if !hold.note.isEmpty { Text("Заметка · \(hold.note)") }
            if hold.hasUserCategoryDecision {
                if let category = model.categories.category(for: hold) {
                    if hiddenCategories.contains(category.id) {
                        Text("Ваша категория · \(category.displayName) (скрыта)")
                    } else {
                        Text("Ваша категория · \(category.displayName)")
                    }
                } else if hold.categoryID == nil {
                    Text("Без категории")
                } else {
                    Text("Категория недоступна")
                }
            }
            if hold.transferDeclined {
                Text("Это не перевод")
            } else if hold.kind == .transfer {
                Text("На свои счета")
            }
        }
        .font(.footnote)
        .accessibilityElement(children: .combine)
    }

    /// Отдельные кнопки в строке списка должны срабатывать и получать фокус независимо.
    private func answer(_ decision: HoldDecision?, title: Text, context: Text) -> some View {
        let selected = choice == decision
        return Button {
            guard !selected else { return }
            Task { await model.chooseHold(row.id, decision: decision, reviewID: review.id) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .accessibilityHidden(true)
                title.fontWeight(selected ? .semibold : .regular)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityValue(context)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct HoldPaymentDetails: View {
    let payment: FinanceTransaction

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if payment.merchantRaw.allSatisfy(\.isWhitespace) {
                Text("Без описания")
            } else {
                Text(payment.merchantRaw)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(payment.bookedAt, format: .dateTime.day().month().year().hour().minute().second())
                if let postedAt = payment.postedAt {
                    Text("Проведено \(postedAt, format: .dateTime.day().month().year())")
                }
                if let mcc = payment.mcc { Text("MCC \(String(mcc))") }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            HoldAmount(title: Text("В валюте счёта · \(payment.amount.currency.code)"), amount: payment.amount)
            if let original = payment.originalAmount {
                HoldAmount(title: Text("В валюте покупки · \(original.currency.code)"), amount: original)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Длинная сумма вместе со знаком и валютой получает отдельную строку.
private struct HoldAmount: View {
    let title: Text
    let amount: Money

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                title.fixedSize()
                Spacer(minLength: 8)
                MoneyText(amount).fixedSize()
            }
            VStack(alignment: .leading, spacing: 2) {
                title
                MoneyText(amount)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}
