import Categorization
import Domain

extension QuickReview.ChannelGroup {
    /// Пока открыт вопрос, оставляем только неизменные строки его снимка.
    /// Новую выписку или отредактированную сумму можно разобрать при следующем входе.
    func unchanged(in channels: [Self]) -> Self? {
        guard let current = channels.first(where: { $0.id == id }) else { return nil }
        if current.transactions == transactions { return self }
        let shown = Dictionary(uniqueKeysWithValues: transactions.lazy.map { ($0.id, $0) })
        let ids = Set(current.transactions.lazy.filter { shown[$0.id] == $0 }.map(\.id))
        return ids.count == transactions.count ? self : selecting(ids)
    }
}

/// Снимок для сохранения. В подтверждение входят только явно указанные свои переводы,
/// а при записи проверяем и их, и платежи с выбранной категорией.
struct ChannelPaymentReply {
    typealias Answers = [FinanceTransaction.ID: QuickReview.ChannelAnswer]

    let answers: Answers
    let marked: QuickReview.ChannelGroup
    let own: QuickReview.ChannelGroup?

    init?(_ answers: Answers, in channel: QuickReview.ChannelGroup) {
        guard let marked = channel.selecting(Set(answers.keys)),
              marked.transactions.count == answers.count else { return nil }
        self.answers = answers
        self.marked = marked
        let transfers = Set(answers.compactMap { $0.value == .ownTransfer ? $0.key : nil })
        own = transfers.isEmpty ? nil : marked.selecting(transfers)
    }

    /// Между нажатием кнопки и началом задачи подписка могла доставить новую версию строки.
    @MainActor
    func save(in session: QuickReviewSession, questionID: String) async {
        guard !session.saving, session.current?.id == questionID else { return }
        guard marked.unchanged(in: session.review.channels)?.transactions.count == answers.count else {
            session.review.errorMessage = String(localized: "Операции изменились. Откройте список заново.")
            return
        }
        await session.answerChannel(questionID, answers: answers)
    }
}

/// Получателей ответа фиксируем при открытии списка категорий. Изменение
/// посторонней строки не прерывает выбор, изменение любой целевой отменяет его целиком.
enum ChannelAnswerTarget: Hashable, Identifiable {
    case row(FinanceTransaction.ID)
    case selection(Set<FinanceTransaction.ID>)

    var id: Self { self }

    func isAffected(by changed: Set<FinanceTransaction.ID>) -> Bool {
        switch self {
        case .row(let id): changed.contains(id)
        case .selection(let ids): !ids.isDisjoint(with: changed)
        }
    }
}
