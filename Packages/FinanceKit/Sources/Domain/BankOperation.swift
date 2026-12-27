import Foundation

package extension FinanceTransaction {
    /// Возврат покупки уменьшает расходы, хотя сумма в выписке положительная.
    var merchantSide: FinanceCategory.Kind {
        if amount.isNegative { return .expense }
        return merchantRaw.contains(/(?i)\b(?:возврат|refund)\b/) ? .expense : .income
    }

    /// «Возврат» уже исключён нормализатором. Убираем и составную пометку банка,
    /// не меняя нормализацию сохранённых ключей и отпечатков операций.
    var ruleMerchantName: String {
        amount.isNegative ? merchantRaw
            : merchantRaw.replacing(/(?i)\b(?:возврат\s+(?:покупки|товара)|refund)\b/, with: " ")
    }

    var hasBankWord: Bool {
        CategoryRule.Condition.merchantWord("БАНК").matches(self)
            || (CategoryRule.Condition.merchantWord("BANK").matches(self)
                && !MerchantNormalizer.bankInPaymentHeaderOnly(merchantRaw))
    }

    var hasPayByCard: Bool {
        // PDF может разорвать название канала пробелом или переносом строки.
        merchantRaw.contains(/(?i)(?:^|[^\p{L}\p{N}])pay[\s.-]*bycard(?![\p{L}\p{N}])/)
    }

    var ruleMerchantKey: String {
        guard kind != .transfer, transferPairID == nil, deletedAt == nil, !amount.isZero,
              !BankOperation.isFee(merchantRaw), !BankOperation.isCashOperation(self),
              !OwnTransfers.matches(self), !TransferWords.appear(in: merchantRaw) else { return "" }
        // У некоторых банков вместо названия места остаётся только вид услуги.
        if merchantRaw.contains(/(?i)\b(?:р2р|person to person|между счетами физических лиц|услуг банка|единого вознаграждения)\b/) {
            return ""
        }
        let name = ruleMerchantName
        let key = MerchantNormalizer.key(name)
        // Нормализатор удаляет BANK и у составных названий. Иначе ответ для
        // BISTRO LIME распространялся бы на BISTRO LIME BANK.
        if hasBankWord { return "" }
        guard hasPayByCard else { return key }
        // Место отсекаем только для проверки, сохраняя ключи известных получателей.
        let text = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let channel = text.firstMatch(of: /(?i)\bpay[ .-]*bycard(?:\.by)?(?=[\s>]+[gг][.\s])/)
        let recipient = channel.map { MerchantNormalizer.key(String(text[..<$0.range.upperBound])) } ?? key
        // Канал без получателя не подходит для «всегда так». В «Retail BLR TRANSPORT
        // PAYBYCARD» нормализатор может принять TRANSPORT за город после кода страны.
        if recipient == "paybycard" || recipient == "pay bycard" || recipient == "transport paybycard" {
            guard CategoryRule.Condition.containsWord("TRANSPORT PAYBYCARD", in: text) else { return "" }
            return key == "paybycard" ? "transport paybycard" : key
        }
        return key
    }
}

/// Общие признаки для импорта и применения правил к ранее загруженным операциям.
package enum BankOperation {
    /// Отдельная строка комиссии Белинвестбанка содержит и название самой покупки.
    package static func isSeparateFee(_ transaction: FinanceTransaction) -> Bool {
        guard transaction.amount.isNegative else { return false }
        let text = transaction.merchantRaw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return text.contains(/^(?:КОМИССИЯ(?:\s*:|\s+ЗА\b)|ОПЛАТА КОМИССИИ\b)/)
    }

    /// MCC выдачи наличных: в отделении банка и в банкомате.
    static let cashMCC: Set<Int> = [6010, 6011]

    /// Операция с наличными: по MCC или по типу операции в описании банка.
    /// Комиссия за снятие или перевод — расход, а не сама операция, даже с MCC банкомата.
    /// «NO FEE» в описании P2P Приорбанка значит обратное и комиссией не считается.
    package static func isFee(_ text: String) -> Bool {
        let lowered = text.lowercased().replacingOccurrences(of: "no fee", with: "")
        return lowered.contains("комисс") || lowered.contains(/\bплата за\b/) || lowered.contains(/\bfee\b/)
    }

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
