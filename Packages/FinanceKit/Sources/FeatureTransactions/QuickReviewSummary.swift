import Categorization
import Domain
import SwiftUI

/// В итог попадают все расходы, в том числе пропуски и платежи вне пяти вопросов.
/// Неразобранные возвраты показываем отдельно даже при полном охвате расходов.
struct QuickReviewSummary: View {
    @Environment(\.dismiss) private var dismiss
    let session: QuickReviewSession

    var body: some View {
        let progress = session.review.progress(in: session.month)
        let baseline = progress.baseline(from: session.start)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Group {
                    if session.month == nil { Text("Расходы за всё время") }
                    else { Text("Расходы за месяц") }
                }
                .font(.title2.bold())
                if session.ownTransfers > 0 {
                    Text("Переводы на свои счета · \(session.ownTransfers)")
                }
                if progress.pendingRefundCount > 0 {
                    Text("Возвраты без категории · \(progress.pendingRefundCount)")
                        .font(.headline)
                }
                if progress.byCurrency.isEmpty {
                    Text("Расходов нет")
                }
                ForEach(progress.byCurrency) { row in
                    currencySummary(row, before: baseline[row.id])
                }
                Text("Поступления и переводы между своими счетами исключены из обоих расчётов.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if progress.needsReview {
                    Text("Оставшиеся операции можно разобрать в разделе «Без категории».")
                        .font(.footnote)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .safeAreaInset(edge: .bottom) {
            Button("Готово") { dismiss() }
                .buttonStyle(.borderedProminent)
                .padding()
        }
    }

    private func currencySummary(
        _ row: QuickReview.CurrencyProgress, before: QuickReview.CurrencyProgress?
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(row.id.code).font(.headline)
            if let before {
                Text("С категорией до и после разбора")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("По количеству \(percent(before.countShare)) → \(percent(row.countShare))")
                Text("По сумме \(percent(before.amountShare)) → \(percent(row.amountShare))")
            } else {
                Text("Состав расходов изменился. Показаны текущие доли.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text("По количеству \(percent(row.countShare))")
                Text("По сумме \(percent(row.amountShare))")
            }
            Text("С категорией \(row.categorizedCount) из \(row.count) · \(row.categorizedAmount.reviewAmount) из \(row.amount.reviewAmount)")
                .font(.subheadline)
            if row.holdCount > 0 {
                Text("В обработке у банка · \(row.holdCount)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Divider()
            Text("Расходы к разбору \(row.needsReviewCount) · \(row.needsReviewAmount.reviewAmount)")
                .font(.headline)
            if row.manuallyClearedCount > 0 {
                Text("Оставлено без категории вручную \(row.manuallyClearedCount) · \(row.manuallyClearedAmount.reviewAmount)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
        .padding()
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 16))
    }

    /// Даже маленький остаток не должен округлять неполный охват до 100 %.
    private func percent(_ value: Double) -> String {
        if value > 0 && value < 0.001 { return "<" + 0.001.formatted(.percent.precision(.fractionLength(1))) }
        if value > 0.999 && value < 1 { return ">" + 0.999.formatted(.percent.precision(.fractionLength(1))) }
        return value.formatted(.percent.precision(.fractionLength(0...1)))
    }
}
