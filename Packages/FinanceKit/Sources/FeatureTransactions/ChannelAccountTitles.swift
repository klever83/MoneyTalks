import Domain
import Foundation

/// Одна подпись для строк, заголовков и VoiceOver. Берём все счета модели,
/// чтобы смена порядка и разбор одного из платежей не меняли номера остальных карт.
struct ChannelAccountTitles {
    private var titles: [Account.ID: String] = [:]

    init(_ accounts: [Account]) {
        let names = Dictionary(grouping: accounts, by: \.name)
        let groups = Dictionary(grouping: accounts) { account in
            // Как в превью импорта, принимаем только две сокращённые формы маски.
            guard names[account.name]?.count != 1,
                  let match = account.maskedNumber?.wholeMatch(of: /(?:•• )?([0-9]{4})/),
                  !account.name.contains(match.1) else { return account.name }
            return "\(account.name) •• \(match.1)"
        }
        // Нумерация не должна совпадать с именем, которое пользователь ввёл сам.
        var reserved = Set(groups.keys)
        for (title, group) in groups {
            if group.count == 1 {
                titles[group[0].id] = title
                continue
            }
            var number = 1
            for account in group.sorted(by: Self.precedes) {
                var candidate: String
                repeat {
                    candidate = String(localized: "№\(number) · \(title)")
                    number += 1
                } while !reserved.insert(candidate).inserted
                titles[account.id] = candidate
            }
        }
    }

    subscript(_ id: Account.ID) -> String? { titles[id] }

    private static func precedes(_ lhs: Account, _ rhs: Account) -> Bool {
        if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
        return lhs.id.rawValue < rhs.id.rawValue
    }
}
