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
    /// В отдельной строке комиссии различаем метку для категории и описание
    /// самого платежа для сверки холдов. Перед меткой допустимы только служебные
    /// слова и место операции. У английской метки обязательно двоеточие.
    static func separateFee(in raw: String) -> (marker: String, payment: String)? {
        let pattern = /(?i)\b(комиссия(?:\s*:|\s+за\b)|оплата\s+комиссии\b(?:\s+за\b)?|(?:fee|commission)\s*:)/
        guard let match = raw.firstMatch(of: pattern) else { return nil }
        let prefix = String(raw[..<match.range.lowerBound])
        if !prefix.isEmpty {
            guard !prefix.contains(/(?i)\bno\s*$/), MerchantNormalizer.isPaymentContext(prefix) else { return nil }
        }
        let label = match.1.uppercased()
        let marker: String
        if label.hasPrefix("ОПЛАТА") { marker = "ОПЛАТА КОМИССИИ" }
        else if label.hasPrefix("КОМИССИЯ") { marker = "КОМИССИЯ" }
        else { marker = label.hasPrefix("FEE") ? "FEE:" : "COMMISSION:" }
        // Разделитель после «Оплата комиссии» не должен заслонить начальный код страны.
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":–—-"))
        let payment = raw[match.range.upperBound...].trimmingCharacters(in: separators)
        return (marker, payment)
    }

    /// MCC выдачи наличных: в отделении банка и в банкомате.
    static let cashMCC: Set<Int> = [6010, 6011]

    /// Признак комиссии исключает автоматическую пару перевода или снятия
    /// даже с MCC банкомата. Для категории отдельно проверяем метку и знак суммы.
    /// «NO FEE» и «NO COMMISSION» исключаем до поиска меток, сохраняя
    /// остальной текст на случай отдельной комиссии за такой платёж.
    package static func isFee(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if lowered.contains("комисс") || lowered.contains(/\bплата\s+за\b/) { return true }
        guard lowered.contains("fee") || lowered.contains("commission") else { return false }
        let remaining = lowered.replacing(/\bno\s+(?:fee|commission)\b/, with: "")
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
