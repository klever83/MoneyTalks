import Categorization
import DesignSystem
import Domain
import SwiftUI

/// Вопрос относится ко всей группе. В превью достаточно нескольких последних
/// операций, но перед ответом можно сверить каждую строку, включая возвраты.
struct MerchantPurchases: View {
    let group: UncategorizedReview.Group

    var body: some View {
        let title = group.merchantKey?.capitalized ?? group.title
        let recent = group.transactions.prefix(3)
        let sharedDescription = recent.allSatisfy { $0.merchantRaw == recent.first?.merchantRaw }
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.title2.bold())
                if sharedDescription, let raw = recent.first?.merchantRaw,
                   !raw.isEmpty, raw.localizedCaseInsensitiveCompare(title) != .orderedSame {
                    Text(verbatim: raw).font(.footnote).foregroundStyle(.secondary)
                }
            }
            ForEach(recent) { item in
                purchase(item, showDescription: !sharedDescription)
            }
            if recent.count < group.transactions.count {
                NavigationLink {
                    List(group.transactions) { item in
                        purchase(item, showDescription: true)
                    }
                    .navigationTitle(title)
                } label: {
                    Label("Все операции (\(group.transactions.count))", systemImage: "list.bullet")
                        .font(.subheadline)
                        .frame(minHeight: 44)
                }
            }
            if group.transactions.count > 1 {
                Divider()
                amounts(Text("Итого")) {
                    ForEach(group.currencyTotals, id: \.currency) { total in
                        Text(total.merchantAmount)
                    }
                }
                .font(.headline)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func purchase(_ item: FinanceTransaction, showDescription: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            amounts(Text(item.bookedAt, format: .dateTime.day().month(.wide).year())) {
                Text(item.amount.merchantAmount)
                    .foregroundStyle(item.amount.minorUnits > 0 ? Color.income : .primary)
            }
            if item.isPending {
                Text("В обработке").font(.footnote).foregroundStyle(FinanceTone.pending)
            }
            if showDescription {
                Text(verbatim: item.merchantRaw).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }

    /// Если дата и сумма не помещаются рядом, сохраняем валюту и все разряды.
    private func amounts(_ label: Text, @ViewBuilder values: () -> some View) -> some View {
        let numbers = values().monospacedDigit()
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                label.fixedSize()
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 3) { numbers }.fixedSize()
            }
            VStack(alignment: .leading, spacing: 3) {
                label
                numbers
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// В группе расходов возврат должен отличаться от списания и без цветовой подсказки.
extension Money {
    var merchantAmount: String { minorUnits > 0 ? "+" + reviewAmount : reviewAmount }
}

extension ReviewTotal {
    var merchantAmount: String { minorUnits > 0 ? "+" + reviewAmount : reviewAmount }
}
