import Foundation

/// Граница известных заголовков карточного платежа. Пробелы внутри служебной
/// фразы ненадёжны, внутри имени продавца они могут различать сервисы.
/// Сохранённое описание и отпечаток не зависят от результата разбора.
struct CardPaymentHeader {
    private static let phrases = [
        "bank card payment", "payment by bank card", "card payment",
        "оплата банковской картой", "оплата по банковской карте", "оплата картой",
    ].map { $0.filter { !$0.isWhitespace } }

    /// Имя для правил можно выделить только на границе слова. Сохраняем
    /// пометку возврата, пунктуацию и собственный BANK получателя.
    let name: String?
    /// При слипшихся словах остаток годится для проверки полного маркера
    /// комиссии, перевода или канала, но не как новое имя магазина.
    let recipient: String
    /// Последнее слово заголовка может целиком принадлежать имени, как в CARDPAYMENTS.
    let lastWord: Substring
    /// Место или валюта могут скрыть получателя в исходном ключе.
    let excludesMerchant: Bool
    private let endsInPayment: Bool

    init?(_ raw: String) {
        let words = raw.split { !$0.isLetter && !$0.isNumber }
        for start in words.indices {
            var header = ""
            for end in words.indices[start...] {
                header += words[end].lowercased()
                guard let prefix = Self.phrases.first(where: { header.hasPrefix($0) }) else {
                    if !Self.phrases.contains(where: { $0.hasPrefix(header) }) { break }
                    continue
                }
                let leading = String(raw[..<words[start].startIndex])
                lastWord = words[end]
                endsInPayment = prefix.hasSuffix("payment")
                let afterWord = raw[lastWord.endIndex...]
                let hasBoundary = header == prefix
                let remainder = hasBoundary
                    ? String(afterWord.drop { $0.isWhitespace || "-–—/:_,*".contains($0) })
                    : String(header.dropFirst(prefix.count)) + afterWord
                guard MerchantNormalizer.isPaymentContext(FinanceTransaction.withoutRefundMarker(leading)) else {
                    // Валюта перед заголовком не разрешает выделить новое имя.
                    // За кодом страны исходный ключ мог потерять получателя целиком.
                    let payment = RuleMerchantKey.withoutPaymentMarkers(String(afterWord))
                    let lostName = MerchantNormalizer.withoutPaymentPlace(payment) != payment
                        && MerchantNormalizer.isPaymentContext(RuleMerchantKey.withoutPaymentMarkers(leading))
                    let candidate = leading + " " + remainder
                    guard lostName || RuleMerchantKey.payByCardWithoutRecipient(in: candidate)
                            || RuleMerchantKey.payByCardBeforeCity(candidate) != nil else { return nil }
                    excludesMerchant = true
                    name = nil
                    recipient = ""
                    return
                }
                recipient = MerchantNormalizer.withoutPaymentPlace(remainder)
                let payment = hasBoundary
                    ? (leading + " " + remainder).trimmingCharacters(in: .whitespacesAndNewlines)
                    : remainder
                let cleaned = payment == remainder ? recipient : MerchantNormalizer.withoutPaymentPlace(payment)
                // Без города за место можно принять «BLR PAY» или «BLR TRANSPORT»,
                // даже если код страны слипся с последним словом заголовка.
                let channel = RuleMerchantKey.payByCardBeforeCity(payment)
                excludesMerchant = channel != nil
                    || (cleaned != payment && RuleMerchantKey.payByCardWithoutRecipient(in: payment))
                if !hasBoundary {
                    name = nil
                } else if excludesMerchant && CategoryRule.Condition.containsWord("TRANSPORT PAYBYCARD", in: payment) {
                    // Сохраняем полную фразу проезда, но не имя города вроде SANTA.
                    name = payment
                } else {
                    name = channel ?? cleaned
                }
                return
            }
        }
        return nil
    }

    private static let transfers = Set(
        (TransferWords.all + OwnTransfers.phrases + ["person to person", "р2р", "между счетами физических лиц"])
            .map { $0.filter { !$0.isWhitespace } }
    )

    /// В «CARD PAY MENT FROM» слово PAYMENT принадлежит двум служебным
    /// фразам. Проверяем остаток до потери этой связи. Это только запрет
    /// переноса правила, не разрешение связать два счёта переводом.
    var indicatesTransfer: Bool {
        if endsInPayment, BankOperation.marker(in: recipient[...], among: ["from"]) != nil { return true }
        return BankOperation.marker(in: recipient[...], among: Self.transfers) != nil
    }
}
