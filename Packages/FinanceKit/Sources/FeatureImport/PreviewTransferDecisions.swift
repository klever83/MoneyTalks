import Domain
import Foundation
import StatementImport

/// Решения для одного счёта и одной партии. Переключатель может исчезнуть из
/// превью при зачёте повтора, но его участники и ручные правки остаются за ним.
struct PreviewTransferDecisions {
    typealias ID = FinanceTransaction.ID

    private let links: [ImportLink]
    let excludedLinks: [ImportLink]
    let reservedIDs: Set<ID>
    let manualCategories: [ID: FinanceCategory.ID?]
    let unavailableCategories: Set<ID>
    private let edits: [ID: PreviewCategoryEdit]
    private let linkedIDs: Set<ID>
    private let expectedNew: Set<ID>
    private let skipped: Set<ID>

    /// Пропуск любой стороны временно приостанавливает всю пару. Категорию такой
    /// строки применяем после распределения пар, чтобы можно было вернуть ту же связь.
    init(
        accountID: Account.ID, batchID: UUID, previous: ImportPlan?, decisions: [UUID: ImportLink],
        categoryEdits: [ID: PreviewCategoryEdit], categories: PreviewCategories, skipped: Set<ID>
    ) {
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
        self.linkedIDs = linkedIDs
        edits = categoryEdits.filter { $0.value.accountID == accountID }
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
        }
        expectedNew = expected
    }

    /// Совпадение постоянного ID не превращает платёж другой партии в новую строку.
    /// При возврате на счёт проверяем и сохранённую сторону временно скрытой пары.
    func validate(_ plan: ImportPlan, recent: [FinanceTransaction]) throws {
        let rows = Set(plan.newTransactions.map(\.id)).union(plan.excludedPostings.map(\.id))
        guard expectedNew.isSubset(of: rows), rows.isDisjoint(with: recent.lazy.map(\.id)) else {
            throw ImportCommitError.stalePreview
        }
        guard !links.isEmpty else { return }
        let proposals = Dictionary(uniqueKeysWithValues: plan.links.map { ($0.id, $0) })
        let history = Set(recent)
        for decision in links {
            try Task.checkCancellation()
            for side in [decision.outgoing, decision.incoming] where side.importBatchID != plan.batchID {
                guard history.contains(side) else { throw ImportCommitError.stalePreview }
            }
            if skipped.contains(decision.incoming.id) || skipped.contains(decision.outgoing.id) { continue }
            guard let link = proposals[decision.id], link.isExcluded == decision.isExcluded,
                  link.outgoing.id == decision.outgoing.id, link.incoming.id == decision.incoming.id
            else { throw ImportCommitError.stalePreview }
        }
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
            if linkedIDs.contains(id), reservedIDs.contains(id) {
                guard plan.newTransactions[index].transferPairID == nil else { throw ImportCommitError.stalePreview }
                edit.apply(to: &plan.newTransactions[index], categories: categories)
            }
        }
    }
}
