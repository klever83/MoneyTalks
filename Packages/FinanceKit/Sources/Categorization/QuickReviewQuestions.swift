import Domain
import Foundation

extension QuickReview {
    /// В месяце спрашиваем о конкретном платеже, во всей истории — о группе канала.
    package enum Question: Identifiable, Sendable {
        case merchant(UncategorizedReview.Group)
        case channel(ChannelGroup)
        case payment(ChannelGroup, FinanceTransaction.ID)

        package var id: String {
            switch self {
            case .merchant(let group): "merchant-\(group.merchantKey ?? group.title)"
            case .channel(let group): "channel-\(group.id)"
            case .payment(_, let id): "payment-\(id)"
            }
        }
    }

    /// Вопросы о канале занимают максимум два места. Сравниваем суммы
    /// только внутри валюты, как в режиме «Сначала крупные» полного списка.
    package static func monthlyQuestions(
        merchants: [UncategorizedReview.Group], channels: [ChannelGroup]
    ) -> [Question] {
        let ranked = channels.flatMap { group in
            group.transactions.map { (group, $0) }
        }.sorted { ChannelGroup.largerFirst($0.1, $1.1) }
        let payments = ranked.prefix(2).compactMap { group, item in
            group.selecting([item.id]).map { Question.payment($0, item.id) }
        }
        return merchants.prefix(defaultLimit - payments.count).map(Question.merchant) + payments
    }

    /// Очередь магазинов. Первые два места — по числу списаний, третье — по сумме
    /// оставшихся покупок. Свободные места снова заполняют частые магазины.
    /// Возвраты не увеличивают приоритет, но остаются в исходной группе для записи правила.
    public static func queue(
        _ groups: [UncategorizedReview.Group],
        snoozedUntil: [String: Date] = [:],
        now: Date = .now,
        limit: Int = defaultLimit
    ) -> [UncategorizedReview.Group] {
        guard limit > 0 else { return [] }
        var candidates = groups.compactMap { group -> Candidate? in
            guard group.isExpense, case .merchant(let key) = group.id,
                  (snoozedUntil[key] ?? .distantPast) <= now else { return nil }
            // Когда покупка уже разобрана, возврат доступен в конце очереди.
            guard group.transactions.allSatisfy({ !$0.amount.isNegative || isExpense($0) }) else { return nil }
            return Candidate(group: group, key: key)
        }
        let currency = rankingCurrency(candidates)
        candidates.sort { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            if let currency, lhs.amount(in: currency) != rhs.amount(in: currency) {
                return lhs.amount(in: currency) > rhs.amount(in: currency)
            }
            return lhs.key < rhs.key
        }
        if limit > 2, candidates.count > 3, let currency = rankingCurrency(candidates.dropFirst(2)) {
            let other = candidates.indices.dropFirst(2)
            if let largest = other.max(by: { candidates[$0].amount(in: currency) < candidates[$1].amount(in: currency) }) {
                let priority = candidates.remove(at: largest)
                candidates.insert(priority, at: 2)
            }
        }
        return candidates.prefix(limit).map(\.group)
    }

    /// Снимок сессии из уже упорядоченных групп. Магазины идут первыми. Два места
    /// доступны каналам, а пропущенные каналы уступают место новым вопросам.
    package static func questions(
        merchants: [UncategorizedReview.Group], channels: [ChannelGroup], deferred: [String]
    ) -> [Question] {
        let fresh = channels.filter { !deferred.contains($0.id) }.prefix(2)
        var result = merchants.prefix(defaultLimit - fresh.count).map(Question.merchant)
        result += fresh.map(Question.channel)
        let slots = min(2 - fresh.count, defaultLimit - result.count)
        let postponed = deferred.compactMap { id in channels.first { $0.id == id } }
        result += postponed.prefix(slots).map(Question.channel)
        return result
    }

    /// Без курсов сравнимы только суммы одной валюты. Для денежного места берём валюту
    /// с наибольшим числом оставшихся списаний, при равенстве — первую по коду ISO.
    private static func rankingCurrency(_ candidates: some Sequence<Candidate>) -> Currency? {
        var counts: [Currency: Int] = [:]
        for candidate in candidates {
            for (currency, count) in candidate.counts { counts[currency, default: 0] += count }
        }
        return counts.sorted {
            $0.value == $1.value ? $0.key.code < $1.key.code : $0.value > $1.value
        }.first?.key
    }

    /// Статистика для выбора мест не меняет ни состав группы, ни область действия правила.
    private struct Candidate {
        let group: UncategorizedReview.Group
        let key: String
        var count = 0
        var counts: [Currency: Int] = [:]
        /// Приоритет должен различать магазины даже при суммах за пределами Money.
        var totals: [Currency: Int128] = [:]

        init(group: UncategorizedReview.Group, key: String) {
            self.group = group
            self.key = key
            for item in group.transactions where QuickReview.isExpense(item) {
                count += 1
                counts[item.amount.currency, default: 0] += 1
                totals[item.amount.currency, default: 0] -= Int128(item.amount.minorUnits)
            }
        }

        func amount(in currency: Currency) -> Int128 { totals[currency, default: 0] }
    }
}
