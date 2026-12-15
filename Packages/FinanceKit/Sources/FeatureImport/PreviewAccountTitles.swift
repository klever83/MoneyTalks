import Domain
import Foundation

/// Общие подписи списка, подсказки и подтверждений в одном превью.
/// Номер различает одноимённые счета только в текущем выборе. Получателя по-прежнему
/// выбираем по идентификатору, который не включаем в текст.
struct PreviewAccountTitles {
    let accounts: [Account]
    private var titles: [Account.ID: String] = [:]

    /// Сортируем по точному времени создания, при равенстве — по идентификатору.
    /// Порядок строк из базы не влияет на номера. Новый счёт в нумерацию не входит.
    init(_ accounts: [Account], proposed: Account?, bundle: Bundle = .main, locale: Locale = .current) {
        self.accounts = accounts.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id.rawValue < $1.id.rawValue
        }
        for group in Dictionary(grouping: self.accounts, by: \.name).values where group.count > 1 {
            let masks = group.map(Self.maskDigits)
            let differentMasks = Set(masks).count > 1
            for (index, account) in group.enumerated() {
                var name = account.name
                if differentMasks, let digits = masks[index], !name.contains(digits) {
                    name += " •• \(digits)"
                }
                let date = account.createdAt.formatted(.dateTime.day().month().year().hour().minute().locale(locale))
                let title = String(localized: "\(name) · создан \(date)", bundle: bundle, locale: locale)
                titles[account.id] = String(localized: "№\(index + 1) · \(title)", bundle: bundle, locale: locale)
            }
        }
        if let proposed {
            titles[proposed.id] = String(localized: "Новый: \(proposed.name)", bundle: bundle, locale: locale)
        }
    }

    /// Уникальное имя оставляем в том виде, в котором его сохранил пользователь.
    subscript(_ account: Account) -> String { titles[account.id] ?? account.name }

    /// Принимаем только две сокращённые формы маски. Произвольные реквизиты из копии не выводим.
    private static func maskDigits(_ account: Account) -> String? {
        guard let match = account.maskedNumber?.wholeMatch(of: /(?:•• )?([0-9]{4})/) else { return nil }
        return String(match.1)
    }
}
