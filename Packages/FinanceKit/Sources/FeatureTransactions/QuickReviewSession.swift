import Categorization
import Domain
import Foundation
import Observation

/// Состав и порядок вопросов фиксируются на время одного открытия. Текущий итог
/// берётся из модели после подтверждения записи, даже если подписка ещё не обновилась.
@MainActor
@Observable
final class QuickReviewSession {
    let review: UncategorizedViewModel
    let questions: [QuickReview.Question]
    let start: QuickReview.Progress
    let months: [DateInterval]
    let month: DateInterval?
    private(set) var index = 0
    private(set) var saving = false
    private(set) var ownTransfers = 0

    init(review: UncategorizedViewModel, questions: [QuickReview.Question], months: [DateInterval], month: DateInterval?) {
        self.review = review
        self.questions = questions
        self.months = months
        self.month = month
        start = review.progress(in: month)
    }

    /// Отсутствие текущей карточки означает конец очереди, даже если остались расходы.
    var current: QuickReview.Question? {
        questions.indices.contains(index) ? questions[index] : nil
    }

    /// Отсрочка скрывает магазин на 30 дней. Пропущенный канал возвращается после свежих вопросов.
    func skip() {
        guard !saving, let current else { return }
        switch current {
        case .merchant(let group): review.snooze(group)
        case .channel(let group): review.deferChannel(group, skipped: true)
        case .payment: break // Пропуск одного платежа не откладывает весь канал.
        }
        index += 1
    }

    /// Идентификатор защищает следующую карточку от повторного касания или запоздалого выбора.
    func answerMerchant(_ questionID: String, categoryID: FinanceCategory.ID) async {
        guard !saving, case .merchant(let group) = current, current?.id == questionID else { return }
        saving = true
        defer { saving = false }
        if await review.assign(group, to: categoryID, always: true) { index += 1 }
    }

    /// При отказе базы сохраняем позицию и выбор строк для повтора. Неотмеченные
    /// платежи остаются в расходах без категории и доступны при повторном входе.
    func answerChannel(
        _ questionID: String, answers: [FinanceTransaction.ID: QuickReview.ChannelAnswer]
    ) async {
        guard !saving, let current, current.id == questionID else { return }
        let channel: QuickReview.ChannelGroup
        switch current {
        case .merchant: return
        case .channel(let group), .payment(let group, _): channel = group
        }
        saving = true
        defer { saving = false }
        guard await review.saveChannel(channel, answers: answers) else { return }
        ownTransfers += answers.values.filter { $0 == .ownTransfer }.count
        if case .channel = current {
            review.deferChannel(channel, skipped: answers.count < channel.transactions.count)
        }
        index += 1
    }
}
