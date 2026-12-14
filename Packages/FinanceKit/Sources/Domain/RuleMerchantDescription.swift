import Foundation

/// Представление строки для сопоставления правил. В исходной операции остаются
/// банковское описание, отображаемое название и отпечаток импорта.
package struct RuleMerchantDescription {
    package let transaction: FinanceTransaction
    package let isSeparateFee: Bool
    let changed: Bool

    /// Строка комиссии может содержать имя продавца из покупки. С правилами сверяем
    /// только пометку комиссии. У покупки убираем только известный заголовок,
    /// чтобы BANK внутри оставшегося имени продолжал обозначать сервис.
    package init(_ item: FinanceTransaction) {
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

    /// Внешний кеш содержит ключ полного описания. После отделения заголовка
    /// он неприменим даже для правила, сохранённого без условия стороны.
    func unscopedKey(using original: () -> String) -> String {
        let raw = transaction.merchantRaw
        return RuleMerchantKey.preservingService(changed ? MerchantNormalizer.key(raw) : original(), raw: raw)
    }

    /// Порядок слов существенен. Неполную фразу и аналогичный текст внутри
    /// названия не удаляем. Пометка возврата остаётся для правил без стороны.
    private static let paymentPrefixes = [
        "bank card payment", "payment by bank card", "card payment",
        "оплата банковской картой", "оплата по банковской карте", "оплата картой",
    ].map { $0.split(separator: " ").map(String.init) }

    /// Перед заголовком допускаются только пометка возврата либо пустой по
    /// правилам выписки контекст, например «Retail BLR MINSK». Сам контекст
    /// сохраняем для разбора места и старых правил. Многоточие в начале имени
    /// указывает на обрезку, поэтому не считаем его разделителем заголовка.
    private static func withoutPaymentPrefix(_ raw: String) -> String? {
        let words = raw.split { $0.isWhitespace || "-–—/:_,*".contains($0) }
        let tokens = words.map { $0.lowercased() }
        for offset in tokens.indices {
            let tail = tokens[offset...]
            guard let prefix = paymentPrefixes.first(where: { tail.starts(with: $0) }) else { continue }
            let leading = raw[..<words[offset].startIndex]
            let before = tokens[..<offset]
            guard before.isEmpty || before == ["refund"] || before == ["возврат", "покупки"]
                    || MerchantNormalizer.key(String(leading)).isEmpty else { return nil }
            let end = offset + prefix.count
            let start = end < words.count ? words[end].startIndex : raw.endIndex
            return String(leading) + raw[start...]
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
