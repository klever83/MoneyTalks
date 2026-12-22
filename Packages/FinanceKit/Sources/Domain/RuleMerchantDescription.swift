import Foundation

/// Представление строки для сопоставления правил. В исходной операции остаются
/// банковское описание, отображаемое название и отпечаток импорта.
package struct RuleMerchantDescription {
    private let original: FinanceTransaction
    package let transaction: FinanceTransaction
    private let feePayment: String?

    /// Только списание может получить категорию комиссии. При возврате её
    /// описание всё равно определяет канал для сверки с холдом.
    package var isSeparateFee: Bool { original.amount.isNegative && feePayment != nil }

    /// Строка комиссии может содержать имя продавца из покупки. С правилами сверяем
    /// только пометку комиссии. У покупки убираем только известный заголовок,
    /// чтобы BANK внутри оставшегося имени продолжал обозначать сервис.
    package init(_ item: FinanceTransaction) {
        original = item
        var result = item
        let name = Self.withoutPaymentPrefix(item.merchantRaw)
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
                ? name : Self.withoutPaymentPrefix(item.merchantNormalized) ?? item.merchantNormalized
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
        if purpose == .holdMatching, let feePayment {
            raw = Self.withoutPaymentPrefix(feePayment) ?? feePayment
        } else {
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
        if let restriction = Self.restrictionAfterHeader(feePayment ?? original.merchantRaw) { return restriction }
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

    /// Порядок слов существенен. Неполную фразу и аналогичный текст внутри
    /// названия не удаляем. Пометка возврата остаётся для правил без стороны.
    private static let paymentPrefixes = [
        "bank card payment", "payment by bank card", "card payment",
        "оплата банковской картой", "оплата по банковской карте", "оплата картой",
    ].map { $0.split(separator: " ").map(String.init) }

    private static let compactHeaders = paymentPrefixes.map { $0.joined() }

    /// Отпечаток игнорирует пробелы. Проверяем остаток после полного известного
    /// заголовка уже в первом файле, независимо от присутствия холда в истории.
    /// Такая проверка только запрещает обучение. Новый ключ магазина по слитному
    /// заголовку не строим, чтобы случайно не объединить разные названия.
    private static func restrictionAfterHeader(_ raw: String) -> Identity? {
        let words = raw.split { !$0.isLetter && !$0.isNumber }
        var header = ""
        for start in words.indices {
            header.removeAll(keepingCapacity: true)
            for end in words.indices[start...] {
                header += words[end].lowercased()
                if let prefix = compactHeaders.first(where: { header.hasPrefix($0) }) {
                    let before = String(raw[..<words[start].startIndex])
                    let afterWord = raw[words[end].endIndex...]
                    let remainder = String(header.dropFirst(prefix.count)) + " " + afterWord
                    guard MerchantNormalizer.isPaymentContext(FinanceTransaction.withoutRefundMarker(before)) else {
                        // Даже с валютой перед заголовком можно исключить платёж
                        // без получателя. Заново строить ключ по остатку нельзя.
                        return RuleMerchantKey.payByCardWithoutRecipient(in: before + " " + remainder) ? .excluded : nil
                    }
                    let name = MerchantNormalizer.withoutPaymentPlace(remainder)
                    // Перед получателем место убирается по подтверждённому
                    // заголовку, после номера — по обычным правилам выписки.
                    let key = MerchantNormalizer.key(name)
                    if let channel = RuleMerchantKey.wholeChannel(key) { return channel }
                    // В «CARDPAYMENTS PAYBYCARD» буква S завершает первое слово.
                    // У слитного «CARDPAYMENTPAYBYCARD» канал занимает весь остаток.
                    if header != prefix, !RuleMerchantKey.payByCardWithoutRecipient(in: name),
                       RuleMerchantKey.payByCardWithoutRecipient(in: String(afterWord)) {
                        return nil
                    }
                    // Слитная служебная фраза не должна усиливать пустое
                    // имя, номер терминала или общее слово вроде SHOP.
                    return RuleMerchantKey.canLearn(key, raw: name) ? nil : .excluded
                }
                if !compactHeaders.contains(where: { $0.hasPrefix(header) }) { break }
            }
        }
        return nil
    }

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
}
