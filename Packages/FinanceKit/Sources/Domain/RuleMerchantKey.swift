import Foundation

/// Ключ для «всегда так». Версии 1–3 относятся к MerchantNormalizer и миграциям v12–v13.
/// Версия 4 добавляет только проверенные полные варианты названия. Ключи и отпечатки
/// импорта остаются прежними. При расширении словаря нужна отдельная версия правил.
package enum RuleMerchantKey {
    package static let version = 4
    package static let legacyVersion = 3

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
    ]

    /// Принимает уже разобранный ключ. Повторный разбор может принять часть имени за страну.
    package static func canonical(_ key: String) -> String {
        variants[key] ?? key
    }

    /// Канал не идентифицирует получателя. Варианты с номером и служебным хвостом
    /// тоже не должны оживить общее правило из старой копии.
    package static func isChannel(_ key: String) -> Bool {
        MerchantNormalizer.channelKeys.contains(key) || key.hasPrefix("mobile ") || key == "mobilebank"
    }

    /// Слабые и явно оборванные описания оставляем для разового ручного выбора.
    /// Номера терминалов и юридическая форма сами по себе не усиливают название.
    package static func canLearn(_ key: String, raw: String) -> Bool {
        guard !key.isEmpty, !isChannel(key), !raw.contains("…"), !raw.contains("...") else { return false }
        if names.contains(key) { return true }
        if incomplete.contains(key) { return false }
        return key.split(separator: " ").contains {
            !generic.contains(String($0)) && $0.filter(\.isLetter).count >= 4
        }
    }
}

/// Категории, встречавшиеся у продавца на каждой стороне. История может
/// запретить перенос противоречивого решения, но не разрешить его сама по себе.
public struct MerchantHistory: Sendable {
    private var choices: [String: [FinanceCategory.Kind: Set<FinanceCategory.ID>]] = [:]

    public init() {}

    /// Учитываем только окончательные назначения. У одинаковых покупок один голос.
    package mutating func record(_ item: FinanceTransaction, key: String, side: FinanceCategory.Kind) {
        guard let id = item.categoryID, !item.isPending, item.deletedAt == nil, item.kind != .transfer else { return }
        choices[key, default: [:]][side, default: []].insert(id)
    }

    /// Разделяем покупки с возвратами и прочие поступления даже при одинаковом названии.
    package func categories(for key: String, side: FinanceCategory.Kind) -> Set<FinanceCategory.ID> {
        choices[key]?[side] ?? []
    }
}
