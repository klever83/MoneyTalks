import Foundation

package extension FinanceTransaction {
    /// Возврат покупки уменьшает расходы, хотя сумма в выписке положительная.
    var merchantSide: FinanceCategory.Kind {
        if amount.isNegative { return .expense }
        return merchantRaw.contains(/(?i)\b(?:возврат|refund)\b/) ? .expense : .income
    }

    /// Запрет из исходного описания сохраняется после отделения заголовка.
    /// Разделители разбираем только для проверки признаков перевода, без
    /// изменения имени продавца, сохранённого описания и отпечатка.
    var allowsMerchantKey: Bool {
        guard kind != .transfer, transferPairID == nil, deletedAt == nil, !amount.isZero,
              !BankOperation.isFee(merchantRaw), !BankOperation.isCashOperation(self),
              !OwnTransfers.matches(self) else { return false }
        let text = merchantRaw.split { $0.isWhitespace || "-–—/:_,*".contains($0) }.joined(separator: " ")
        guard !TransferWords.appear(in: text) else { return false }
        if text != merchantRaw {
            var compact = self
            compact.merchantRaw = text
            guard !OwnTransfers.matches(compact) else { return false }
        }
        // У некоторых банков вместо названия места остаётся только вид услуги.
        return !text.contains(/(?i)\b(?:р2р|person to person|между счетами физических лиц|услуг банка|единого вознаграждения)\b/)
    }

    /// Одни и те же пометки допустимы рядом с местом операции и с именем продавца.
    /// В исходном описании они нужны для определения стороны и для правил без стороны.
    static func withoutRefundMarker(_ raw: String) -> String {
        raw.replacing(/(?i)\b(?:возврат\s+(?:покупки|товара)|refund)\b/, with: " ")
    }
}

/// Общие признаки для импорта и применения правил к ранее загруженным операциям.
package enum BankOperation {
    /// Находит самый длинный полный маркер в начале фрагмента, сохраняя
    /// границу в исходном тексте. Пробелы разрешены и между буквами,
    /// но часть слова вроде COMMISSIONER не считается комиссией.
    static func marker(in raw: Substring, among names: Set<String>) -> (name: String, rest: Substring)? {
        var rest = raw
        var token = ""
        var result: (String, Substring)?
        while !rest.isEmpty {
            let word = rest.prefix { $0.isLetter || $0.isNumber }
            guard !word.isEmpty else { break }
            token += word.lowercased()
            rest = rest[word.endIndex...]
            if names.contains(token) { result = (token, rest) }
            guard rest.first?.isWhitespace == true, names.contains(where: { $0.hasPrefix(token) && $0 != token })
            else { break }
            rest = rest.drop(while: \.isWhitespace)
        }
        return result
    }

    private static let feeMarkers: Set<String> = [
        "fee", "commission", "комиссия", "комиссияза", "оплатакомиссии", "оплатакомиссииза",
    ]

    /// Строку комиссии проверяем целиком и после заголовка, даже если
    /// последняя буква заголовка и первая буква комиссии попали в одно слово.
    static func separateFee(in raw: String, header: CardPaymentHeader?) -> (marker: String, payment: String)? {
        explicitFee(in: raw) ?? header.flatMap { explicitFee(in: $0.recipient) }
    }

    /// Английская метка и одиночное «Комиссия» требуют двоеточия.
    /// Перед меткой допустимы только служебные слова и место операции.
    private static func explicitFee(in raw: String) -> (marker: String, payment: String)? {
        for word in raw.split(whereSeparator: { !$0.isLetter && !$0.isNumber }) {
            guard let match = marker(in: raw[word.startIndex...], among: feeMarkers) else { continue }
            let prefix = String(raw[..<word.startIndex])
            guard !prefix.contains(/(?i)\bno\s*$/), MerchantNormalizer.isPaymentContext(prefix) else { return nil }
            let rest = match.rest.drop(while: \.isWhitespace)
            let label: String
            switch match.name {
            case "fee", "commission", "комиссия":
                guard rest.first == ":" else { return nil }
                label = match.name.uppercased() + (match.name == "комиссия" ? "" : ":")
            case "комиссияза": label = "КОМИССИЯ"
            default: label = "ОПЛАТА КОМИССИИ"
            }
            let payment = rest.drop { $0.isWhitespace || ":–—-".contains($0) }
            return (label, String(payment))
        }
        return nil
    }

    /// MCC выдачи наличных: в отделении банка и в банкомате.
    static let cashMCC: Set<Int> = [6010, 6011]

    /// Свёрнутые пробелы в NO FEE и NO COMMISSION не меняют смысла пометки.
    /// Она не обозначает ни отдельную комиссию, ни получателя платежа.
    static func withoutFeeNegation(_ text: String) -> String {
        guard text.contains("n") || text.contains("N") else { return text }
        var rest = text[...]
        var result = ""
        for match in text.matches(of: /\b[nN]/) {
            let start = match.range.lowerBound
            guard start >= rest.startIndex,
                  let negation = marker(in: rest[start...], among: ["nofee", "nocommission"]) else { continue }
            result += rest[..<start] + " "
            rest = negation.rest
        }
        return result.isEmpty ? text : result + rest
    }

    /// Признак комиссии исключает автоматическую пару перевода или снятия
    /// даже с MCC банкомата. Для категории отдельно проверяем метку и знак суммы.
    /// «NO FEE» и «NO COMMISSION» исключаем до поиска меток, сохраняя
    /// остальной текст на случай отдельной комиссии за такой платёж.
    package static func isFee(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if lowered.contains("комисс") || lowered.contains(/\bплата\s+за\b/) { return true }
        let english = lowered.contains("fee") || lowered.contains("commission")
        guard english || text.contains(":") || lowered.contains("к") else { return false }
        let header = CardPaymentHeader(text)
        if separateFee(in: text, header: header) != nil { return true }
        guard english else { return false }
        // В «PAYMENTNO FEE» граница отрицания видна только после разбора
        // заголовка. Отдельная метка позднее в строке остаётся значимой.
        let recipient = header?.recipient.lowercased() ?? lowered
        let remaining = withoutFeeNegation(recipient)
        return remaining.contains(/\bfee\b|\bcommission\s*:/)
    }

    /// Определяет операции с наличными по MCC, а при его отсутствии по описанию банка.
    package static func isCashOperation(_ transaction: FinanceTransaction) -> Bool {
        if isFee(transaction.merchantRaw) { return false }
        // MCC точнее текста: с кодом покупки («ATM SHOP», магазин «PST 1») это не наличные.
        if let mcc = transaction.mcc { return cashMCC.contains(mcc) }
        let text = transaction.merchantRaw
        // Приорбанк, выписка по контракту: тип операции в начале описания, `ATM BLR GOMEL …`, `Cash BLR Minsk Dop.ofis …`.
        // Банкоматы других банков с кодом банка: `ATMTBK GM11 GOMEL …`, `ATMALF GM08 ALMI`.
        if text.contains(/^(?:ATM(?:[A-Z]{3})?|Cash)\s/) { return true }
        // Приорбанк, выписка по счёту: касса допофиса, `Dop fis 101-19 PRK 2 BLR, Minsk`
        // (суммы вроде 2 850 = 1 000 USD × 2,85: покупка наличной валюты или снятие).
        if text.contains(/^(?i:dop\.?\s?fis)\s/) { return true }
        // Приорбанк, выписка по счёту: банкомат словом в названии (`CBU-301/14 BAPB ATM BLR, GOMEL`),
        // взнос через терминал (`CASH-IN 123`, `PST 123`). Взнос бывает только поступлением на карту.
        if text.contains(/\bATM\b/) { return true }
        if !transaction.amount.isNegative, text.contains(/^(?:CASH-IN|PST)\s+\d/) { return true }
        let lowered = text.lowercased()
        return [
            "выдача наличных", "снятие наличных", "получение наличных", "получение денег в банкомате",
            "взнос наличных", "взнос наличными", "внесение наличных",
        ].contains { lowered.contains($0) }
    }
}
