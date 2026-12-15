import Domain
import Foundation
import StatementImport

/// Общие подписи списка, подсказки, подтверждений и обеих сторон переводов в одном превью.
/// Номер различает одноимённые счета только в текущем выборе. Получателя по-прежнему
/// выбираем по идентификатору, который не включаем в текст.
struct PreviewAccountTitles {
    /// В список выбора попадают только доступные получатели выписки.
    let accounts: [Account]
    private var titles: [Account.ID: String] = [:]

    /// Сначала закрепляем подписи нового счёта и доступных получателей. При том же списке
    /// выбор счёта и пересчёт переводов не меняют ни номера, ни видимые маски получателей.
    /// Остальные участники переводов получают свободные подписи во вторую очередь.
    /// В каждой группе порядок задают дата создания и идентификатор при равенстве дат.
    init(
        _ accounts: [Account], proposed: Account?, allAccounts: [Account] = [], plan: ImportPlan? = nil,
        bundle: Bundle = .main, locale: Locale = .current
    ) {
        func precedes(_ lhs: Account, _ rhs: Account) -> Bool {
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
            return lhs.id.rawValue < rhs.id.rawValue
        }
        self.accounts = accounts.sorted(by: precedes)
        if let proposed {
            titles[proposed.id] = String(localized: "Новый: \(proposed.name)", bundle: bundle, locale: locale)
        }
        var used = Set(titles.values)
        var next = 1

        /// Проверяем готовую строку целиком. Она может совпасть с введённым пользователем именем.
        func numbered(_ base: String) -> String {
            var title: String
            repeat {
                title = String(localized: "№\(next) · \(base)", bundle: bundle, locale: locale)
                next += 1
            } while !used.insert(title).inserted
            return title
        }

        /// Внутри группы резервируем короткие имена до нумерации. Подписи из предыдущей
        /// группы уже заняты, даже если новое имя совпадает с ними после добавления маски.
        func assign(_ ordered: [Account]) {
            var bases: [Account.ID: String] = [:]
            for (name, group) in Dictionary(grouping: ordered, by: \.name) {
                if group.count == 1 {
                    if used.insert(name).inserted { titles[group[0].id] = name }
                    continue
                }
                let masks = group.map(Self.maskDigits)
                let differentMasks = Set(masks).count > 1
                for (index, account) in group.enumerated() {
                    var name = account.name
                    if differentMasks, let digits = masks[index], !name.contains(digits) {
                        name += " •• \(digits)"
                    }
                    let date = account.createdAt.formatted(.dateTime.day().month().year().hour().minute().locale(locale))
                    bases[account.id] = String(localized: "\(name) · создан \(date)", bundle: bundle, locale: locale)
                }
            }
            for account in ordered where titles[account.id] == nil {
                titles[account.id] = numbered(bases[account.id] ?? account.name)
            }
        }

        assign(self.accounts)
        guard let plan, !plan.links.isEmpty else { return }
        var missing = Set(plan.links.flatMap { [$0.outgoing.accountID, $0.incoming.accountID] })
        missing.subtract(titles.keys)
        guard !missing.isEmpty else { return }
        var participants: [Account] = []
        for account in allAccounts + [plan.account] + plan.newWallets {
            if missing.remove(account.id) != nil { participants.append(account) }
        }
        // Даже если у двух получателей уже есть номера, их общее имя без номера
        // не должно обозначать третью карту в строке перевода.
        used.formUnion(self.accounts.map(\.name))
        assign(participants.sorted(by: precedes))

        // При снятой отметке перевода новый кошелёк отсутствует в списке на запись.
        for id in missing.sorted(by: { $0.rawValue < $1.rawValue }) {
            let cash = String(localized: "Наличные", bundle: bundle, locale: locale)
            titles[id] = used.insert(cash).inserted ? cash : numbered(cash)
        }
    }

    /// Сохраняем короткое имя получателя, если оно уникально в списке и не занято новым счётом.
    subscript(_ account: Account) -> String { titles[account.id] ?? account.name }

    /// Идём от списания к зачислению независимо от того, какая из сторон в выписке.
    func title(for link: ImportLink) -> String {
        let from = titles[link.outgoing.accountID] ?? String(localized: "Наличные")
        let to = titles[link.incoming.accountID] ?? String(localized: "Наличные")
        return String(localized: "\(from) → \(to)")
    }

    /// Принимаем только две сокращённые формы маски. Произвольные реквизиты из копии не выводим.
    private static func maskDigits(_ account: Account) -> String? {
        guard let match = account.maskedNumber?.wholeMatch(of: /(?:•• )?([0-9]{4})/) else { return nil }
        return String(match.1)
    }
}
