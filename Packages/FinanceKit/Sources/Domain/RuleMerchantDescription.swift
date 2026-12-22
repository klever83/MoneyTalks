import Foundation

/// Представление строки для сопоставления правил. В исходной операции остаются
/// банковское описание, отображаемое название и отпечаток импорта.
package struct RuleMerchantDescription {
    private let original: FinanceTransaction
    package let transaction: FinanceTransaction
    private let feePayment: String?
    private let header: PaymentHeader?

    /// Только списание может получить категорию комиссии. При возврате её
    /// описание всё равно определяет канал для сверки с холдом.
    package var isSeparateFee: Bool { original.amount.isNegative && feePayment != nil }

    /// Строка комиссии может содержать имя продавца из покупки. С правилами сверяем
    /// только пометку комиссии. У покупки убираем только известный заголовок,
    /// чтобы BANK внутри оставшегося имени продолжал обозначать сервис.
    package init(_ item: FinanceTransaction) {
        original = item
        var result = item
        header = Self.paymentHeader(item.merchantRaw)
        let name = header?.name
        // Если заголовок относится к платежу после комиссии, он нужен при
        // проверке канала. Сначала отделяем комиссию по исходному описанию.
        let fee = BankOperation.separateFee(in: item.merchantRaw) ?? name.flatMap { BankOperation.separateFee(in: $0) }
        feePayment = fee?.payment
        if item.amount.isNegative, let marker = fee?.marker {
            result.merchantRaw = marker
            result.merchantNormalized = marker
        } else if let name {
            result.merchantRaw = name
            result.merchantNormalized = item.merchantNormalized == item.merchantRaw
                ? name : Self.paymentHeader(item.merchantNormalized)?.name ?? item.merchantNormalized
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

    /// Для категории комиссия самостоятельна. Для сверки холда одинаковая
    /// комиссия за разные платежи канала требует точного отпечатка.
    package enum Purpose {
        case categorization
        case holdMatching
    }

    /// Проверяем канал до исключения переводов и снятий. При сверке проверяем
    /// также платёж за меткой комиссии, не открывая для него обучение.
    /// Заголовок «CARD PAYMENT» может пересекаться с признаком «PAYMENT FROM»,
    /// поэтому запрет из исходной строки сохраняется и после её очистки.
    package func identity(for purpose: Purpose = .categorization, originalKey: String? = nil) -> Identity {
        guard !isSeparateFee || purpose == .holdMatching else { return .excluded }
        if let channel = original.holdChannel { return .channel(channel.key) }
        let initial = originalKey ?? MerchantNormalizer.key(original.merchantRaw)
        if let channel = RuleMerchantKey.channel(initial, raw: original.merchantRaw) { return channel }
        let raw: String
        let payment: PaymentHeader?
        if purpose == .holdMatching, let feePayment {
            // Метка комиссии между заголовком и получателем не отменяет
            // контекст карточного платежа, в том числе у «SMS123».
            if header?.name != nil, let channel = Self.channelAfterHeader(feePayment) { return channel }
            payment = Self.paymentHeader(feePayment)
            raw = payment?.name ?? feePayment
        } else {
            payment = header
            raw = transaction.merchantRaw
        }
        let changed = raw != original.merchantRaw
        let cleaned = changed ? MerchantNormalizer.key(raw) : initial
        if changed, let channel = RuleMerchantKey.channel(cleaned, raw: raw) { return channel }
        if let tail = MerchantNormalizer.possibleChannelAfterPlace(raw),
           let channel = RuleMerchantKey.channel(MerchantNormalizer.key(tail), raw: tail) {
            return channel
        }
        // Даже правильно отделённый заголовок важен для «INTERNET123»:
        // без контекста платежа такое имя может принадлежать магазину.
        if let restriction = payment?.restriction { return restriction }
        guard !isSeparateFee, original.allowsMerchantKey, !changed || transaction.allowsMerchantKey else { return .excluded }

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

    /// У распознанного заголовка один раз определяем и имя для правил,
    /// и ограничения канала. Слабое имя тоже сохраняем для проверки старого
    /// правила: совпадение может требовать выбора, даже когда обучение запрещено.
    private struct PaymentHeader {
        let name: String?
        let restriction: Identity?
    }

    private static let compactHeaders = [
        "bank card payment", "payment by bank card", "card payment",
        "оплата банковской картой", "оплата по банковской карте", "оплата картой",
    ].map { $0.filter { !$0.isWhitespace } }

    private static func channelAfterHeader(_ raw: String) -> Identity? {
        let recipient = MerchantNormalizer.withoutPaymentPlace(raw)
        return RuleMerchantKey.wholeChannel(MerchantNormalizer.key(recipient))
    }

    /// Пробелы внутри служебной фразы могут пропасть при извлечении текста.
    /// Удаляем её только после служебной части строки и до границы слова.
    /// Сохраняем пометку возврата, пунктуацию имени и BANK самого продавца.
    private static func paymentHeader(_ raw: String) -> PaymentHeader? {
        let words = raw.split { !$0.isLetter && !$0.isNumber }
        var header = ""
        for start in words.indices {
            header.removeAll(keepingCapacity: true)
            for end in words.indices[start...] {
                header += words[end].lowercased()
                guard let prefix = compactHeaders.first(where: { header.hasPrefix($0) }) else {
                    if !compactHeaders.contains(where: { $0.hasPrefix(header) }) { break }
                    continue
                }
                let leading = String(raw[..<words[start].startIndex])
                let afterWord = raw[words[end].endIndex...]
                let remainder = String(header.dropFirst(prefix.count)) + " " + afterWord
                guard MerchantNormalizer.isPaymentContext(FinanceTransaction.withoutRefundMarker(leading)) else {
                    // Валюта перед заголовком не разрешает выделить новое имя.
                    // За кодом страны исходный ключ может потерять получателя целиком.
                    let payment = RuleMerchantKey.withoutPaymentMarkers(String(afterWord))
                    let lostName = MerchantNormalizer.withoutPaymentPlace(payment) != payment
                        && MerchantNormalizer.isPaymentContext(RuleMerchantKey.withoutPaymentMarkers(leading))
                    guard lostName || RuleMerchantKey.payByCardWithoutRecipient(in: leading + " " + remainder)
                    else { return nil }
                    return PaymentHeader(name: nil, restriction: .excluded)
                }
                if header == prefix {
                    let suffix = afterWord.drop { $0.isWhitespace || "-–—/:_,*".contains($0) }
                    let payment = (leading + " " + suffix).trimmingCharacters(in: .whitespacesAndNewlines)
                    let name = MerchantNormalizer.withoutPaymentPlace(payment)
                    let channel = channelAfterHeader(String(suffix))
                    // Без города за место можно принять «BLR PAY» или «BLR TRANSPORT».
                    // Для проезда сохраняем полную фразу. В остальных случаях город
                    // не должен стать названием магазина для встроенных правил.
                    if channel == nil, name != payment, RuleMerchantKey.payByCardWithoutRecipient(in: payment) {
                        let trip = CategoryRule.Condition.containsWord("TRANSPORT PAYBYCARD", in: payment)
                        return PaymentHeader(name: trip ? payment : name, restriction: .excluded)
                    }
                    return PaymentHeader(name: name, restriction: channel)
                }

                // Если заголовок слит ещё и со следующим словом, границу
                // продавца восстановить нельзя. Остаток может только запретить
                // обучение или указать канал, как в «ОплатаКартойINTERNET123».
                func restrictionAfterHeader() -> Identity? {
                    let name = MerchantNormalizer.withoutPaymentPlace(remainder)
                    // Перед получателем место убирается по подтверждённому
                    // заголовку, после номера — по обычным правилам выписки.
                    let key = MerchantNormalizer.key(name)
                    if let channel = RuleMerchantKey.wholeChannel(key) { return channel }
                    let tail: String
                    let source: String
                    if !RuleMerchantKey.payByCardWithoutRecipient(in: name),
                       RuleMerchantKey.payByCardWithoutRecipient(in: String(afterWord)) {
                        // В «CARDPAYMENTS PAYBYCARD» слово CARDPAYMENTS относится к имени.
                        // В ключе должны остаться оба слова, даже если между ними был город.
                        let payment = RuleMerchantKey.withoutPaymentMarkers(String(afterWord))
                        tail = String(words[end]) + " " + MerchantNormalizer.withoutPaymentPlace(payment)
                        source = FinanceTransaction.withoutRefundMarker(raw)
                    } else {
                        guard RuleMerchantKey.canLearn(key, raw: name) else { return .excluded }
                        tail = MerchantNormalizer.withoutPaymentPlace(String(afterWord))
                        source = raw
                    }
                    // Не допускаем потери получателя за городом или смешения
                    // разных банковских сервисов из-за BANK в заголовке.
                    let prefixText = String(raw[..<afterWord.startIndex])
                    guard !RuleMerchantKey.hasBankMarker(prefixText),
                          RuleMerchantKey.isReliableMatch(
                              saved: MerchantNormalizer.key(source), current: MerchantNormalizer.key(tail), raw: tail
                          ) else { return .excluded }
                    return nil
                }
                return PaymentHeader(name: nil, restriction: restrictionAfterHeader())
            }
        }
        return nil
    }
}
