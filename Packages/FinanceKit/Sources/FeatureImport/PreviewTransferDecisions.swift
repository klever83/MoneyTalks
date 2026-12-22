import Domain
import Foundation
import StatementImport

/// Решения для одного счёта и одной партии. Переключатель может исчезнуть из
/// превью при зачёте повтора, но его участники и ручные правки остаются за ним.
struct PreviewTransferDecisions {
    typealias ID = FinanceTransaction.ID

    private let decisions: [UUID: ImportLink]
    private let links: [ImportLink]
    private let recent: [FinanceTransaction]
    private let verifiedPairs: Set<UUID>
    let excludedLinks: [ImportLink]
    private let reservedIDs: Set<ID>
    let manualCategories: [ID: FinanceCategory.ID?]
    let unavailableCategories: Set<ID>
    let deferredCategoryIDs: Set<ID>
    private let edits: [ID: PreviewCategoryEdit]
    private let expectedNew: Set<ID>
    private let skipped: Set<ID>

    /// Пропуск любой стороны временно приостанавливает всю пару. Категорию такой
    /// строки применяем после распределения пар, чтобы можно было вернуть ту же связь.
    /// Прежде чем разрешить новый подбор, сверяем историю всех ранее принятых пар.
    init(
        accountID: Account.ID, batchID: UUID, previous: ImportPlan?, recent: [FinanceTransaction],
        decisions: [UUID: ImportLink], categoryEdits: [ID: PreviewCategoryEdit],
        categories: PreviewCategories, skipped: Set<ID>
    ) throws {
        self.decisions = decisions
        self.recent = recent
        self.skipped = skipped
        let links = decisions.values.filter { link in
            (link.outgoing.importBatchID == batchID && link.outgoing.accountID == accountID)
                || (link.incoming.importBatchID == batchID && link.incoming.accountID == accountID)
        }
        self.links = links
        excludedLinks = links.filter {
            $0.isExcluded || skipped.contains($0.outgoing.id) || skipped.contains($0.incoming.id)
        }
        reservedIDs = Set(excludedLinks.flatMap { [$0.outgoing.id, $0.incoming.id] }).union(skipped)
        let sides = links.flatMap { [$0.outgoing, $0.incoming] }
        let linkedIDs = Set(sides.map(\.id))
        edits = categoryEdits.filter { $0.value.accountID == accountID }
        deferredCategoryIDs = Set(edits.keys).intersection(linkedIDs)
        let independent = edits.filter { !linkedIDs.contains($0.key) }
        manualCategories = independent.filter { $0.value.isAvailable(in: categories) }.mapValues(\.categoryID)
        unavailableCategories = Set(independent.keys).subtracting(manualCategories.keys)

        var expected = Set(edits.keys)
        for side in sides where side.importBatchID == batchID && side.accountID == accountID {
            expected.insert(side.id)
        }
        if let previous, previous.batchID == batchID, previous.account.id == accountID {
            expected.formUnion(previous.newTransactions.map(\.id))
            expected.formUnion(previous.excludedPostings.map(\.id))
            let transfers = previous.snapshot.transfers
            try transfers?.validateHistory(
                recent, newTransactions: previous.newTransactions, check: .replan(reserved: reservedIDs)
            )
            verifiedPairs = Set(transfers?.inserted.compactMap(\.transferPairID) ?? [])
        } else {
            verifiedPairs = []
        }
        expectedNew = expected
    }

    /// Совпадение постоянного ID не превращает платёж другой партии в новую строку.
    /// При возврате на счёт проверяем и сохранённую сторону временно скрытой пары.
    /// После сверки истории требуем прежнюю пару при самом возврате. Если её уже
    /// показали включённой, дальнейшие правки могут изменить подбор. Обновлённые
    /// решения вступают в силу только при публикации нового плана.
    func validatedLinks(for plan: ImportPlan) throws -> [UUID: ImportLink] {
        let rows = Set(plan.newTransactions.map(\.id)).union(plan.excludedPostings.map(\.id))
        guard expectedNew.isSubset(of: rows), rows.isDisjoint(with: recent.lazy.map(\.id)) else {
            throw ImportCommitError.stalePreview
        }
        guard !links.isEmpty else { return decisions }
        var updated = decisions
        let proposals = Dictionary(uniqueKeysWithValues: plan.links.map { ($0.id, $0) })
        let history = Set(recent)
        for decision in links {
            try Task.checkCancellation()
            for side in [decision.outgoing, decision.incoming] where side.importBatchID != plan.batchID {
                guard history.contains(side) else { throw ImportCommitError.stalePreview }
            }
            if skipped.contains(decision.incoming.id) || skipped.contains(decision.outgoing.id) { continue }
            if !decision.isExcluded, verifiedPairs.contains(decision.id), proposals[decision.id] == nil {
                updated[decision.id] = nil
                continue
            }
            guard let link = proposals[decision.id], link.isExcluded == decision.isExcluded,
                  link.outgoing.id == decision.outgoing.id, link.incoming.id == decision.incoming.id
            else { throw ImportCommitError.stalePreview }
        }
        // Отложенная категория принадлежит строке выписки. Если теперь она
        // в другой паре, вернём правку при снятии уже этой связи.
        for link in plan.links where !link.isExcluded
            && (deferredCategoryIDs.contains(link.outgoing.id) || deferredCategoryIDs.contains(link.incoming.id)) {
            updated[link.id] = link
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
            edit.apply(to: &plan.newTransactions[index], categories: categories)
        }
    }
}
