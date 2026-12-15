import Foundation

/// Безопасный ключ подсказки. Одинаковые цифры карты и договора относятся к разным выпискам.
/// Название банка сверяем с историей партий, идентификатор — с самим счётом.
public struct ImportAccountKey: Equatable, Sendable {
    /// Что именно банк сократил в шапке. Вид счёта в приложении пользователь может менять.
    public enum Source: String, Sendable {
        case card, account
    }

    package let bankID: String
    package let bankName: String
    package let currency: Currency
    package let source: Source
    package let digits: String

    /// Принимает только уже сокращённую маску, включая ведущие нули.
    /// Полный номер, произвольный текст и неизвестная точность валюты непригодны для связи.
    package init?(bankID: String, bankName: String, currency: Currency, source: Source, digits: String) {
        guard !bankID.isEmpty, !bankName.isEmpty, Currency.supported.contains(currency),
              digits.utf8.count == 4, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        self.bankID = bankID
        self.bankName = bankName
        self.currency = currency
        self.source = source
        self.digits = digits
    }

    /// Счёт другого банка, наличные или другая валюта не могут стать подсказкой даже вручную.
    package func accepts(_ account: Account) -> Bool {
        account.deletedAt == nil && account.kind != .cash && account.bankID == bankID && account.currency == currency
    }
}

/// Снимок выбора до импорта. Проверяем и появление новых кандидатов, и смену владельца связи
/// между показом превью и записью, даже если на выбранном счёте не было новых операций.
public struct ImportAccountSelection: Equatable, Sendable {
    /// Связь живёт до явного удаления, замены или отката запомнившей её партии.
    package struct Hint: Equatable, Sendable {
        package let accountID: Account.ID
        package let batchID: UUID

        /// Идентификатор партии отличает повторное согласие на тот же счёт от прежнего.
        package init(accountID: Account.ID, batchID: UUID) {
            self.accountID = accountID
            self.batchID = batchID
        }
    }

    package let key: ImportAccountKey
    package let candidates: Set<Account>
    /// Счета, созданные из того же формата. Для старых импортов происхождение маски неизвестно.
    package let originals: Set<Account.ID>
    package var hint: Hint?

    /// Все части снимка читаются из одной версии базы.
    package init(key: ImportAccountKey, candidates: Set<Account>, originals: Set<Account.ID>, hint: Hint?) {
        self.key = key
        self.candidates = candidates
        self.originals = originals
        self.hint = hint
    }
}
