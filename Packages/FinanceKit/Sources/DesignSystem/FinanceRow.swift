import SwiftUI

/// Название и пояснение слева, одна или несколько сумм справа.
/// Если колонкам не хватает места, сначала показываем название во всю ширину,
/// затем пояснение со значком и суммы. Значок дублирует текст для VoiceOver.
///
/// Каждая строка представляет один объект без собственных кнопок.
/// Переход, выбор и смахивания задаёт список, которому принадлежит объект.
package struct FinanceRow<Values: View>: View {
    @Environment(\.dynamicTypeSize) private var size
    @ScaledMetric(relativeTo: .body) private var iconWidth: CGFloat = 26
    private let title: Text
    private let detail: Text
    private let symbol: String?
    private let tint: Color
    private let values: Values

    package init(
        title: Text, detail: Text, symbol: String? = nil, tint: Color = .secondary,
        @ViewBuilder values: () -> Values
    ) {
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.tint = tint
        self.values = values()
    }

    package var body: some View {
        Group {
            if size.isAccessibilitySize {
                stacked
            } else {
                ViewThatFits(in: .horizontal) {
                    columns
                    stacked
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var icon: some View {
        if let symbol {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
        }
    }

    /// Обе колонки измеряем без переноса, чтобы длинное имя не вытеснило валюту.
    private var columns: some View {
        HStack(spacing: 10) {
            if symbol != nil {
                icon.frame(width: iconWidth)
            }
            VStack(alignment: .leading, spacing: 3) {
                title
                detail.font(.caption).foregroundStyle(.secondary)
            }
            .fixedSize()
            Spacer(minLength: 0)
            VStack(alignment: .trailing, spacing: 3) { values }
                .fixedSize()
        }
    }

    private var stacked: some View {
        VStack(alignment: .leading, spacing: 6) {
            title
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                icon
                detail.foregroundStyle(.secondary)
            }
            .font(.subheadline)
            values
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Пустое состояние без ошибки. Экран передаёт локализованные тексты
/// и сам решает, когда завершена загрузка и действительно нет данных.
package struct FinanceEmptyState: View {
    private let title: Text
    private let detail: Text
    private let symbol: String

    package init(_ title: Text, systemImage: String, description: Text) {
        self.title = title
        self.detail = description
        self.symbol = systemImage
    }

    package var body: some View {
        ContentUnavailableView {
            Label {
                title
            } icon: {
                Image(systemName: symbol)
                    .foregroundStyle(.tint)
                    .accessibilityHidden(true)
            }
        } description: {
            detail
        }
    }
}
