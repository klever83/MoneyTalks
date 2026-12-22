import Foundation

/// Представление строки для сопоставления правил. В исходной операции остаются
/// банковское описание, отображаемое название и отпечаток импорта.
package struct RuleMerchantDescription {
    private let original: FinanceTransaction
    package let transaction: FinanceTransaction
    private let feePayment: String?
    private let header: CardPaymentHeader?

    /// Только списание может получить категорию комиссии. При возврате её
    /// описание всё равно определяет канал для сверки с холдом.
    package var isSeparateFee: Bool { original.amount.isNegative && feePayment != nil }

    /// Строка комиссии может содержать имя продавца из покупки. С правилами сверяем
    /// только пометку комиссии. У покупки убираем только известный заголовок,
    /// чтобы BANK внутри оставшегося имени продолжал обозначать сервис.
    package init(_ item: FinanceTransaction) {
        original = item
        var result = item
        header = CardPaymentHeader(item.merchantRaw)
        // Если заголовок относится к платежу после комиссии, он нужен при
        // проверке канала. Сначала отделяем комиссию по исходному описанию.
        let fee = BankOperation.separateFee(in: item.merchantRaw, header: header)
        feePayment = fee?.payment
        if item.amount.isNegative, let marker = fee?.marker {
            result.merchantRaw = marker
            result.merchantNormalized = marker
        } else if let name = Self.ruleName(item.merchantRaw, header: header) {
            result.merchantRaw = name
            result.merchantNormalized = item.merchantNormalized == item.merchantRaw
                ? name : Self.ruleName(item.merchantNormalized, header: CardPaymentHeader(item.merchantNormalized))
                    ?? item.merchantNormalized
        }
        transaction = result
    }

    /// Заголовок уже учёл место операции. Повторный разбор мог бы принять
    /// имя в «CARDPAYMENT BLR MINSK PAYBYCARD.BY LUNA» за второй город.
    private static func ruleName(_ raw: String, header: CardPaymentHeader?) -> String? {
        if let header { return header.name }
        return RuleMerchantKey.payByCardBeforeCity(raw)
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
        // Метка комиссии между заголовком и получателем не отменяет
        // контекст карточного платежа, в том числе у «SMS123».
        if purpose == .holdMatching, header != nil, let feePayment,
           let channel = Self.channelAfterHeader(feePayment) { return channel }
        let (payment, raw) = purpose == .holdMatching ? holdPayment : (header, transaction.merchantRaw)
        let changed = raw != original.merchantRaw
        let cleaned = changed ? MerchantNormalizer.key(raw) : initial
        if changed, let channel = RuleMerchantKey.channel(cleaned, raw: raw) { return channel }
        if let tail = MerchantNormalizer.possibleChannelAfterPlace(raw),
           let channel = RuleMerchantKey.channel(MerchantNormalizer.key(tail), raw: tail) {
            return channel
        }
        // Даже правильно отделённый заголовок важен для «INTERNET123»:
        // без контекста платежа такое имя может принадлежать магазину.
        if let payment, let restriction = Self.restrictionAfterHeader(payment) { return restriction }
        guard !isSeparateFee, header?.indicatesTransfer != true,
              original.allowsMerchantKey, !changed || transaction.allowsMerchantKey else { return .excluded }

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

    /// Для нестрогой сверки холдов нужен получатель, а не только заголовок
    /// и номер. Название магазина здесь не обязано подходить для обучения.
    /// У комиссии учитываем платёж за меткой, а не саму метку.
    package var hasHoldName: Bool {
        let (payment, name) = holdPayment
        if let payment, payment.name == nil, Self.restrictionAfterHeader(payment) != nil { return false }
        return !MerchantNormalizer.key(name).isEmpty
    }

    /// Канал и наличие имени сверяем в одной и той же части описания.
    private var holdPayment: (header: CardPaymentHeader?, name: String) {
        guard let feePayment else { return (header, transaction.merchantRaw) }
        let payment = CardPaymentHeader(feePayment)
        return (payment, payment?.name ?? feePayment)
    }

    private static func channelAfterHeader(_ raw: String) -> Identity? {
        let recipient = MerchantNormalizer.withoutPaymentPlace(raw)
        return RuleMerchantKey.wholeChannel(MerchantNormalizer.key(recipient))
    }

    /// Без границы между заголовком и именем проверяем остаток только
    /// для запрета обучения и распознавания канала. Имя не достраиваем.
    private static func restrictionAfterHeader(_ header: CardPaymentHeader) -> Identity? {
        let name = header.recipient
        let key = MerchantNormalizer.key(name)
        if let channel = RuleMerchantKey.wholeChannel(key) { return channel }
        guard !header.excludesMerchant else { return .excluded }
        // Слабое имя за отделённым заголовком оставляем для проверки
        // старого правила. Оно может требовать выбора даже без обучения.
        guard header.name == nil else { return nil }
        let raw = header.lastWord.base
        let afterWord = raw[header.lastWord.endIndex...]
        let tail: String
        let source: String
        if !RuleMerchantKey.payByCardWithoutRecipient(in: name),
           RuleMerchantKey.payByCardWithoutRecipient(in: String(afterWord)) {
            // В «CARDPAYMENTS PAYBYCARD» слово CARDPAYMENTS относится к имени.
            // В ключе должны остаться оба слова, даже если между ними был город.
            let payment = RuleMerchantKey.withoutPaymentMarkers(String(afterWord))
            tail = String(header.lastWord) + " " + MerchantNormalizer.withoutPaymentPlace(payment)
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
}
