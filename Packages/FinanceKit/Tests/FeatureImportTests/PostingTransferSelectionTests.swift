import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    /// Без ранней строки выписки две сохранённые операции ближе друг к другу.
    /// При возврате ранней строки неоднозначность снова освобождает партнёра поздней.
    private func deferredPostingTransfer(incoming: Bool) async throws -> (ImportModel, PostingMatches, ImportLink) {
        _ = try await history([payment("Покупка", -10_000), payment("Зарплата", 10_000)])
        let amount: Int64 = incoming ? 10_000 : -10_000
        let second = Account(name: "Банк Б", kind: .card, currency: .byn)
        let third = Account(name: "Банк В", kind: .card, currency: .byn)
        try await accounts.save(second)
        try await accounts.save(third)
        let partner = FinanceTransaction(accountID: second.id, bookedAt: Self.day,
                                         amount: Money(minorUnits: -amount, currency: .byn),
                                         merchantRaw: "Перевод P2P", source: .manual)
        let rival = FinanceTransaction(accountID: third.id, bookedAt: Self.day, amount: partner.amount.negated,
                                       merchantRaw: "Перевод P2P", source: .manual)
        try await transactions.save([partner, rival])
        var later = payment("Перевод P2P", amount)
        later.bookedAt.addTimeInterval(900)
        let model = try await comparison([payment("Перевод P2P", -amount), later])
        let review = try #require(model.postingMatches)
        try #require(review.groups.count == 2 && review.groups.allSatisfy(\.isSinglePair))
        let link = try #require(model.plan?.links.first)
        try #require(model.plan?.transferLinks.map(\.transactionID) == [partner.id])
        let edited = incoming ? link.incoming : link.outgoing
        try #require(edited.bookedAt == later.bookedAt)
        await model.setIncluded(false, link: link)
        model.setCategory(FinanceCategory.systemID(for: incoming ? "salary" : "gifts"), for: edited.id)
        try #require(model.plan?.newTransactions.first { $0.id == edited.id }?.categoryLocked == true)
        await model.setIncluded(true, link: link)
        try #require(model.plan?.transferLinks.map(\.pairID) == [link.id])
        return (model, review, link)
    }

    @Test("Отложенная категория не меняет подбор при общем и поочерёдном возврате строк",
          arguments: [false, true], PostingSequence.all)
    func postingDeferredCategoryReset(incoming: Bool, steps: PostingSequence) async throws {
        let (model, review, link) = try await deferredPostingTransfer(incoming: incoming)
        let initial = try #require(model.plan)
        let edited = incoming ? link.incoming : link.outgoing
        let category = FinanceCategory.systemID(for: incoming ? "salary" : "gifts")
        let before = try await transactions.transactions(TransactionQuery())
        let rival = try #require(before.first { $0.accountID != initial.account.id && $0.amount == edited.amount })
        try await cyclePostings(steps, in: model, review: review) { visible in
            let row = try #require(model.plan?.newTransactions.first)
            if visible.id == edited.id {
                #expect(row.transferPairID == nil && row.categoryLocked && row.categoryID == category)
            } else {
                // Поздняя строка пропущена, её партнёр занят. Ранней остаётся только банк В.
                #expect(model.plan?.transferLinks.map(\.transactionID) == [rival.id])
            }
        }
        let plan = try #require(model.plan)
        #expect(plan.batchID == initial.batchID && plan.transferLinks == initial.transferLinks)
        #expect(plan.newTransactions.map(\.transferPairID) == initial.newTransactions.map(\.transferPairID))
        #expect(plan.newTransactions.allSatisfy { !$0.categoryLocked })
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(Set(saved.filter { $0.transferPairID == link.id }.map(\.id)) == [link.incoming.id, link.outgoing.id])
        try await checkTransferTotals(20_000)
        try await GRDBImportRepository(database: database).rollback(plan.batchID)
        let remaining = try await transactions.transactions(TransactionQuery())
        #expect(Set(remaining.map(\.id)) == Set(before.map(\.id)) && remaining.allSatisfy { $0.transferPairID == nil })
        try await checkTransferTotals(20_000)
    }

    @Test("Частичный возврат без пары сохраняет проверку исходной стороны до полного сброса",
          arguments: [false, true], [SuspendedHistory.edited, .competitor, .unrelated])
    func postingDeferredCategoryHistory(incoming: Bool, change: SuspendedHistory) async throws {
        let (model, review, link) = try await deferredPostingTransfer(incoming: incoming)
        let edited = incoming ? link.incoming : link.outgoing
        var partner = incoming ? link.outgoing : link.incoming
        await model.setAllSinglePostings(true, reviewID: review.id)
        await model.setPosting(edited.id, matching: nil, reviewID: review.id)
        let free = try #require(model.plan?.newTransactions.first)
        try #require(free.id == edited.id && free.categoryLocked && free.transferPairID == nil)
        if change == .edited {
            partner.merchantRaw = "Перевод P2P исправлен"
            try await transactions.save([partner])
        } else {
            var extra = FinanceTransaction(accountID: partner.accountID, bookedAt: edited.bookedAt, amount: partner.amount,
                                           merchantRaw: "Перевод P2P", source: .manual)
            if change == .unrelated { extra.amount.minorUnits += 1 }
            try await transactions.save([extra])
        }
        let before = try await transactions.transactions(TransactionQuery())
        await model.setAllSinglePostings(false, reviewID: review.id)
        if change == .unrelated {
            #expect(model.phase == .preview && model.plan?.transferLinks.map(\.pairID) == [link.id])
        } else {
            #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
            #expect(!model.canConfirm && model.plan == nil)
        }
        #expect(try await transactions.transactions(TransactionQuery()) == before)
    }

    enum DeferredEdit: CaseIterable { case keep, hide, clear, reassign }

    @Test("Новое решение по свободной строке имеет приоритет, прежняя отложенная категория допускает возврат пары",
          arguments: [false, true], DeferredEdit.allCases)
    func postingDeferredCategoryEdit(incoming: Bool, choice: DeferredEdit) async throws {
        let (model, review, link) = try await deferredPostingTransfer(incoming: incoming)
        let edited = incoming ? link.incoming : link.outgoing
        let key = incoming ? "salary" : "gifts"
        let category = FinanceCategory.systemID(for: key)
        let other = try #require(review.groups.first { $0.incoming[0].id != edited.id })
        await model.setPosting(other.incoming[0].id, matching: other.saved[0].id, reviewID: review.id)
        let released = try #require(model.plan?.newTransactions.first)
        try #require(released.id == edited.id && released.categoryLocked && released.categoryID == category)
        let independent = choice == .clear || choice == .reassign
        if independent { model.setCategory(choice == .clear ? nil : category, for: edited.id) }
        model.overlapAccepted = true
        try await hideTransferCategory(choice == .hide ? key : "taxi", in: model)
        await model.setAllSinglePostings(false, reviewID: review.id)
        try #require(model.phase == .preview)
        if independent {
            #expect(model.plan?.links.isEmpty == true)
        } else {
            try #require(model.plan?.transferLinks.map(\.pairID) == [link.id])
            await model.setIncluded(false, link: link)
            try #require(model.plan?.links.first?.isExcluded == true)
        }
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        let row = try #require(saved.first { $0.id == edited.id })
        #expect(row.transferPairID == nil && row.categoryLocked == (choice != .hide))
        if choice == .hide { #expect(row.categoryID != category) }
        else { #expect(row.categoryID == (choice == .clear ? nil : category)) }
    }

    @Test("Вернувшаяся категория свободной строки не меняет соседнюю пару между превью и записью",
          arguments: [false, true])
    func postingDeferredCategoryNeighbor(incoming: Bool) async throws {
        _ = try await history([payment("Покупка", -10_000), payment("Зарплата", 10_000)])
        let bank = Account(name: "Банк Б", kind: .card, currency: .byn)
        try await accounts.save(bank)
        let amount: Int64 = incoming ? 10_000 : -10_000
        let partners = [amount, amount, -amount].enumerated().map { index, value in
            FinanceTransaction(accountID: bank.id, bookedAt: Self.day.addingTimeInterval(index == 1 ? 3_600 : 0),
                               amount: Money(minorUnits: value, currency: .byn), merchantRaw: "Перевод P2P", source: .manual)
        }
        try await transactions.save(partners)
        let model = try await comparison([payment("Перевод 123456", -amount), payment("Перевод 123456", amount)])
        let review = try #require(model.postingMatches)
        try #require(model.plan?.transferLinks.map(\.transactionID) == [partners[1].id])
        let first = try #require(review.groups.first { $0.incoming[0].amount.minorUnits == -amount })
        await model.setPosting(first.incoming[0].id, matching: first.saved[0].id, reviewID: review.id)
        let link = try #require(model.plan?.links.first)
        try #require(model.plan?.transferLinks.map(\.transactionID) == [partners[2].id])
        let edited = incoming ? link.incoming : link.outgoing
        let category = FinanceCategory.systemID(for: incoming ? "salary" : "gifts")
        await model.setIncluded(false, link: link)
        model.setCategory(category, for: edited.id)
        await model.setIncluded(true, link: link)
        try #require(model.plan?.transferLinks.map(\.pairID) == [link.id])
        await model.setAllSinglePostings(false, reviewID: review.id)
        let plan = try #require(model.plan)
        let free = try #require(plan.newTransactions.first { $0.id == edited.id })
        try #require(free.categoryLocked && free.categoryID == category && free.transferPairID == nil)
        #expect(plan.transferLinks.map(\.transactionID) == [partners[0].id])
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.first { $0.id == edited.id }?.categoryID == category)
        #expect(saved.first { $0.id == partners[0].id }?.transferPairID == plan.links.first?.id)
    }

    enum PartialReturnTarget: CaseIterable {
        case new, existing, declined, reenabled, edited, competitor, unrelated
    }

    @Test("Смена счёта после частичного возврата сохраняет решения и проверяет историю временной пары",
          arguments: [false, true], PartialReturnTarget.allCases)
    func postingPartialReturnTarget(incoming: Bool, choice: PartialReturnTarget) async throws {
        let (model, review, partner) = try await ambiguousPostingTransfers(incoming: incoming)
        let initial = try #require(model.plan)
        let other = try #require(review.groups.first { $0.incoming[0].amount == partner.amount })
        let paired = try #require(review.groups.first { $0.id != other.id })
        await model.setPosting(other.incoming[0].id, matching: other.saved[0].id, reviewID: review.id)
        try #require(model.plan?.transferLinks.map(\.transactionID) == [partner.id])
        await model.setPosting(paired.incoming[0].id, matching: paired.saved[0].id, reviewID: review.id)
        try #require(model.plan?.onlyPostingDecisions == true)
        await model.setPosting(paired.incoming[0].id, matching: nil, reviewID: review.id)
        try #require(model.plan?.transferLinks.map(\.transactionID) == [partner.id])
        let link = try #require(model.plan?.links.first)
        let category = FinanceCategory.systemID(for: incoming ? "salary" : "gifts")
        if choice == .declined || choice == .reenabled {
            await model.setIncluded(false, link: link)
            model.setCategory(category, for: paired.incoming[0].id)
            if choice == .reenabled { await model.setIncluded(true, link: link) }
        }
        let target: ImportModel.Target = choice == .existing ? .existing(partner.accountID) : .new
        await model.setTarget(target)
        try #require(model.plan?.account.id != initial.account.id && model.phase == .preview)
        try #require(model.postingSelection.isEmpty && model.plan?.newTransactions.allSatisfy { !$0.categoryLocked } == true)
        if choice == .edited {
            var changed = partner
            changed.merchantRaw = "Перевод P2P исправлен"
            try await transactions.save([changed])
        } else if choice == .competitor || choice == .unrelated {
            let third = Account(name: "Банк В", kind: .card, currency: .byn)
            try await accounts.save(third)
            var extra = FinanceTransaction(accountID: third.id, bookedAt: Self.day, amount: partner.amount,
                                           merchantRaw: "Перевод P2P", source: .manual)
            if choice == .unrelated { extra.amount.minorUnits += 1 }
            try await transactions.save([extra])
        }
        let before = try await transactions.transactions(TransactionQuery())
        await model.setTarget(.existing(initial.account.id))
        if choice == .edited || choice == .competitor {
            #expect(model.phase == .failed(ImportModel.message(for: ImportCommitError.stalePreview)))
            #expect(model.plan == nil && !model.canConfirm)
            #expect(try await transactions.transactions(TransactionQuery()) == before)
            return
        }
        try #require(model.phase == .preview, "После возврата на счёт: \(model.phase)")
        let plan = try #require(model.plan)
        #expect(plan.batchID == initial.batchID && plan.account.id == initial.account.id)
        #expect(plan.newTransactions.map(\.id) == initial.newTransactions.map(\.id))
        #expect(model.postingSelection.isEmpty && plan.transferLinks.isEmpty)
        #expect(plan.links.map(\.id) == (choice == .declined ? [link.id] : []) && plan.links.allSatisfy(\.isExcluded))
        #expect(!model.canConfirm && model.overlapBlocksImport)
        try await loadPostingMatches(in: model)
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.count == before.count + 2 && Set(before).isSubset(of: saved))
        let row = try #require(saved.first { $0.id == paired.incoming[0].id })
        #expect(row.transferPairID == nil)
        #expect(row.categoryLocked == (choice == .declined || choice == .reenabled))
        if row.categoryLocked { #expect(row.categoryID == category) }
    }
}
