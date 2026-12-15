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

    /// Из остальных счетов и кошельков учитываем только участников видимых переводов.
    /// У всех подписей с номером один порядок по времени создания, затем по идентификатору.
    /// Новый счёт и уникальные имена резервируем до нумерации, даже если они выглядят как готовая подпись.
    init(
        _ accounts: [Account], proposed: Account?, allAccounts: [Account] = [], plan: ImportPlan? = nil,
        bundle: Bundle = .main, locale: Locale = .current
    ) {
        let recipients = Set(accounts.map(\.id))
        var visible = accounts
        var missing = Set<Account.ID>()
        if let plan, !plan.links.isEmpty {
            missing = Set(plan.links.flatMap { [$0.outgoing.accountID, $0.incoming.accountID] })
            missing.subtract(recipients)
            if let proposed { missing.remove(proposed.id) }
            for account in allAccounts + [plan.account] + plan.newWallets {
                if missing.remove(account.id) != nil { visible.append(account) }
            }
        }
        visible.sort {
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id.rawValue < $1.id.rawValue
        }
        self.accounts = visible.filter { recipients.contains($0.id) }

        if let proposed {
            titles[proposed.id] = String(localized: "Новый: \(proposed.name)", bundle: bundle, locale: locale)
        }
        var used = Set(titles.values)
        var bases: [Account.ID: String] = [:]
        for (name, group) in Dictionary(grouping: visible, by: \.name) {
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

        // Разные исходные имена после добавления маски могут стать одинаковыми.
        // Сверяем готовую строку, пропуская номера, уже занятые пользовательскими именами.
        var next = 1
        func numbered(_ base: String) -> String {
            var title: String
            repeat {
                title = String(localized: "№\(next) · \(base)", bundle: bundle, locale: locale)
                next += 1
            } while !used.insert(title).inserted
            return title
        }
        for account in visible where titles[account.id] == nil {
            titles[account.id] = numbered(bases[account.id] ?? account.name)
        }
        // При снятой отметке перевода новый кошелёк отсутствует в списке на запись.
        for id in missing.sorted(by: { $0.rawValue < $1.rawValue }) {
            let cash = String(localized: "Наличные", bundle: bundle, locale: locale)
            titles[id] = used.insert(cash).inserted ? cash : numbered(cash)
        }
    }

    /// Уникальное имя сохраняем без изменений, если оно не совпало с подписью нового счёта.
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
