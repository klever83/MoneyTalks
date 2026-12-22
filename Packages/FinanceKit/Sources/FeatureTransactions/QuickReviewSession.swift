import Categorization
import Domain
import Foundation
import Observation

/// При открытии фиксируем порядок вопросов и наборы операций. Конфликты, подсказки
/// и итог берём из текущей модели, включая ответы до уведомления о записи.
@MainActor
@Observable
final class QuickReviewSession {
    /// В плане нет сохранённых конфликтов и подсказок. Два вопроса одного
    /// продавца различаются счётом и MCC, а при смене причины ищем те же строки.
    /// Для канала сохраняем сами платежи. После правки суммы ID остаётся прежним,
    /// но ответ на вопрос с исходной суммой уже нельзя применить к этому платежу.
    enum Slot: Identifiable {
        case merchant(id: String, key: String, rows: Set<FinanceTransaction.ID>)
        case channel(id: String, original: QuickReview.ChannelGroup)

        var id: String {
            switch self {
            case .merchant(let id, _, _), .channel(let id, _): id
            }
        }

        init?(_ question: QuickReview.Question) {
            switch question {
            case .merchant(let group):
                guard let key = group.merchantKey else { return nil }
                self = .merchant(id: question.id, key: key, rows: Set(group.transactions.map(\.id)))
            case .channel(let channel):
                self = .channel(id: question.id, original: channel)
            }
        }
    }

    let review: UncategorizedViewModel
    let questions: [Slot]
    let start: QuickReview.Progress
    private var cursor = 0
    private(set) var saving = false
    private(set) var ownTransfers = 0

    init(review: UncategorizedViewModel, questions: [QuickReview.Question]) {
        self.review = review
        self.questions = questions.compactMap(Slot.init)
        start = review.progress
    }

    /// Пропускаем уже разобранные вопросы. Если группу разделили или объединили,
    /// не распространяем ответ на новые или ранее пропущенные строки.
    /// На канале пользователь отмечает платежи явно, поэтому допустим поднабор.
    var active: (position: Int, question: QuickReview.Question)? {
        for position in questions.indices.dropFirst(cursor) {
            switch questions[position] {
            case .merchant(_, let key, let rows):
                if let group = review.groups.first(where: {
                    $0.isExpense && $0.merchantKey == key && $0.transactions.count == rows.count
                        && $0.transactions.allSatisfy { rows.contains($0.id) }
                }) {
                    return (position, .merchant(group))
                }
            case .channel(_, let original):
                if let channel = original.unchanged(in: review.channels) {
                    return (position, .channel(channel))
                }
            }
        }
        return nil
    }

    /// По исходному числу платежей карточка сообщает об изменениях и оставляет
    /// доступным групповой выбор, даже если в вопросе остался один платёж.
    func initialChannelCount(for questionID: String) -> Int? {
        guard case .channel(_, let original) = questions.first(where: { $0.id == questionID }) else { return nil }
        return original.transactions.count
    }

    var current: QuickReview.Question? { active?.question }
    var index: Int { active?.position ?? questions.count }

    /// «Не знаю» откладывает текущий вопрос. Пропущенный канал уступает место новым вопросам.
    func skip(_ questionID: String? = nil) {
        guard !saving, let active, questionID == nil || questionID == active.question.id else { return }
        switch active.question {
        case .merchant(let group): review.snooze(group)
        case .channel(let group): review.deferChannel(group, skipped: true)
        }
        cursor = active.position + 1
    }

    /// Идентификатор защищает следующую карточку от повторного касания или запоздалого выбора.
    /// После записи модель уже может показывать следующий вопрос, поэтому
    /// продвигаемся от позиции, которую проверили до ожидания ответа базы.
    func answerMerchant(_ questionID: String, categoryID: FinanceCategory.ID) async {
        guard !saving, let active, case .merchant(let group) = active.question,
              active.question.id == questionID else { return }
        saving = true
        defer { saving = false }
        if await review.assign(group, to: categoryID, always: true) { cursor = active.position + 1 }
    }

    /// При отказе базы сохраняем позицию и выбор строк для повтора. Неотмеченные
    /// платежи остаются в расходах без категории и доступны при повторном входе.
    func answerChannel(
        _ questionID: String, answers: [FinanceTransaction.ID: QuickReview.ChannelAnswer]
    ) async {
        guard !saving, let active, case .channel(let channel) = active.question,
              active.question.id == questionID else { return }
        saving = true
        defer { saving = false }
        guard await review.saveChannel(channel, answers: answers) else { return }
        ownTransfers += answers.values.filter { $0 == .ownTransfer }.count
        review.deferChannel(channel, skipped: answers.count < channel.transactions.count)
        cursor = active.position + 1
    }
}
