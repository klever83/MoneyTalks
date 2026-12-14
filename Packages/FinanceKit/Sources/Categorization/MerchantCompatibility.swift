import Domain

/// Причина, по которой вместо автоматического назначения нужен выбор.
/// Варианты служат подсказкой и сами по себе не создают правила.
public struct MerchantConflict: Sendable, Equatable {
    public enum Reason: Sendable {
        case mcc, categories, keyVersion, weakKey
    }

    public let reason: Reason
    /// При конфликте с известным MCC первым идёт правило, второй — категория кода.
    public let categories: [FinanceCategory.ID]
    /// Код может быть у операции, на которой создавали правило, а не у текущей.
    public let conflictingMCC: Int?

    init(_ reason: Reason, _ candidates: [FinanceCategory.ID], conflictingMCC: Int? = nil) {
        self.reason = reason
        self.conflictingMCC = conflictingMCC
        var seen = Set<FinanceCategory.ID>()
        categories = candidates.filter { seen.insert($0).inserted }
    }
}

extension CategoryRule {
    /// Ключ из условий, без повторного разбора старой строки нормализатором.
    var merchantKey: String? {
        for case .merchantKey(let value) in conditions { return value.lowercased() }
        return nil
    }

    /// У версий 4–6 один формат подтверждения. Совпадение счёта и MCC
    /// не отменяет проверку старого ключа по истории сервисов.
    private var knownConfirmation: Bool {
        (RuleMerchantKey.variantVersion...RuleMerchantKey.version).contains(keyVersion)
    }

    /// Сравниваем только со счетами и MCC явного ответа. Автоматические
    /// назначения в других банках никогда не пополняют этот набор.
    func confirmed(for transaction: FinanceTransaction) -> Bool {
        knownConfirmation && confirmation?.contexts.contains(.init(transaction)) == true
    }

    /// Проверяет уже совпавшее правило. Точное старое пользовательское правило
    /// не расширяется на новые варианты написания. Неизвестная версия требует
    /// подтверждения. Исключение из классификации MCC действует только там,
    /// где его выбрали, либо при явном ограничении правила по коду.
    func conflict(
        for transaction: FinanceTransaction, key: String, side: FinanceCategory.Kind, history: MerchantHistory
    ) -> MerchantConflict? {
        guard RuleMerchantKey.canLearn(key, raw: transaction.merchantRaw) else {
            return MerchantConflict(.weakKey, [])
        }
        if let confirmation, !knownConfirmation || confirmation.contexts.isEmpty {
            return MerchantConflict(.keyVersion, [categoryID])
        }
        let current = RuleMerchantKey.canonical(key)
        // Счёт, MCC и категория могут совпасть даже у разных сервисов.
        // Уточнить значение прежнего ключа нужно до проверки локального исключения.
        if keyVersion != RuleMerchantKey.version, let saved = merchantKey,
           history.hasCollision(saved: RuleMerchantKey.canonical(saved), version: keyVersion, current: current, side: side) {
            return MerchantConflict(.keyVersion, [categoryID])
        }
        guard !confirmed(for: transaction) else { return nil }
        for case .mccRange in conditions { return nil }
        // Проверяем обе стороны переноса. Если в исходном банке «Подарки» выбраны
        // вопреки MCC кафе, банк без кода не должен перенимать это исключение.
        let sourceCodes = Set(confirmation?.contexts.compactMap(\.mcc) ?? [])
        // У старого правила нет снимка исходного счёта. Наблюдавшиеся коды
        // могут выявить исключение, но не подтверждают неизвестный MCC.
        var codes = confirmation == nil ? history.codes(for: current, side: side) : sourceCodes
        if let mcc = transaction.mcc { codes.insert(mcc) }
        for code in codes.sorted() {
            if let byCode = BuiltInRules.category(forMCC: code) {
                if byCode != categoryID {
                    return MerchantConflict(.mcc, [categoryID, byCode], conflictingMCC: code)
                }
            } else if codes.count > 1 || transaction.mcc != code || !sourceCodes.contains(code) {
                // Неизвестный справочнику MCC совместим только с тем же подтверждённым кодом.
                return MerchantConflict(.mcc, [categoryID], conflictingMCC: code)
            }
        }
        return nil
    }
}
