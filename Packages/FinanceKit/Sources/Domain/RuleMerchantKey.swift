import Foundation

/// Ключ для «всегда так» и формы, по которым ищем историю. Версии 1–3
/// относятся к MerchantNormalizer и миграциям v12–v13. Версия 4 добавила
/// варианты названий, версия 5 отделила банковский сервис от магазина.
/// Версия 6 выделяет заголовок карточного платежа до проверки названия банка.
/// Ключи и отпечатки импорта остаются прежними.
package struct RuleMerchantKey: Sendable {
    package static let version = 6
    package static let serviceVersion = 5
    package static let variantVersion = 4
    package static let legacyVersion = 3

    /// Только эта форма допускает объединение покупок, возвратов и подсказок.
    package let current: String
    /// Последняя версия, в которой описание давало каждую из этих форм.
    /// Например, при поиске коллизий v5 для LUNA нельзя учитывать объединение
    /// LUNA с LUNA BANK, которое было устранено уже в v5.
    fileprivate let forms: [String: Int]

    /// Прежние формы служат только для поиска правил и выявления конфликтов.
    package var lookupKeys: Dictionary<String, Int>.Keys { forms.keys }

    /// Вычисляем формы из исходной операции. Повторный разбор сохранённого
    /// ключа может потерять часть имени или ошибочно убрать пометку возврата.
    package init?(_ item: FinanceTransaction) {
        let description = RuleMerchantDescription(item)
        guard !description.isSeparateFee else { return nil }
        let base = item.ruleMerchantKey
        guard !base.isEmpty else { return nil }
        let qualified = Self.preservingService(base, raw: item.merchantRaw)
        let scoped = description.changed ? Self.scoped(for: description.transaction) : qualified
        guard Self.canLearn(scoped, raw: description.transaction.merchantRaw) else { return nil }
        current = Self.canonical(scoped)
        var keys: [String: Int] = [:]
        // У одной операции ключ со стороной и без неё мог совпадать в разных версиях.
        func remember(_ value: String, through version: Int) {
            let key = Self.canonical(value)
            keys[key] = max(keys[key] ?? 0, version)
        }
        remember(base, through: Self.variantVersion)
        remember(qualified, through: Self.serviceVersion)
        if !item.amount.isNegative && item.merchantSide == .expense {
            // До появления условия стороны «refund» и «покупки» входили в ключ.
            let original = MerchantNormalizer.key(item.merchantRaw)
            remember(original, through: Self.variantVersion)
            remember(Self.preservingService(original, raw: item.merchantRaw), through: Self.serviceVersion)
            remember(description.unscopedKey { original }, through: Self.version)
        }
        keys[current] = Self.version
        forms = keys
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

    /// Если нормализатор отбросил признак банковского сервиса, восстанавливаем
    /// его до поиска вариантов написания. Пустое имя остаётся пустым.
    package static func preservingService(_ key: String, raw: String) -> String {
        guard !key.isEmpty, words(raw).contains(where: bankWords.contains),
              !words(key).contains(where: bankWords.contains) else { return key }
        return key + " bank"
    }

    /// Принимает описание после отделения заголовка. На этом этапе пометка
    /// возврата уже может быть исключена из имени с учётом знака операции.
    package static func scoped(for item: FinanceTransaction) -> String {
        preservingService(item.ruleMerchantKey, raw: item.merchantRaw)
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

    private static let bsbKey = MerchantNormalizer.key(MerchantNormalizer.bsbDescription)

    /// Ищем полное обозначение канала в любой части исходной строки.
    /// В формате БСБ после известного префикса может остаться реальный магазин.
    package static func channelKey(_ key: String, raw: String) -> String? {
        if key == bsbKey { return key }
        guard !key.hasPrefix(bsbKey + " ") else { return nil }
        let tokens = words(raw)
        for (index, word) in tokens.enumerated() {
            if let channel = channelNames[String(word)] { return channel }
            if index > 0, let channel = channelNames[String(tokens[index - 1] + word)] { return channel }
        }
        return MerchantNormalizer.channelKeys.contains(key) ? key : nil
    }

    /// Канал не идентифицирует получателя. Варианты с номером и служебным хвостом
    /// тоже не должны оживить общее правило из старой копии.
    package static func isChannel(_ key: String, raw: String) -> Bool {
        key.hasPrefix("mobile ") || channelKey(key, raw: raw) != nil
    }

    /// Слабые и явно оборванные описания оставляем для разового ручного выбора.
    /// Номера терминалов и юридическая форма сами по себе не усиливают название.
    package static func canLearn(_ key: String, raw: String) -> Bool {
        guard !key.isEmpty, !isChannel(key, raw: raw), !raw.contains("…"), !raw.contains("...") else { return false }
        // Признак сервиса различает имена, но сам не добавляет сведений о продавце.
        let tokens = key.split(separator: " ").filter { !bankWords.contains($0) }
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
public struct MerchantHistory: Sendable {
    private struct Observations: Sendable {
        var categories = Set<FinanceCategory.ID>()
        var codes = Set<Int>()
        /// Текущий ключ сервиса и последняя версия, в которой он имел старое имя.
        var replacements: [String: Int] = [:]

        /// Последняя версия коллизии не зависит от порядка загрузки банков.
        mutating func recordReplacement(_ current: String, through version: Int) {
            replacements[current] = max(replacements[current] ?? 0, version)
        }
    }

    private var choices: [String: [FinanceCategory.Kind: Observations]] = [:]

    public init() {}

    /// У возврата без пометки банка может не сохраниться исходная покупка.
    /// Расходная категория уже связывает такое зачисление со стороной покупок.
    package static func side(of item: FinanceTransaction, categoryKind: FinanceCategory.Kind) -> FinanceCategory.Kind {
        categoryKind == .expense ? .expense : item.merchantSide
    }

    /// Общая проекция для базы, повторной раскладки и анкеты. Категорию и MCC
    /// учитываем только под текущим ключом. У прежних форм отмечаем смену смысла,
    /// даже когда у разных сервисов совпадают и категория, и код.
    package mutating func record(
        _ item: FinanceTransaction, key: RuleMerchantKey, side: FinanceCategory.Kind,
        matching requested: Set<String>? = nil
    ) {
        guard let id = item.categoryID, !item.isPending, item.deletedAt == nil, item.kind != .transfer else { return }
        for (form, version) in key.forms where requested?.contains(form) != false {
            if form != key.current {
                choices[form, default: [:]][side, default: Observations()].recordReplacement(key.current, through: version)
                continue
            }
            choices[form, default: [:]][side, default: Observations()].categories.insert(id)
            if let mcc = item.mcc {
                choices[form, default: [:]][side, default: Observations()].codes.insert(mcc)
            }
        }
    }

    /// Проверяем только пересечения, возможные в версии правила. Сам переход
    /// «refund luna» → «luna» безопасен, пока он ведёт к тому же продавцу.
    package func hasCollision(saved: String, version: Int, current: String, side: FinanceCategory.Kind) -> Bool {
        for form in [saved, current] {
            guard let observed = choices[form]?[side] else { continue }
            if form != current && !observed.categories.isEmpty { return true }
            if observed.replacements.contains(where: { $0.key != current && $0.value >= version }) { return true }
        }
        return false
    }

    /// Разделяем покупки с возвратами и прочие поступления даже при одинаковом названии.
    package func categories(for key: String, side: FinanceCategory.Kind) -> Set<FinanceCategory.ID> {
        choices[key]?[side]?.categories ?? []
    }

    /// Для старого правила без контекста проверяем известные коды из истории.
    /// Даже закреплённая покупка не доказывает согласие переносить её MCC.
    package func codes(for key: String, side: FinanceCategory.Kind) -> Set<Int> {
        choices[key]?[side]?.codes ?? []
    }
}
