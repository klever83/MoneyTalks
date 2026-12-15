import DesignSystem
import Domain
import Foundation

/// Черновик живёт в форме независимо от повторных подписок и обновлений списка.
struct AccountDraft {
    private(set) var original: Account
    var name: String
    var kind: Account.Kind
    private(set) var enteredBalance: String?
    private var balanceAtInput: Money?

    /// Запоминает счёт из строки списка. Остаток может прийти отдельным потоком позже.
    init(_ account: Account) {
        original = account
        name = account.name
        kind = account.kind
    }

    /// Началом правки считаем первый ввод. Последующие события потока не меняют базу сравнения.
    mutating func setBalanceText(_ text: String, current: Money?) {
        guard let current else { return }
        if balanceAtInput == nil { balanceAtInput = current }
        enteredBalance = text
    }

    /// Проверка и запись используют одно имя даже при вставке из нескольких строк.
    static func normalizedName(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Если имя не правили, сохраняем его исходное написание, включая возможные пробелы.
    private var editedName: String {
        name == original.name ? name : Self.normalizedName(name)
    }

    /// Некорректный ввод блокирует всю правку. Пустое поле оставляет остаток без изменений.
    var edit: AccountEdit? {
        guard !editedName.isEmpty else { return nil }
        var balance: (from: Money, to: Money)?
        if let text = enteredBalance, !text.isEmpty {
            guard let from = balanceAtInput,
                  let amount = AmountInput.money(text, currency: original.currency, allowsNegative: true) else { return nil }
            balance = (from, amount)
        }
        return AccountEdit(original: original, name: editedName, kind: kind, balance: balance)
    }

    /// После подтверждения сохраняем явные правки и принимаем свежие значения остальных полей.
    /// При пустом поле следующий ввод сравниваем с суммой, показанной к моменту этого ввода.
    mutating func keepChanges(over current: Account, balance: Money) {
        guard current.id == original.id, current.deletedAt == nil, current.currency == original.currency,
              balance.currency == original.currency else { return }
        // Если пользователь только повторил прежнюю сумму, подставляем
        // свежий остаток. Следующий ввод сравниваем с ним, даже если
        // пользователь снова укажет сумму из исходной версии счёта.
        if let edit, let change = edit.balance, change.to != balance {
            balanceAtInput = balance
        } else if edit != nil {
            balanceAtInput = nil
            if enteredBalance != "" { enteredBalance = nil }
        }
        if editedName == original.name { name = current.name }
        if kind == original.kind { kind = current.kind }
        original = current
    }
}
