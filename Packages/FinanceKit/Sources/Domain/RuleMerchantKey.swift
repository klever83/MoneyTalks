import Foundation

/// После миграций v12–v13 у правила без метаданных остался точный ключ
/// MerchantNormalizer. Номер для такого ключа выводим при чтении. В историю
/// не записываем промежуточные формы, отпечаток импорта остаётся прежним.
package struct RuleMerchantKey: Sendable {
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
        guard !description.isSeparateFee else { return nil }
        let base = item.ruleMerchantKey
        guard !base.isEmpty else { return nil }
        let scoped = description.changed ? Self.scoped(for: description.transaction)
            : Self.preservingService(base, raw: item.merchantRaw)
        guard Self.canLearn(scoped, raw: description.transaction.merchantRaw) else { return nil }
        current = Self.canonical(scoped)
        var keys: Set<String> = [current, Self.canonical(base)]
        if !item.amount.isNegative && item.merchantSide == .expense {
            // До появления условия стороны «refund» и «покупки» входили в ключ.
            let original = MerchantNormalizer.key(item.merchantRaw)
            keys.insert(Self.canonical(original))
            keys.insert(Self.canonical(description.unscopedKey { original }))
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
    package static func channelKey(_ key: String, raw: String) -> String? {
        if key == bsbKey { return key }
        let name = recipient(key)
        var tokens = words(raw)[...]
        if name != key {
            guard tokens.starts(with: bsbWords) else { return bsbKey }
            tokens = tokens.dropFirst(bsbWords.count)
        }
        var previous: Substring?
        for word in tokens {
            if let channel = channelNames[String(word)] { return channel }
            if let previous, let channel = channelNames[String(previous + word)] { return channel }
            previous = word
        }
        return MerchantNormalizer.channelKeys.contains(name) ? name : nil
    }

    /// Канал не идентифицирует получателя. Варианты с номером и служебным хвостом
    /// тоже не должны оживить общее правило из старой копии.
    package static func isChannel(_ key: String, raw: String) -> Bool {
        recipient(key).hasPrefix("mobile ") || channelKey(key, raw: raw) != nil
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

    /// Слабые и явно оборванные описания оставляем для разового ручного выбора.
    /// Номера терминалов и юридическая форма сами по себе не усиливают название.
    private static func canLearn(_ key: String, raw: String) -> Bool {
        guard !key.isEmpty, !isChannel(key, raw: raw), !raw.contains("…"), !raw.contains("...") else { return false }
        // Признак сервиса различает имена, но сам не добавляет сведений о продавце.
        let tokens = recipient(key).split(separator: " ").filter { !bankWords.contains($0) }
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
        var confirmedCodes = Set<Int>()
        var replacements = Set<String>()
    }

    private var choices: [String: [FinanceCategory.Kind: Observations]] = [:]

    public init() {}

    /// Ручной выбор и прямой ответ в анкете определяют сторону категории даже
    /// вопреки пометке банка. Автоназначение не отменяет признаки возврата.
    package static func side(of item: FinanceTransaction, categoryKind: FinanceCategory.Kind) -> FinanceCategory.Kind {
        item.hasUserCategoryDecision ? categoryKind : compatibilitySide(of: item, categorySide: categoryKind)
    }

    /// MCC возврата остаётся признаком продавца для проверки совместимости покупок,
    /// даже если конкретное зачисление отнесли к доходам. Для возврата без пометки
    /// и исходной покупки сохраняем связь по расходной категории.
    package static func compatibilitySide(
        of item: FinanceTransaction, categorySide: FinanceCategory.Kind
    ) -> FinanceCategory.Kind {
        categorySide == .expense ? .expense : item.merchantSide
    }

    /// Общая проекция для базы, повторной раскладки и анкеты. Категорию и MCC
    /// учитываем раздельно под текущим ключом. У прежних форм отмечаем смену смысла,
    /// даже когда у разных сервисов совпадают и категория, и код.
    /// До проведения учитываем только личный выбор. Предварительное
    /// автоназначение не доказывает ни совпадение, ни конфликт.
    package mutating func record(
        _ item: FinanceTransaction, key: RuleMerchantKey?, side: FinanceCategory.Kind,
        matching requested: Set<String>? = nil
    ) {
        guard let id = item.categoryID, item.deletedAt == nil, item.kind != .transfer,
              item.transferPairID == nil, !item.isPending || item.hasUserCategoryDecision,
              let key = key ?? Self.keyBeforeCashMCC(item) else { return }
        for form in key.lookupKeys where requested?.contains(form) != false {
            if form != key.current {
                choices[form, default: [:]][side, default: Observations()].replacements.insert(key.current)
                continue
            }
            choices[form, default: [:]][side, default: Observations()].categories.insert(id)
            if let mcc = item.mcc {
                let codeSide = Self.compatibilitySide(of: item, categorySide: side)
                choices[form, default: [:]][codeSide, default: Observations()].codes.insert(mcc)
                if item.hasUserCategoryDecision {
                    choices[form, default: [:]][codeSide, default: Observations()].confirmedCodes.insert(mcc)
                }
            }
        }
    }

    /// MCC наличных при проведении исключает операцию из обучения. Для запрета
    /// переноса проверяем, был ли у ручного решения надёжный ключ без этого MCC.
    /// Сам код остаётся в истории. Каналы и явные снятия по описанию по-прежнему
    /// не дают ключа, даже если банк не указал MCC.
    private static func keyBeforeCashMCC(_ item: FinanceTransaction) -> RuleMerchantKey? {
        guard item.hasUserCategoryDecision, let code = item.mcc, BankOperation.cashMCC.contains(code) else { return nil }
        var original = item
        original.mcc = nil
        return RuleMerchantKey(original)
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
