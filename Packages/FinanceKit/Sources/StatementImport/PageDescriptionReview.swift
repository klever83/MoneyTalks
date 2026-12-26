import Domain
import Foundation

/// При потере верхней строки «Места» старое описание могло быть и короче
/// (правая операция), и длиннее (левая). Альтернатива даёт только отсрочку.
/// Номера прямых совпадений и новых покупок общие для всех разбиений текста.
enum PageDescriptionReview {
    /// Отпечаток не включает эти два реквизита. Учитываем их при распределении
    /// номеров, не меняя ни формулу, ни уже записанные ключи.
    private struct Details: Hashable {
        let mcc: Int?
        let original: Money?

        func compatible(with other: Self) -> Bool {
            if let a = mcc, let b = other.mcc, a != b { return false }
            if let a = original, let b = other.original, a != b { return false }
            return true
        }
    }

    private struct Purchase: Hashable {
        let base: String
        let details: Details
    }

    private struct Group {
        var indices: [Int] = []
        var alternatives: Set<String> = []
    }

    /// Границы слов из другой ячейки или из истории допустимы только
    /// при совпадении всего «Места» без пробелов. Храним позиции, чтобы при
    /// склейке слов в новом PDF не пробовать произвольные части названия.
    private struct Printings {
        var cuts: [String: Set<Int>] = [:]
        var withoutTail: [String: Set<String>] = [:]
        var clipped: [String: Set<String>] = [:]

        /// Правый край мог отсечь слово в любой строке. Берём текст из
        /// прежнего разбора той же ячейки. Потерю первой строки на стыке
        /// проверяем отдельно. Совпадение позволяет только отложить запись.
        mutating func addPrior(_ place: ParsedRow.PrintedPlace) {
            guard let prior = place.priorDescription else { return }
            let prefix = place.name + " "
            let full = place.detail.split(separator: " ")
            for label in [prior] + withoutNumber(prior, names: [place.name]).map(\.text) where label.hasPrefix(prefix) {
                let detail = String(label.dropFirst(prefix.count))
                let kept = detail.split(separator: " ")
                guard kept.first == full.first, kept.count < full.count,
                      kept.difference(from: full).insertions.isEmpty else { continue }
                clipped[place.detail, default: []].insert(compact(detail))
                add(detail)
            }
        }

        mutating func add(_ detail: String) {
            let words = detail.lowercased().split(whereSeparator: \.isWhitespace)
            let label = words.joined()
            var length = 0
            // После верхней строки должны оставаться как минимум два слова
            // для двух нижних. Слева могло повториться то же начало.
            for cut in words.indices.dropFirst().dropLast() {
                length += words[cut - 1].count
                cuts[label, default: []].insert(length)
                if words.count >= 2 * cut + 2, words.prefix(cut).elementsEqual(words.suffix(cut)) {
                    // Старое «LUNA … LUNA» подтверждает границу после LUNA
                    // и для полного места, даже если в новом PDF пропал пробел.
                    let full = words.dropLast(cut).joined()
                    withoutTail[label, default: []].insert(full)
                    cuts[full, default: []].insert(length)
                }
            }
        }

        func alternatives(_ place: ParsedRow.PrintedPlace) -> Set<String> {
            let label = compact(place.detail)
            var variants = clipped[place.detail] ?? []
            for printing in variants.union([label]) {
                variants.formUnion(withoutTail[printing] ?? [])
                for cut in cuts[printing] ?? [] {
                    variants.insert(String(printing.dropFirst(cut)))
                    variants.insert(printing + String(printing.prefix(cut)))
                }
            }
            if let previous = place.previous {
                let full = compact(previous)
                if full.hasSuffix(label), cuts[full]?.contains(full.count - label.count) == true {
                    variants.insert(full)
                }
            }
            // Сокращения не затрагивают наименование операции.
            var descriptions = Set(variants.map { place.name + " " + $0 })
            if let prior = place.priorDescription {
                descriptions.insert(prior)
                // За пределами выборки истории доступен только отпечаток.
                // Возвращаем номер на его место, сохраняя порядок слов.
                for (_, range) in withoutNumber(prior, names: [place.name]) where clipped[place.detail] != nil {
                    let number = prior[range]
                    for detail in variants.union([label]) {
                        descriptions.insert(range.upperBound == prior.endIndex
                            ? place.name + " " + detail + number
                            : place.name + number + " " + detail)
                    }
                }
            }
            return descriptions
        }
    }

    private static func compact(_ value: String) -> String {
        value.lowercased().filter { !$0.isWhitespace }
    }

    /// Номер листа мог завершать название операции или «Место».
    /// Дробь посередине адреса оставляем частью названия.
    private static func withoutNumber(_ text: String, names: Set<String>) -> [(text: String, range: Range<String.Index>)] {
        guard text.contains("/") || text.contains("Стр.") else { return [] }
        return text.matches(of: #/ (?:\d+ ?/ ?\d+|Стр\. \d+)(?= |$)/#).compactMap { footer in
            guard footer.range.upperBound == text.endIndex ||
                  names.contains(String(text[..<footer.range.lowerBound])) else { return nil }
            var label = text
            label.removeSubrange(footer.range)
            return (label, footer.range)
        }
    }

    /// Ключи индексируем по исходному тексту самой операции. После отката
    /// номер 0 может исчезнуть, хотя 1 или более поздние номера ещё заняты.
    /// Для прямого дубля проверяем также сам отпечаток. Не подтверждённая
    /// номером запись годится лишь для предупреждения.
    private struct History {
        var keys: [String: Set<String>] = [:]
        var verified: [String: [String]] = [:]
        var details: [String: Details] = [:]
        var printings = Printings()
        var numbered: [String: Set<String>] = [:]

        init(
            _ history: [FinanceTransaction], accountID: Account.ID, existing: Set<String>,
            rows: [ParsedRow], checkCancellation: (() throws -> Void)?
        ) rethrows {
            let names = Dictionary(grouping: rows, by: { Int64($0.bookedAt.timeIntervalSince1970) })
                .mapValues { Set($0.compactMap(\.printedPlace?.name)) }
            var places = Set<String>()
            var operations = Set<String>()
            for row in rows {
                try checkCancellation?()
                guard let place = row.printedPlace else { continue }
                places.insert(place.detail)
                operations.insert(place.name)
                printings.addPrior(place)
            }
            for item in history {
                try checkCancellation?()
                guard item.accountID == accountID, item.source == .imported, !item.isPending,
                      let key = item.fingerprint, key.hasPrefix("h:"), existing.contains(key) else { continue }
                // Дату и сумму можно отредактировать, не меняя исходного ключа.
                // MCC и валютную сумму ищем по нему независимо от даты в истории.
                details[key] = Details(mcc: item.mcc, original: item.originalAmount)
                // Старый парсер мог включить номер листа в «Место». До проверки
                // изменяемых полей запоминаем только реально сохранённые написания.
                let text = item.merchantRaw
                for label in withoutNumber(text, names: operations) {
                    numbered[compact(label.text), default: []].insert(text)
                }
                guard let types = names[Int64(item.bookedAt.timeIntervalSince1970)] else { continue }
                let row = ParsedRow(bookedAt: item.bookedAt, amount: item.amount, description: item.merchantRaw)
                let base = ImportDeduplicator.fingerprint(for: row, accountID: accountID, occurrence: 0)
                keys[base, default: []].insert(key)
                // Прежняя разбивка даёт только позиции пробелов, даже при
                // пропуске номера. Для самой покупки требуется отдельный ключ
                // с датой и суммой, для дубля ещё и проверка номера ниже.
                for name in types {
                    let prefix = name.isEmpty ? "" : name + " "
                    if item.merchantRaw.hasPrefix(prefix) {
                        places.insert(String(item.merchantRaw.dropFirst(prefix.count)))
                    }
                }
            }
            for place in places {
                try checkCancellation?()
                printings.add(place)
            }
        }

        /// После ручной правки или удаления у платежа остаётся исходный
        /// отпечаток. Индекс по текущим полям помогает при откатах, но никогда
        /// не ограничивает число прямых повторов и не отменяет проверку варианта.
        /// Каждый образец проверяем один раз. За пределами размера своей группы
        /// идём только по занятым номерам до первого свободного.
        mutating func verify(
            _ samples: [String: ParsedRow], counts: [String: Int], accountID: Account.ID,
            existing: Set<String>, checkCancellation: (() throws -> Void)?
        ) rethrows {
            for (base, row) in samples {
                try checkCancellation?()
                let limit = max(keys[base]?.count ?? 0, counts[base] ?? 1)
                var number = 0
                var key = base
                while true {
                    if existing.contains(key) {
                        verified[base, default: []].append(key)
                        keys[base, default: []].insert(key)
                    } else if number >= limit {
                        break
                    }
                    try checkCancellation?()
                    number += 1
                    key = ImportDeduplicator.fingerprint(for: row, accountID: accountID, occurrence: number)
                }
            }
        }
    }

    static func deferred(
        _ rows: [ParsedRow], accountID: Account.ID, initial: [String], matched: inout [String],
        existing: Set<String>, history: [FinanceTransaction]?, checkCancellation: (() throws -> Void)?
    ) rethrows -> Set<Int> {
        guard let history, !existing.isEmpty, rows.contains(where: { $0.printedPlace != nil }) else { return [] }
        var recorded = try History(
            history, accountID: accountID, existing: existing, rows: rows, checkCancellation: checkCancellation
        )
        var groups: [Purchase: Group] = [:]
        var byName: [String: [Int]] = [:]
        var samples: [String: ParsedRow] = [:]
        var counts: [String: Int] = [:]
        var reserved = Set<String>()
        for (index, row) in rows.enumerated() {
            try checkCancellation?()
            // Уже подтверждённые пары старого стыка сохраняют оба номера.
            guard let place = row.printedPlace, row.bankReference == nil,
                  !row.isPending, initial[index] == matched[index] else {
                reserved.insert(matched[index])
                continue
            }
            let base = ImportDeduplicator.fingerprint(for: row, accountID: accountID, occurrence: 0)
            let purchase = Purchase(base: base, details: Details(mcc: row.mcc, original: row.originalAmount))
            samples[base] = row
            byName[base, default: []].append(index)
            groups[purchase, default: Group()].indices.append(index)
            var variants = recorded.printings.alternatives(place)
            // С номером могли сохраниться и полное, и усечённое названия.
            // Их отпечатки проверяем только для предупреждения и отсрочки.
            if !recorded.numbered.isEmpty {
                for text in variants.union([row.description]) {
                    variants.formUnion(recorded.numbered[compact(text)] ?? [])
                }
            }
            // Одна и та же короткая запись могла получиться из нескольких
            // строк. После отката первые номера повтора бывают свободны.
            counts[base, default: 0] += 1
            for variant in variants {
                try checkCancellation?()
                var old = row
                old.description = variant
                let other = ImportDeduplicator.fingerprint(for: old, accountID: accountID, occurrence: 0)
                guard other != base else { continue }
                samples[other] = old
                counts[other, default: 0] += 1
                groups[purchase, default: Group()].alternatives.insert(other)
            }
        }
        try recorded.verify(
            samples, counts: counts, accountID: accountID,
            existing: existing, checkCancellation: checkCancellation
        )

        // После правки суммы или времени одна запись может попасть в индекс
        // под другим именем. Исходный отпечаток однозначно задаёт её группу.
        let confirmed = Set(recorded.verified.values.joined())
        // Сначала распределяем точные реквизиты. Пропущенный MCC не должен
        // забрать у другой покупки её единственный подтверждённый номер.
        var direct = Set<Int>()
        var candidates: [String: Set<Purchase>] = [:]
        for (purchase, group) in groups {
            try checkCancellation?()
            let exact = (recorded.verified[purchase.base] ?? []).filter {
                !reserved.contains($0) && recorded.details[$0] == purchase.details
            }
            for (index, key) in zip(group.indices, exact) {
                matched[index] = key
                direct.insert(index)
                reserved.insert(key)
            }
            guard exact.count < group.indices.count else { continue }
            for base in group.alternatives.union([purchase.base]) {
                let verified = Set(recorded.verified[base] ?? [])
                for key in recorded.keys[base] ?? [] {
                    if confirmed.contains(key) && !verified.contains(key) { continue }
                    try checkCancellation?()
                    if recorded.details[key].map(purchase.details.compatible) != false {
                        candidates[key, default: []].insert(purchase)
                    }
                }
            }
        }

        // При неполных реквизитах прямой номер можно занять, только если
        // за него не спорят разные покупки. Порядок PDF такой спор не решает.
        for (purchase, group) in groups {
            try checkCancellation?()
            let compatible = (recorded.verified[purchase.base] ?? []).filter {
                !reserved.contains($0) && candidates[$0] == [purchase]
            }
            let remaining = group.indices.filter { !direct.contains($0) }
            for (index, key) in zip(remaining, compatible) {
                matched[index] = key
                direct.insert(index)
                reserved.insert(key)
            }
        }

        // Каждая свободная запись покрывает один экземпляр одинаковой покупки.
        // Когда одно сокращение подходит разным местам, предупреждаем о каждом
        // возможном повторе. Нельзя выбрать магазин по порядку строк в файле.
        var disputed: [Purchase: Int] = [:]
        for (key, options) in candidates where !reserved.contains(key) {
            try checkCancellation?()
            for purchase in options { disputed[purchase, default: 0] += 1 }
        }
        var deferred = Set<Int>()
        for (purchase, count) in disputed {
            let remaining = groups[purchase]?.indices.filter { !direct.contains($0) } ?? []
            deferred.formUnion(remaining.prefix(count))
        }

        // Только теперь выдаём номера в порядке PDF. Отсрочки не расходуют
        // номер даже при другой вёрстке, MCC или валютной сумме у соседа.
        for (base, indices) in byName {
            var number = 0
            for index in indices where !direct.contains(index) && !deferred.contains(index) {
                var key: String
                repeat {
                    try checkCancellation?()
                    key = number == 0 ? base : ImportDeduplicator.fingerprint(
                        for: rows[index], accountID: accountID, occurrence: number
                    )
                    number += 1
                } while existing.contains(key) || reserved.contains(key)
                matched[index] = key
            }
        }
        return deferred
    }
}
