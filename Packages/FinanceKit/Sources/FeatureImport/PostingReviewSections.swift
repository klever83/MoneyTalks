import DesignSystem
import Domain
import StatementImport
import SwiftUI

/// Предупреждение видно и для нового счёта. Выбор повторов появляется
/// только после перехода на конкретный существующий счёт. Подписи получателей
/// не перенумеровываем по подмножеству счетов с пересечением периодов.
struct PostingReviewSections: View {
    let model: ImportModel
    let plan: ImportPlan
    let titles: PreviewAccountTitles
    @State private var bulkReview: PostingMatches?

    var body: some View {
        let review = model.postingMatches
        Section("Возможны дубли") {
            Label("За этот период уже есть импорт. Выписки по счёту и по контракту могут содержать одни и те же платежи с разными датами и описаниями.",
                  systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
            if plan.isNewAccount {
                Text("Если это тот же счёт, выберите его ниже, чтобы не учесть деньги дважды.")
                    .font(.footnote)
            }
            Text("Сравниваем только платежи с датой проведения. У старых операций она может отсутствовать.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if model.postingQuery != nil, review == nil { ProgressView("Сверяем платежи…") }
            ForEach(model.overlaps) { batch in
                let recipient = titles.accounts.first { $0.id == batch.accountID }
                let title = recipient.map { titles[$0] } ?? model.accountName(for: batch)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).fontWeight(.medium)
                    Text(batch.fileName).foregroundStyle(.secondary)
                    if let period = batch.period {
                        Text(period.start, format: .dateTime.day().month().year())
                            + Text(" – ")
                            + Text(period.end, format: .dateTime.day().month().year())
                    }
                    if let count = review?.counts[batch.id] {
                        Text("Совпадений по сумме и дню проведения: \(count). Проверьте их перед импортом.")
                    }
                    if batch.accountID != plan.account.id, recipient != nil {
                        Button("Выбрать счёт «\(title)»") {
                            Task { await model.setTarget(.existing(batch.accountID)) }
                        }
                    }
                }
                .font(.footnote)
            }
        }
        if let review, !review.groups.isEmpty {
            Section {
                Text("Сравните платежи. Пропущенные строки не изменят историю счёта и не добавятся при повторном импорте.")
                    .font(.footnote)
                let singles = review.groups.filter(\.isSinglePair)
                if !singles.isEmpty {
                    Button("Пропустить все одиночные совпадения (\(singles.count))") { bulkReview = review }
                        .confirmationDialog(
                            "Вы проверили эти пары?", isPresented: Binding(
                                get: { bulkReview != nil },
                                set: { if !$0 { bulkReview = nil } }
                            ), titleVisibility: .visible, presenting: bulkReview
                        ) { visible in
                            Button("Да, это те же платежи") {
                                Task { await model.setAllSinglePostings(true, reviewID: visible.id) }
                            }
                            Button("Отмена", role: .cancel) {}
                        } message: { _ in
                            Text("Одинаковые суммы в один день бывают у разных покупок. Группы с несколькими вариантами останутся для ручного выбора.")
                        }
                }
                if !model.postingSelection.isEmpty {
                    Button("Снять все отметки") {
                        Task { await model.setAllSinglePostings(false, reviewID: review.id) }
                    }
                }
                ForEach(review.groups) { group in
                    PostingGroupView(model: model, reviewID: review.id, group: group)
                }
            } header: {
                Text("Сравнить платежи")
            }
            .disabled(model.isPlanning)
            .environment(\.timeZone, ExchangeRateKey.minsk)
        }
    }
}

/// В спорной группе нумеруем сохранённые платежи, чтобы явно указать пару
/// даже при совпадающих описаниях. Один номер нельзя занять дважды.
private struct PostingGroupView: View {
    let model: ImportModel
    let reviewID: UUID
    let group: PostingMatches.Group

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Проведено \(group.id.day, format: .dateTime.day().month().year())")
                Spacer()
                MoneyText(group.id.amount)
            }
            .font(.subheadline.weight(.semibold))
            Text("Уже на счёте").font(.caption).foregroundStyle(.secondary)
            ForEach(Array(group.saved.enumerated()), id: \.element.id) { index, row in
                payment(row, number: index + 1)
            }
            Divider()
            Text("В этой выписке").font(.caption).foregroundStyle(.secondary)
            ForEach(Array(group.incoming.enumerated()), id: \.element.id) { index, row in
                payment(row, number: index + 1)
                if group.isSinglePair {
                    Toggle("Пропустить как повтор", isOn: Binding(
                        get: { model.postingSelection[row.id] != nil },
                        set: { skip in select(row, saved: skip ? group.saved[0].id : nil) }
                    ))
                } else {
                    Picker("Решение", selection: Binding(
                        get: { model.postingSelection[row.id] },
                        set: { select(row, saved: $0) }
                    )) {
                        Text("Добавить").tag(FinanceTransaction.ID?.none)
                        ForEach(Array(group.saved.enumerated()), id: \.element.id) { position, saved in
                            Text("Пропустить как №\(position + 1)").tag(Optional(saved.id))
                                .disabled(model.postingSelection[row.id] != saved.id && model.postingSelection.values.contains(saved.id))
                        }
                    }
                    .pickerStyle(.menu)
                }
            }
        }
    }

    /// Показываем дату операции отдельно от общего дня проведения.
    /// Полночь в выписке по счёту означает отсутствие времени.
    private func payment(_ row: FinanceTransaction, number: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("№\(number) · \(row.merchantRaw)")
            if row.bookedAt == group.id.day {
                Text(row.bookedAt, format: .dateTime.day().month().year())
            } else {
                Text(row.bookedAt, format: .dateTime.day().month().year().hour().minute().second())
            }
            if let original = row.originalAmount { MoneyText(original) }
        }
        .font(.footnote)
        .accessibilityElement(children: .combine)
    }

    private func select(_ row: FinanceTransaction, saved: FinanceTransaction.ID?) {
        Task { await model.setPosting(row.id, matching: saved, reviewID: reviewID) }
    }
}
