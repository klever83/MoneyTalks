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
    let afterWord: Substring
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
                guard MerchantNormalizer.isPaymentContext(FinanceTransaction.withoutRefundMarker(leading))
                else { return nil }
                endsInPayment = prefix.hasSuffix("payment")
                afterWord = raw[words[end].endIndex...]
                let suffix = afterWord.drop { $0.isWhitespace || "-–—/:_,*".contains($0) }
                if header == prefix {
                    name = MerchantNormalizer.withoutPaymentPlace(leading + " " + suffix)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    recipient = MerchantNormalizer.withoutPaymentPlace(String(suffix))
                } else {
                    name = nil
                    recipient = MerchantNormalizer.withoutPaymentPlace(String(header.dropFirst(prefix.count)) + afterWord)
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
