import Domain

/// Причина, по которой операция требует отдельного ответа.
/// Варианты служат подсказкой и сами по себе не создают правила.
public struct MerchantConflict: Sendable, Equatable {
    public enum Reason: Sendable {
        case mcc, categories, keyVersion, weakKey
        /// Категории пока совпадают, но один ответ за разные счета или MCC
        /// не переопределит прежнее правило для части операций.
        case ruleScope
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

    private var knownConfirmation: Bool {
        keyVersion > RuleMerchantKey.legacyVersion && keyVersion <= RuleMerchantKey.version
    }

    /// Сравниваем только со счетами и MCC явного ответа. Автоматические
    /// назначения в других банках никогда не пополняют этот набор.
    func confirmed(for transaction: FinanceTransaction) -> Bool {
        knownConfirmation && confirmation?.contexts.contains(.init(transaction)) == true
    }

    /// Принимает правило с надёжным совпадением имени. Точное старое правило
    /// не расширяется на новые варианты написания. Неизвестная версия требует
    /// подтверждения. Исключение из классификации MCC действует только там,
    /// где его выбрали, либо при явном ограничении правила по коду.
    func conflict(
        for transaction: FinanceTransaction, key: String, side: FinanceCategory.Kind, history: MerchantHistory
    ) -> MerchantConflict? {
        if let confirmation, !knownConfirmation || confirmation.contexts.isEmpty {
            return MerchantConflict(.keyVersion, [categoryID])
        }
        let current = RuleMerchantKey.canonical(key)
        if keyVersion != RuleMerchantKey.version, let saved = merchantKey {
            // Старое подтверждение могло принять BANK из заголовка за часть имени.
            // Откат исходной выписки стирает это свидетельство, поэтому даже на том
            // же счёте и MCC разрешить неоднозначность может только новый ответ.
            if confirmation != nil, RuleMerchantKey.hasBankMarker(saved) {
                return MerchantConflict(.keyVersion, [categoryID])
            }
            // Коллизии старого нормализатора относятся только к правилам,
            // созданным до разделения магазина и банковского сервиса.
            if keyVersion < RuleMerchantKey.serviceVersion,
               history.hasCollision(saved: RuleMerchantKey.canonical(saved), current: current, side: side) {
                return MerchantConflict(.keyVersion, [categoryID])
            }
        }
        guard !confirmed(for: transaction) else { return nil }
        for case .mccRange in conditions { return nil }
        // Проверяем обе стороны переноса. Если в исходном банке «Подарки» выбраны
        // вопреки MCC кафе, банк без кода не должен перенимать это исключение.
        let sourceCodes = Set(confirmation?.contexts.compactMap(\.mcc) ?? [])
        // История может запретить перенос. Разрешить неизвестный MCC может
        // только исходное подтверждение правила, даже после проведения холда.
        var codes = history.codes(for: current, side: side, onlyConfirmed: confirmation != nil).union(sourceCodes)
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
