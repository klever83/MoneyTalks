import Domain
import Foundation
import StatementImport

private extension ImportLink {
    /// Отметка любой из двух строк скрывает переключатель целиком.
    func isHidden(by skipped: Set<FinanceTransaction.ID>) -> Bool {
        skipped.contains(outgoing.id) || skipped.contains(incoming.id)
    }
}

/// Решения в пределах открытого файла. Явные ответы, занятые стороны и снимки
/// для проверки истории имеют разный срок жизни.
struct PreviewTransferSelection: Sendable {
    /// У всех исчезнувших на одном шаге пар общий снимок, даже если они вернутся по очереди.
    private struct Suspended: Sendable {
        let accountID: Account.ID
        var links: [ImportLink]
        let snapshot: any ImportTransferSnapshot
    }

    /// Отказы и ещё не проверенные запросы на возврат именно этой пары.
    var choices: [UUID: ImportLink] = [:]
    /// Стороны снятых и временно скрытых связей последнего опубликованного плана.
    private(set) var reserved: [ImportLink] = []
    private var original: [ImportLink] = []
    private var suspended: [Suspended] = []

    /// Отмена или смена решения по холду меняет саму покупку с этим ID.
    /// Не применяем к новой версии отказ от пары, снятый с прежней.
    mutating func forget(_ id: FinanceTransaction.ID) {
        func involves(_ link: ImportLink) -> Bool { link.outgoing.id == id || link.incoming.id == id }
        choices = choices.filter { !involves($0.value) }
        reserved.removeAll(where: involves)
        original.removeAll(where: involves)
        for index in suspended.indices { suspended[index].links.removeAll(where: involves) }
        suspended.removeAll { $0.links.isEmpty }
    }

    /// Состав занятых сторон определяет полный план до первой отметки.
    /// Промежуточная пара не меняет результат следующей отметки. Явный отказ
    /// или самостоятельная правка имеют приоритет перед исходной связью.
    func hiddenLinks(skipped: Set<FinanceTransaction.ID>, occupied: Set<FinanceTransaction.ID>) -> [ImportLink] {
        guard !skipped.isEmpty else { return [] }
        return original.filter {
            $0.kind == .transfer && $0.isHidden(by: skipped)
                && !occupied.contains($0.outgoing.id) && !occupied.contains($0.incoming.id)
        }
    }

    /// При возврате строк или счёта сверяем каждую пару с её исходными конкурентами.
    /// Для проверки самих сторон возвращаем также ещё скрытые связи.
    func verify(
        accountID: Account.ID, skipped: Set<FinanceTransaction.ID>, in recent: [FinanceTransaction]
    ) throws -> [ImportLink] {
        var tracked: [ImportLink] = []
        for group in suspended where group.accountID == accountID {
            tracked.append(contentsOf: group.links)
            let active = group.links.filter { !$0.isHidden(by: skipped) && choices[$0.id]?.isExcluded != true }
            guard !active.isEmpty else { continue }
            let ids = Set(active.map(\.id))
            try group.snapshot.validateHistory(recent, newTransactions: [], check: .resume(pairIDs: ids))
        }
        return tracked
    }

    /// Переносим снимок ушедших из плана пар до их нового показа или возврата
    /// всех строк счёта. Частичный возврат без пары ещё не завершает проверку.
    /// Для явного отказа снимок нужен до успешного включения переключателя.
    mutating func update(from previous: ImportPlan?, to plan: ImportPlan, reserved: [ImportLink]) {
        self.reserved = reserved
        let partial = !plan.excludedPostings.isEmpty
        if !partial { original = plan.links }
        let visible = Set(plan.links.lazy.filter { !$0.isExcluded }.map(\.id))
        for index in suspended.indices where suspended[index].accountID == plan.account.id {
            suspended[index].links.removeAll {
                visible.contains($0.id) || (!partial && choices[$0.id]?.isExcluded != true)
            }
        }
        suspended.removeAll { $0.links.isEmpty }

        guard let previous, let snapshot = previous.snapshot.transfers else { return }
        let leaving = previous.account.id != plan.account.id
        let hidden = previous.links.filter {
            $0.kind == .transfer && !$0.isExcluded && !visible.contains($0.id)
                && (leaving || partial || choices[$0.id]?.isExcluded == true)
        }
        if !hidden.isEmpty {
            suspended.append(Suspended(accountID: previous.account.id, links: hidden, snapshot: snapshot))
        }
    }
}

/// Решения для одного счёта и одной партии. Пропуск повтора может скрыть
/// переключатель. Отказ закреплён за парой, отложенная категория — за строкой.
struct PreviewTransferDecisions {
    typealias ID = FinanceTransaction.ID

    /// Отказ остаётся в силе, если после локальных правок нельзя вернуть именно эту пару.
    struct UnavailableLink: Error {
        let id: UUID
    }

    private let previous: ImportPlan?
    private let selection: PreviewTransferSelection
    private let links: [ImportLink]
    private let recent: [FinanceTransaction]
    let excludedLinks: [ImportLink]
    private let reservedIDs: Set<ID>
    let manualCategories: [ID: FinanceCategory.ID?]
    let unavailableCategories: Set<ID>
    let deferredCategoryIDs: Set<ID>
    private let edits: [ID: PreviewCategoryEdit]
    private let expectedNew: Set<ID>
    private let skipped: Set<ID>

    /// Вычисляем исключения по явным ответам и текущему набору отметок.
    /// До подбора сверяем историю показанных и возвращающихся связей. Отложенная
    /// категория допускает поиск даже после промежуточного плана без пары.
    init(
        accountID: Account.ID, batchID: UUID, previous: ImportPlan?, recent: [FinanceTransaction],
        selection: PreviewTransferSelection, categoryEdits: [ID: PreviewCategoryEdit],
        categories: PreviewCategories, skipped: Set<ID>
    ) throws {
        self.recent = recent
        self.skipped = skipped
        self.selection = selection
        let previous = previous.flatMap { $0.batchID == batchID ? $0 : nil }
        self.previous = previous
        let links = selection.choices.values.filter { link in
            (link.outgoing.importBatchID == batchID && link.outgoing.accountID == accountID)
                || (link.incoming.importBatchID == batchID && link.incoming.accountID == accountID)
        }
        self.links = links
        edits = categoryEdits.filter { $0.value.accountID == accountID }
        deferredCategoryIDs = Set(edits.filter { $0.value.isDeferred }.keys)
        let independent = edits.filter { !$0.value.isDeferred }
        manualCategories = independent.filter { $0.value.isAvailable(in: categories) }.mapValues(\.categoryID)
        unavailableCategories = Set(independent.keys).subtracting(manualCategories.keys)

        let declined = links.filter(\.isExcluded)
        let occupied = Set(declined.flatMap { [$0.outgoing.id, $0.incoming.id] }).union(independent.keys)
        let hidden = selection.hiddenLinks(skipped: skipped, occupied: occupied)
        excludedLinks = declined + hidden
        reservedIDs = Set(excludedLinks.flatMap { [$0.outgoing.id, $0.incoming.id] }).union(skipped)
        var expected = Set(edits.keys)
        if let previous, previous.account.id == accountID {
            expected.formUnion(previous.newTransactions.map(\.id))
            expected.formUnion(previous.excludedPostings.map(\.id))
            try previous.snapshot.transfers?.validateHistory(
                recent, newTransactions: previous.newTransactions, check: .replan(reserved: reservedIDs)
            )
        }
        let tracked = try selection.verify(accountID: accountID, skipped: skipped, in: recent)
        let sides = (links + hidden + tracked).flatMap { [$0.outgoing, $0.incoming] }
        if !sides.isEmpty {
            let history = Set(recent)
            for side in sides {
                try Task.checkCancellation()
                if side.importBatchID == batchID {
                    // Сторона кошелька создаётся отдельно от строк выписки.
                    if side.accountID == accountID { expected.insert(side.id) }
                } else if !history.contains(side) {
                    throw ImportCommitError.stalePreview
                }
            }
        }
        expectedNew = expected
    }

    /// Совпадение постоянного ID не превращает платёж другой партии в новую строку.
    /// Только явное включение переключателя требует прежнюю пару. Возврат
    /// строк или счёта допускает новый подбор после сверки истории. Решения
    /// и снимки вступают в силу только при публикации соответствующего плана.
    func validatedSelection(for plan: ImportPlan) throws -> PreviewTransferSelection {
        // «Отложить» возвращает строку из списка к записи в список вопросов.
        // Её наличие, состав кандидатов и версии холдов проверяются в ImportModel.
        let rows = Set(plan.newTransactions.map(\.id)).union(plan.excludedPostings.map(\.id))
            .union(plan.holdReview?.rows.map(\.id) ?? [])
        guard expectedNew.isSubset(of: rows), rows.isDisjoint(with: recent.lazy.map(\.id)) else {
            throw ImportCommitError.stalePreview
        }
        var updated = selection
        updated.update(from: previous, to: plan, reserved: excludedLinks)
        guard !links.isEmpty else { return updated }
        let proposals = Dictionary(uniqueKeysWithValues: plan.links.map { ($0.id, $0) })
        for decision in links {
            try Task.checkCancellation()
            if decision.isHidden(by: skipped) { continue }
            if !decision.isExcluded, decision.kind == .transfer, proposals[decision.id] == nil {
                throw UnavailableLink(id: decision.id)
            }
            guard let link = proposals[decision.id], link.isExcluded == decision.isExcluded,
                  link.outgoing.id == decision.outgoing.id, link.incoming.id == decision.incoming.id
            else { throw ImportCommitError.stalePreview }
            // Запрос на возврат выполнен. Дальше за автоматическую пару отвечает
            // снимок опубликованного плана, в том числе при смене счёта.
            if !decision.isExcluded { updated.choices[decision.id] = nil }
        }
        return updated
    }

    /// Сохраняем назначение обеих сторон при повторном снятии связи. У включённой
    /// пары категория отложена до снятия. Правку нельзя перенести на другой холд.
    func applyEdits(to plan: inout ImportPlan, categories: PreviewCategories) throws {
        guard !edits.isEmpty else { return }
        for index in plan.newTransactions.indices {
            try Task.checkCancellation()
            let id = plan.newTransactions[index].id
            guard let edit = edits[id] else { continue }
            guard edit.originalHold == plan.replacedHoldByTransactionID[id] else {
                throw ImportCommitError.stalePreview
            }
            guard deferredCategoryIDs.contains(id) else { continue }
            if plan.newTransactions[index].transferPairID != nil {
                guard !reservedIDs.contains(id) else { throw ImportCommitError.stalePreview }
                continue
            }
            edit.apply(to: &plan, at: index, categories: categories)
        }
    }
}
