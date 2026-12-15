import Foundation

/// Представление строки для сопоставления правил. В исходной операции остаются
/// банковское описание, отображаемое название и отпечаток импорта.
package struct RuleMerchantDescription {
    private let original: FinanceTransaction
    package let transaction: FinanceTransaction
    package let isSeparateFee: Bool
    private let changed: Bool

    /// Строка комиссии может содержать имя продавца из покупки. С правилами сверяем
    /// только пометку комиссии. У покупки убираем только известный заголовок,
    /// чтобы BANK внутри оставшегося имени продолжал обозначать сервис.
    package init(_ item: FinanceTransaction) {
        original = item
        var result = item
        let marker = Self.feeMarker(in: item)
        isSeparateFee = marker != nil
        if let marker {
            result.merchantRaw = marker
            result.merchantNormalized = marker
            changed = true
        } else if let name = Self.withoutPaymentPrefix(item.merchantRaw) {
            result.merchantRaw = name
            result.merchantNormalized = item.merchantNormalized == item.merchantRaw
                ? name : Self.withoutPaymentPrefix(item.merchantNormalized) ?? item.merchantNormalized
            changed = true
        } else {
            changed = false
        }
        transaction = result
    }

    /// Канал не даёт ключа продавца. У неоднозначного канала нет и общего
    /// вопроса анкеты. Кандидат ещё должен пройти проверку надёжности имени.
    package enum Identity {
        case excluded
        case channel(String?)
        case candidate(scoped: String, unscoped: String)

        package var scopedKey: String {
            if case .candidate(let key, _) = self { return key }
            return ""
        }

        package var unscopedKey: String {
            if case .candidate(_, let key) = self { return key }
            return ""
        }
    }

    /// Один допуск для создания правила, сопоставления, запроса истории и анкеты.
    /// Признак канала проверяем до исключения переводов и снятий, так как
    /// при сверке холдов для них тоже нужен точный отпечаток. Заголовок
    /// «CARD PAYMENT» может пересекаться с признаком перевода «PAYMENT FROM».
    package func identity(originalKey: String? = nil) -> Identity {
        guard !isSeparateFee else { return .excluded }
        let initial = originalKey ?? MerchantNormalizer.key(original.merchantRaw)
        if let channel = RuleMerchantKey.channel(initial, raw: original.merchantRaw) { return channel }
        let raw = transaction.merchantRaw
        let cleaned = changed ? MerchantNormalizer.key(raw) : initial
        if changed, let channel = RuleMerchantKey.channel(cleaned, raw: raw) { return channel }
        if let tail = MerchantNormalizer.possibleChannelAfterPlace(raw),
           let channel = RuleMerchantKey.channel(MerchantNormalizer.key(tail), raw: tail) {
            return channel
        }
        guard original.allowsMerchantKey, !changed || transaction.allowsMerchantKey else { return .excluded }

        var unscoped = RuleMerchantKey.preservingService(cleaned, raw: raw)
        var scoped = unscoped
        if !transaction.amount.isNegative {
            let name = FinanceTransaction.withoutRefundMarker(raw)
            if name != raw {
                let key = MerchantNormalizer.key(name)
                if let channel = RuleMerchantKey.channel(key, raw: name) { return channel }
                scoped = RuleMerchantKey.preservingService(key, raw: raw)
                // Старый ключ возврата мог потерять всё имя за кодом страны.
                // Сохраняем такое совпадение только для предупреждения о слабом
                // ключе. Проверка того же имени в правиле исключает назначение.
                let legacy = RuleMerchantKey.preservingService(initial, raw: raw)
                if changed, !legacy.isEmpty, !RuleMerchantKey.isReliableMatch(saved: legacy, current: scoped, raw: raw) {
                    unscoped = legacy
                }
            }
        }
        return .candidate(scoped: scoped, unscoped: unscoped)
    }

    /// Порядок слов существенен. Неполную фразу и аналогичный текст внутри
    /// названия не удаляем. Пометка возврата остаётся для правил без стороны.
    private static let paymentPrefixes = [
        "bank card payment", "payment by bank card", "card payment",
        "оплата банковской картой", "оплата по банковской карте", "оплата картой",
    ].map { $0.split(separator: " ").map(String.init) }

    /// Заголовок может идти до или после страны и города. Проверяем служебную
    /// часть до удаления, чтобы не убрать слово BANK из названия продавца.
    /// Пометку возврата сохраняем для правил без условия стороны.
    private static func withoutPaymentPrefix(_ raw: String) -> String? {
        let words = raw.split { $0.isWhitespace || "-–—/:_,*".contains($0) }
        let tokens = words.map { $0.lowercased() }
        for offset in tokens.indices {
            let tail = tokens[offset...]
            guard let prefix = paymentPrefixes.first(where: { tail.starts(with: $0) }) else { continue }
            let leading = raw[..<words[offset].startIndex]
            let end = offset + prefix.count
            let start = end < words.count ? words[end].startIndex : raw.endIndex
            let name = String(raw[start...])
            let context = FinanceTransaction.withoutRefundMarker(String(leading))
            guard MerchantNormalizer.isPaymentContext(context) else { return nil }
            return MerchantNormalizer.withoutPaymentPlace(String(leading) + " " + name)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    /// Пометка относится только к списанию. В английских описаниях требуем
    /// явную метку с двоеточием, чтобы не принять NO FEE за комиссию.
    private static func feeMarker(in item: FinanceTransaction) -> String? {
        guard item.amount.isNegative else { return nil }
        if BankOperation.isSeparateFee(item) {
            let raw = item.merchantRaw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            return raw.hasPrefix("ОПЛАТА") ? "ОПЛАТА КОМИССИИ" : "КОМИССИЯ"
        }
        if let match = item.merchantRaw.prefixMatch(of: /(?i)^\s*(fee|commission)\s*:/) {
            return match.1.uppercased() + ":"
        }
        return nil
    }
}
