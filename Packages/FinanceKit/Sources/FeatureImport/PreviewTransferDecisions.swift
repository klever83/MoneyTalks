import Domain
import Foundation
import StatementImport

/// Решения в пределах открытого файла. Снимок хранится один раз для всех пар,
/// которые исчезли из подбора при одном пересчёте, до их возврата.
struct PreviewTransferSelection: Sendable {
    private struct Suspended: Sendable {
        var ids: Set<UUID>
        let snapshot: any ImportTransferSnapshot
    }

    var links: [UUID: ImportLink] = [:]
    private var suspended: [Suspended] = []

    /// Удерживаем обе стороны, пока хотя бы одна строка зачтена как повтор.
    /// При явном отказе тоже сохраняем основания пары на случай её возврата.
    mutating func suspend(in plan: ImportPlan, skipped: Set<FinanceTransaction.ID>) {
        guard !skipped.isEmpty || !links.isEmpty else { return }
        var ids = Set<UUID>()
        for link in plan.links where !link.isExcluded {
            let hidden = skipped.contains(link.outgoing.id) || skipped.contains(link.incoming.id)
            guard hidden || links[link.id]?.isExcluded == true else { continue }
            if links[link.id] == nil { links[link.id] = link }
            if link.kind == .transfer { ids.insert(link.id) }
        }
        if !ids.isEmpty, let snapshot = plan.snapshot.transfers {
            suspended.append(Suspended(ids: ids, snapshot: snapshot))
        }
    }

    /// Проверяем только вернувшиеся пары, каждая со своим исходным набором
    /// кандидатов. При отмене расчёта модель сохранит прежние снимки.
    mutating func resume(_ active: Set<UUID>, in recent: [FinanceTransaction]) throws -> Set<UUID> {
        guard !active.isEmpty, !suspended.isEmpty else { return [] }
        var verified = Set<UUID>()
        for index in suspended.indices {
            let ids = suspended[index].ids.intersection(active)
            guard !ids.isEmpty else { continue }
            try suspended[index].snapshot.validateHistory(recent, newTransactions: [], check: .resume(pairIDs: ids))
            verified.formUnion(ids)
            suspended[index].ids.subtract(ids)
        }
        suspended.removeAll { $0.ids.isEmpty }
        return verified
    }
}

/// Решения для одного счёта и одной партии. Переключатель может исчезнуть из
/// превью при зачёте повтора, но его участники и ручные правки остаются за ним.
struct PreviewTransferDecisions {
    typealias ID = FinanceTransaction.ID

    /// Отказ остаётся в силе, если после локальных правок нельзя вернуть именно эту пару.
    struct UnavailableLink: Error {
        let id: UUID
    }

    private let selection: PreviewTransferSelection
    private let restoring: Set<UUID>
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
        selection: PreviewTransferSelection, categoryEdits: [ID: PreviewCategoryEdit],
        categories: PreviewCategories, skipped: Set<ID>
    ) throws {
        self.recent = recent
        self.skipped = skipped
        var selection = selection
        let previous = previous.flatMap { $0.batchID == batchID && $0.account.id == accountID ? $0 : nil }
        if let previous { selection.suspend(in: previous, skipped: skipped) }
        let links = selection.links.values.filter { link in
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
        var verified = Set<UUID>()
        if let previous {
            expected.formUnion(previous.newTransactions.map(\.id))
            expected.formUnion(previous.excludedPostings.map(\.id))
            let transfers = previous.snapshot.transfers
            try transfers?.validateHistory(
                recent, newTransactions: previous.newTransactions, check: .replan(reserved: reservedIDs)
            )
            verified.formUnion(transfers?.inserted.compactMap(\.transferPairID) ?? [])
        }
        let active = Set(links.map(\.id)).subtracting(excludedLinks.map(\.id))
        let resumed = try selection.resume(active, in: recent)
        // Включение снятого переключателя требует исходную пару. При снятии
        // отметок повторов пользователь лишь возвращает строки в общий поиск.
        restoring = resumed.intersection(previous?.links.filter(\.isExcluded).map(\.id) ?? [])
        verifiedPairs = verified.union(resumed)
        self.selection = selection
        expectedNew = expected
    }

    /// Совпадение постоянного ID не превращает платёж другой партии в новую строку.
    /// При возврате на счёт проверяем и сохранённую сторону временно скрытой пары.
    /// После сверки истории требуем прежнюю пару при самом возврате. Если её уже
    /// показали включённой, дальнейшие правки могут изменить подбор. Обновлённые
    /// решения вступают в силу только при публикации нового плана.
    func validatedSelection(for plan: ImportPlan) throws -> PreviewTransferSelection {
        let rows = Set(plan.newTransactions.map(\.id)).union(plan.excludedPostings.map(\.id))
        guard expectedNew.isSubset(of: rows), rows.isDisjoint(with: recent.lazy.map(\.id)) else {
            throw ImportCommitError.stalePreview
        }
        guard !links.isEmpty else { return selection }
        var updated = selection
        let proposals = Dictionary(uniqueKeysWithValues: plan.links.map { ($0.id, $0) })
        let history = Set(recent)
        for decision in links {
            try Task.checkCancellation()
            for side in [decision.outgoing, decision.incoming] where side.importBatchID != plan.batchID {
                guard history.contains(side) else { throw ImportCommitError.stalePreview }
            }
            if skipped.contains(decision.incoming.id) || skipped.contains(decision.outgoing.id) { continue }
            if !decision.isExcluded, verifiedPairs.contains(decision.id), proposals[decision.id] == nil {
                if restoring.contains(decision.id) { throw UnavailableLink(id: decision.id) }
                updated.links[decision.id] = nil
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
            updated.links[link.id] = link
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
