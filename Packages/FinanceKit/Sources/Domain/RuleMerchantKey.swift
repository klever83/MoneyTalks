import Foundation

/// После миграций v12–v13 у правила без метаданных остался точный ключ
/// MerchantNormalizer. Номер для такого ключа выводим при чтении. В историю
/// не записываем промежуточные формы, отпечаток импорта остаётся прежним.
package struct RuleMerchantKey: Equatable, Sendable {
    package static let version = 6
    /// Начиная с этого формата магазин и банковский сервис имели разные ключи.
    package static let serviceVersion = 5
    package static let legacyVersion = 3

    /// Только эта форма допускает объединение покупок, возвратов и подсказок.
    package let current: String
    /// Прежние формы служат только для поиска правил и выявления конфликтов.
    package let lookupKeys: Set<String>

    /// Вычисляем формы из исходной операции. Повторный разбор сохранённого
    /// ключа может потерять часть имени или ошибочно убрать пометку возврата.
    package init?(_ item: FinanceTransaction) {
        let description = RuleMerchantDescription(item)
        let original = MerchantNormalizer.key(item.merchantRaw)
        guard case .candidate(let scoped, let unscoped) = description.identity(originalKey: original),
              Self.canLearn(scoped, raw: description.transaction.merchantRaw) else { return nil }
        current = Self.canonical(scoped)
        var keys: Set<String> = [current, Self.canonical(original)]
        if !item.amount.isNegative && item.merchantSide == .expense {
            // До появления условия стороны «refund» и «покупки» входили в ключ.
            keys.insert(Self.canonical(MerchantNormalizer.key(FinanceTransaction.withoutRefundMarker(item.merchantRaw))))
            keys.insert(Self.canonical(unscoped))
        }
        lookupKeys = keys
    }

    /// Совпадение по части строки или транслитерации произвольного названия небезопасно.
    /// В частности, у одного бренда могут быть такси, доставка и подписка.
    private static let variants: [String: String] = [
        "евроопт": "evroopt", "гиппо": "gippo", "соседи": "sosedi",
        "додо пицца": "dodo pizza", "dodopizza": "dodo pizza",
        "яндекс еда": "yandex eda", "yandexeda": "yandex eda",
        "яндекс go": "yandex go", "яндекс такси": "yandex taxi",
        "яндекс плюс": "yandex plus", "yandexplus": "yandex plus",
        "i shop wildberries": "wildberries", "ombshop ozon": "ozon",
        "pass r w": "pass rw",
    ]

    /// Префикс служит только запретом обучения. Восстанавливать потерянные
    /// буквы у обрезанного банком названия по нему нельзя.
    private static let names = Set(variants.keys).union(variants.values)
    private static let incomplete: Set<String> = {
        var result = Set<String>()
        for name in names {
            var prefix = name
            while prefix.count > 3 {
                prefix.removeLast()
                result.insert(prefix)
            }
        }
        return result.subtracting(names)
    }()

    private static let generic: Set<String> = [
        "shop", "store", "market", "supermarket", "магазин", "маркет", "супермаркет", "продукты",
        "cafe", "kafe", "кафе", "coffee", "restaurant", "restoran", "ресторан", "бар", "bar",
        "аптека", "apteka", "pharmacy", "hotel", "отель", "такси", "taxi", "transport",
        "www", "com", "online", "онлайн", "pay", "pos", "terminal", "терминал", "платеж", "платёж",
        "internet", "интернет", "service", "services", "сервис", "услуга", "товары", "платежи", "покупки",
        "ооо", "оао", "ип", "ooo", "llc", "ltd", "yandex", "яндекс", "mobile", "banking",
        "через", "via", "мобильный", "банкинг",
    ]

    /// Принимает уже разобранный ключ. Повторный разбор может принять часть имени за страну.
    package static func canonical(_ key: String) -> String {
        variants[key] ?? key
    }

    private static let bankWords: Set<Substring> = ["bank", "банк"]

    /// Слова выделяем до нормализации, независимо от регистра, цифр и разделителей.
    private static func words(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter }
    }

    package static func hasBankMarker(_ text: String) -> Bool {
        words(text).contains(where: bankWords.contains)
    }

    /// Если нормализатор отбросил признак банковского сервиса, восстанавливаем
    /// его до поиска вариантов написания. Если после удаления места остался
    /// только канал, слово BANK из отброшенного хвоста не даёт имени продавца.
    package static func preservingService(_ key: String, raw: String) -> String {
        guard !key.isEmpty, !MerchantNormalizer.channelKeys.contains(key),
              hasBankMarker(raw), !hasBankMarker(key) else { return key }
        return key + " bank"
    }

    /// Правило по слову или подстроке не должно распознать магазин внутри
    /// названия банка. Проверяем соседство с названием, а не любой BANK в строке:
    /// после банка выписка может указывать самостоятельное назначение платежа.
    static func isBankService(of key: String, raw: String) -> Bool {
        let tokens = words(raw)
        guard tokens.contains(where: bankWords.contains) else { return false }
        let name = words(key)
        guard let first = name.first, let last = name.last, !name.contains(where: bankWords.contains) else { return false }
        for index in tokens.indices where bankWords.contains(tokens[index]) {
            if tokens[..<index].last?.contains(last) == true || tokens[(index + 1)...].first?.contains(first) == true {
                return true
            }
        }
        return canonical(MerchantNormalizer.key(raw)) == canonical(key)
    }

    /// Названия каналов берём из общего перечня. Банковская пометка отличает
    /// канал с вводными словами от названия услуги, например «A1 internet».
    private static let channelNames: [String: String] = {
        var names: [String: String] = [:]
        for prefix in MerchantNormalizer.channelKeys where !prefix.contains(" ") {
            for suffix in ["bank", "banking", "банк", "банкинг"] {
                names[prefix + suffix] = prefix
            }
        }
        return names
    }()

    /// PDF может разбить слово пробелами. Собираем только полное название
    /// известного канала на границах слов, пока начало есть в том же словаре.
    /// Префикс сам по себе не доказывает наличие канала.
    private static let channelPrefixes = Set(channelNames.keys.flatMap { name in
        name.indices.dropFirst().map { String(name[..<$0]) }
    })

    private static let bsbKey = MerchantNormalizer.key(MerchantNormalizer.bsbDescription)
    private static let bsbPrefix = bsbKey + " "
    private static let bsbWords = words(MerchantNormalizer.bsbDescription)

    /// Заголовок БСБ остаётся в сохранённых ключах. При оценке их надёжности
    /// учитываем только сохранившееся за заголовком имя, без попыток восстановить
    /// из исходной строки часть, которую нормализатор принял за место операции.
    private static func recipient(_ key: String) -> String {
        key.hasPrefix(bsbPrefix) ? String(key.dropFirst(bsbPrefix.count)) : key
    }

    /// Ищем полное обозначение канала в любой части исходной строки.
    /// В формате БСБ после известного префикса может остаться реальный магазин.
    private static func channelKey(_ key: String, raw: String) -> String? {
        if key == bsbKey { return key }
        let name = recipient(key)
        var tokens = words(raw)[...]
        if name != key {
            guard tokens.starts(with: bsbWords) else { return bsbKey }
            tokens = tokens.dropFirst(bsbWords.count)
        }
        for start in tokens.indices {
            var label = ""
            for fragment in tokens[start...] {
                label += fragment
                if let channel = channelNames[label] { return channel }
                if !channelPrefixes.contains(label) { break }
            }
        }
        if MerchantNormalizer.channelKeys.contains(name) { return name }
        // Без банковской пометки допускаем только целый остаток строки.
        // Например, «A1 INTERNET» не является каналом.
        guard name.contains(" ") else { return nil }
        let joined = name.filter { !$0.isWhitespace }
        return MerchantNormalizer.channelKeys.contains(joined) ? joined : nil
    }

    /// После слитного заголовка разрешены только известное имя канала и
    /// необязательный номер в конце. «A1 INTERNET» не является таким именем.
    static func wholeChannel(_ raw: String) -> RuleMerchantDescription.Identity? {
        var label = raw.lowercased().filter { $0.isLetter || $0.isNumber }
        while label.last?.isNumber == true { label.removeLast() }
        if let channel = channelNames[label] { return .channel(channel) }
        return MerchantNormalizer.channelKeys.contains(label) ? .channel(label) : nil
    }

    /// Если за описанием БСБ мог стоять магазин, потерянный при удалении места,
    /// запрещаем обучение и неточное сопоставление холда. Вопрос о платежах
    /// через БСБ показываем лишь для известного описания без получателя.
    static func channel(_ key: String, raw: String) -> RuleMerchantDescription.Identity? {
        guard let channel = channelKey(key, raw: raw) else {
            return recipient(key).hasPrefix("mobile ") ? .channel(nil) : nil
        }
        if channel == bsbKey {
            let words = raw.lowercased().split { !$0.isLetter && !$0.isNumber }
            guard words.starts(with: bsbWords) else { return .channel(nil) }
            let suffix = words.dropFirst(bsbWords.count)
            guard suffix.isEmpty || suffix.elementsEqual(["blr", "minsk"]) else { return .channel(nil) }
        }
        return .channel(channel)
    }

    /// Дополнительный запрет после точного совпадения условия. У старого правила
    /// без стороны в ключе могло остаться «refund luna» или только «refund».
    /// Во втором случае восстановить продавца по ключу нельзя даже при известном MCC.
    static func isReliableMatch(saved: String, current: String, raw: String) -> Bool {
        guard canLearn(current, raw: raw) else { return false }
        if saved == current { return true }
        guard canLearn(saved, raw: raw) else { return false }
        if canonical(saved) == canonical(current) { return true }
        // Пометка возврата могла добавить слова, но не должна была вытеснить
        // ни одно слово имени. Сохранённый ключ не разбираем заново как выписку.
        var remaining = saved.split(separator: " ")[...]
        for word in current.split(separator: " ") {
            guard let index = remaining.firstIndex(of: word) else { return false }
            remaining = remaining[(index + 1)...]
        }
        return true
    }

    private static let currencyCodes = Set(Locale.Currency.isoCurrencies.map(\.identifier))

    /// Убираем служебные пометки до разбора места, иначе «REFUND» или валюта
    /// перед кодом страны могут вытеснить из ключа всё описание платежа.
    /// Результат годится только для проверки сохранности имени, не для создания ключа.
    static func withoutPaymentMarkers(_ raw: String) -> String {
        BankOperation.withoutFeeNegation(FinanceTransaction.withoutRefundMarker(raw))
            .replacing(/\b\d*([A-Za-z]{3})\d*\b/.wordBoundaryKind(.simple)) { match in
                currencyCodes.contains(match.1.uppercased()) ? " " : String(match.0)
            }
    }

    /// В конце ячейки места банк пишет «>g PINSK BY», «г. Пинск» или только город.
    /// Возвращаем текст до города лишь для канала без получателя. Так «г. Бар»
    /// не подскажет кафе, а «LUNA PAYBYCARD.BY г. Пинск» сохранит весь ключ.
    static func payByCardBeforeCity(_ raw: String) -> String? {
        guard let start = payByCardStart(raw) else { return nil }
        let tail = raw[start...]
        let end: String.Index
        if let marker = tail.firstMatch(of: /(?i)>|\b[gг](?:\.|\s)/) {
            end = marker.range.lowerBound
        } else {
            // Если место уже известно, отдельное слово после канала может
            // быть именем. Повторно убирать его после разбора заголовка нельзя.
            guard let city = possibleCityAfterPayByCard(tail) else { return nil }
            let before = withoutPaymentMarkers(String(raw[..<start]))
            guard MerchantNormalizer.withoutPaymentPlace(before) == before else { return nil }
            end = city
        }
        let payment = String(raw[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        return payByCardWithoutRecipient(in: payment) ? payment : nil
    }

    /// Без маркера города неоднозначно только одно слово сразу за каналом.
    /// В «LUNA BLR PINSK» место указано отдельно, а в «TERMINAL000123 LUNA»
    /// перед именем стоит терминал. В обоих случаях LUNA остаётся продавцом.
    private static func possibleCityAfterPayByCard(_ raw: Substring) -> String.Index? {
        var channel = ""
        for part in raw.split(whereSeparator: \.isWhitespace) {
            let word = part.lowercased()
            let next = channel + word.filter { !$0.isNumber && $0 != "." }
            if "paybycardby".hasPrefix(next) {
                channel = next
                continue
            }
            // Одного PAY недостаточно. Длинное имя вроде TERMINALSTORE
            // не является ни номером терминала, ни обозначением места.
            guard channel.count >= 4, !word.hasPrefix("terminal"), !word.hasPrefix("терминал"),
                  let city = part.prefixMatch(of: /\p{L}+(?:[-’']\p{L}+)*/) else { return nil }
            // «ALMATY,KAZ» и «ALMATY, KAZ» обозначают одно место. Проверяем
            // остаток с конца города, чтобы не потерять имя в «LUNA,PINSK».
            let suffix = part[city.range.upperBound...]
            if let separator = suffix.first, !",，.;/|(".contains(separator) { return nil }
            let rest = words(withoutPaymentMarkers(String(raw[city.range.upperBound...])))
            guard rest.allSatisfy({
                ["by", "belarus", "terminal", "терминал"].contains($0)
                    || MerchantNormalizer.withoutPaymentPlace(String($0)).isEmpty
            }) else { return nil }
            return part.startIndex
        }
        return nil
    }

    private static func payByCardStart(_ raw: String) -> String.Index? {
        guard raw.contains("p") || raw.contains("P") else { return nil }
        return raw.split(whereSeparator: { !$0.isLetter })
            .first(where: { "paybycard".hasPrefix($0.lowercased()) })?.startIndex
    }

    /// Проверяем обозначение канала целиком, не изменяя ключ продавца.
    static func payByCardWithoutRecipient(in raw: String) -> Bool {
        guard raw.contains("p") || raw.contains("P") else { return false }
        let payment = withoutPaymentMarkers(raw)
        // В «PAY BY C ARD.B Y» первое BY входит в название, второе — в домен.
        // Убираем разрывы до нормализации, которая удаляет отдельное BY.
        let name = payment
            .replacing(/(?i)\b(?:\d*p\s*a\s*y\s+)?b\s*y\b/.wordBoundaryKind(.simple)) { match in
                match.output.filter { !$0.isWhitespace }
            }
        // В «Retail BLR PAY BYCARD» нет города. Место разбираем до первого
        // фрагмента канала, иначе PAY исчезнет, а BYCARD станет именем магазина.
        guard let start = payByCardStart(name) else { return false }
        let before = MerchantNormalizer.withoutPaymentPlace(String(name[..<start]))
            .replacing(/(?i)\b[gг](?:\.\s*|\s+)\p{L}+(?:[-’']\p{L}+)*/, with: " ")
        let key = MerchantNormalizer.key(before) + " " + MerchantNormalizer.key(String(name[start...]))
        let tokens = recipient(key).split(separator: " ")
        guard !tokens.contains(["transport", "paybycard"]) else { return false }
        var prefix = ""
        var label = ""
        for token in tokens where !bankWords.contains(token) {
            let word = token.trimmingCharacters(in: .decimalDigits)
            if word != "pay", generic.contains(word) { continue }
            if ["i", "rbo", "bapb", "by"].contains(word) { continue }
            if "transport".hasPrefix(prefix + word) {
                prefix += word
                continue
            }
            label += word
            guard "paybycard".hasPrefix(label) else { return false }
        }
        return label.count >= 3
    }

    /// Слабые и явно оборванные описания оставляем для разового ручного выбора.
    /// Номера терминалов и юридическая форма сами по себе не усиливают название.
    /// `PAYBYCARD` и его сокращения обозначают канал. Без имени получателя
    /// только полное сочетание `TRANSPORT PAYBYCARD` указывает на проезд.
    static func canLearn(_ key: String, raw: String) -> Bool {
        guard !key.isEmpty, channel(key, raw: raw) == nil, !raw.contains("…"), !raw.contains("...") else { return false }
        if payByCardWithoutRecipient(in: raw) { return false }
        // Признак сервиса различает имена, но сам не добавляет сведений о продавце.
        var tokens = recipient(key).split(separator: " ").filter { !bankWords.contains($0) }
        if tokens.contains(where: { $0.count >= 4 && "paybycard".hasPrefix($0) }) {
            if tokens.contains(["transport", "paybycard"]) { return true }
            // Сокращения и пометку эквайера исключаем только при оценке надёжности.
            tokens.removeAll { "paybycard".hasPrefix($0) || "transport".hasPrefix($0) || $0 == "bapb" }
        }
        let name = tokens.joined(separator: " ")
        if names.contains(name) { return true }
        if incomplete.contains(name) { return false }
        return tokens.contains {
            !generic.contains(String($0)) && $0.filter(\.isLetter).count >= 4
        }
    }
}

/// Категории и MCC, встречавшиеся у продавца на каждой стороне. История может
/// запретить перенос противоречивого решения, но не разрешить его сама по себе.
public struct MerchantHistory: Equatable, Sendable {
    private struct Observations: Equatable, Sendable {
        var categories = Set<FinanceCategory.ID>()
        var codes = Set<Int>()
        var confirmedCodes = Set<Int>()
        var replacements = Set<String>()
    }

    private var choices: [String: [FinanceCategory.Kind: Observations]] = [:]

    public init() {}

    /// У возврата без пометки банка может не сохраниться исходная покупка.
    /// Расходная категория уже связывает такое зачисление со стороной покупок.
    package static func side(of item: FinanceTransaction, categoryKind: FinanceCategory.Kind) -> FinanceCategory.Kind {
        categoryKind == .expense ? .expense : (item.holdDecisionSource ?? item).merchantSide
    }

    /// Проверяем оба описания независимо. Отпечаток разрешает заменить холд,
    /// но не доказывает тождество ключей. Каждое надёжное имя может запретить
    /// перенос по своей истории, ни одно не становится синонимом другого.
    /// У холда до проведения учитываем только личный выбор.
    package mutating func record(
        _ item: FinanceTransaction, key: RuleMerchantKey?, side: FinanceCategory.Kind,
        matching requested: Set<String>? = nil
    ) {
        guard let id = item.categoryID, item.deletedAt == nil, item.kind != .transfer,
              item.transferPairID == nil, !item.isPending || item.hasUserCategoryDecision else { return }
        if let key { observe(item, category: id, key: key, side: side, matching: requested) }
        guard item.hasUserCategoryDecision else { return }
        var original: FinanceTransaction
        if let source = item.holdDecisionSource {
            original = source
        } else {
            // До появления снимков код наличных мог прийти только при проведении.
            guard key == nil, let code = item.mcc, BankOperation.cashMCC.contains(code) else { return }
            original = item
            original.mcc = nil
        }
        if let previous = RuleMerchantKey(original), previous != key {
            observe(item, category: id, key: previous, side: side, matching: requested)
        }
    }

    /// Для прежних форм учитываем только смену смысла. Категорию и MCC
    /// связываем с проверенным ключом, сохраняя запрет на обучение по каналу.
    private mutating func observe(
        _ item: FinanceTransaction, category id: FinanceCategory.ID, key: RuleMerchantKey,
        side: FinanceCategory.Kind, matching requested: Set<String>?
    ) {
        for form in key.lookupKeys where requested?.contains(form) != false {
            if form != key.current {
                choices[form, default: [:]][side, default: Observations()].replacements.insert(key.current)
                continue
            }
            choices[form, default: [:]][side, default: Observations()].categories.insert(id)
            if let mcc = item.historyMCC {
                choices[form, default: [:]][side, default: Observations()].codes.insert(mcc)
                if item.hasUserCategoryDecision {
                    choices[form, default: [:]][side, default: Observations()].confirmedCodes.insert(mcc)
                }
            }
        }
    }

    /// Переход «refund luna» → «luna» безопасен, пока он ведёт к тому же продавцу.
    package func hasCollision(saved: String, current: String, side: FinanceCategory.Kind) -> Bool {
        for form in [saved, current] {
            guard let observed = choices[form]?[side] else { continue }
            if form != current && !observed.categories.isEmpty { return true }
            if observed.replacements.contains(where: { $0 != current }) { return true }
        }
        return false
    }

    /// Разделяем покупки с возвратами и прочие поступления даже при одинаковом названии.
    package func categories(for key: String, side: FinanceCategory.Kind) -> Set<FinanceCategory.ID> {
        choices[key]?[side]?.categories ?? []
    }

    /// У старого правила без контекста проверяем все известные коды.
    /// При наличии снимка учитываем дополнительно только личные решения,
    /// в том числе если MCC появился при проведении уже разобранного холда.
    package func codes(for key: String, side: FinanceCategory.Kind, onlyConfirmed: Bool) -> Set<Int> {
        guard let observed = choices[key]?[side] else { return [] }
        return onlyConfirmed ? observed.confirmedCodes : observed.codes
    }
}
