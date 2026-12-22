import Categorization
import Domain
@testable import FeatureImport
import Foundation
import Persistence
import StatementImport
import Testing

extension ImportModelTests {
    private static let operationDay = Date(timeIntervalSince1970: 1_800_000_000)
    private static let fullPeriod = DateInterval(start: operationDay.addingTimeInterval(-86_400), duration: 45 * 86_400)
    private static let lunaHold = ParsedRow(
        bookedAt: operationDay, amount: Money(minorUnits: -3_510, currency: .byn),
        originalAmount: Money(minorUnits: -1_000, currency: .eur), description: "LUNA", mcc: 5812, isPending: true
    )
    private static let lunaPosting = ParsedRow(
        bookedAt: operationDay.addingTimeInterval(86_400), amount: Money(minorUnits: -3_498, currency: .byn),
        originalAmount: Money(minorUnits: -1_000, currency: .eur), description: "LUNA", mcc: 5812
    )

    /// Для повтора сохраняем имя и содержимое файла. После чтения останавливаем
    /// наблюдение, чтобы проверка актуальности при записи работала самостоятельно.
    private func holdPreview(
        _ rows: [ParsedRow], history: Bool = false, overlapping: Bool = false, fileName: String? = nil
    ) async throws -> ImportModel {
        let bank = BankInfo(id: "test.bank", name: "Тестбанк", country: "BY", hasOverlappingFormats: overlapping)
        let parser = FakeParser(bank: bank, rows: rows, period: Self.fullPeriod)
        let model = makeModel(parser, categorizer: RuleBasedTransactionCategorizer(
            repository: GRDBCategoryRuleRepository(database: database), builtIn: []
        ))
        let accountsTask = Task { await model.observeAccounts() }
        let batchesTask = Task { await model.observeBatches() }
        defer {
            accountsTask.cancel()
            batchesTask.cancel()
        }
        if !history {
            try await waitUntil { model.accounts.count == 1 && !model.batches.isEmpty }
        }
        let name = fileName ?? (history ? "История" : "Проведения")
        await model.open(try file(name + ".csv", name))
        try #require(model.phase == .preview)
        if history {
            try await waitUntil { !model.overlapBlocksImport }
        } else {
            let account = try #require(model.accounts.first)
            try #require(model.target == .existing(account.id))
        }
        return model
    }

    private func importHistory(_ rows: [ParsedRow], overlapping: Bool = false) async throws -> [FinanceTransaction] {
        let model = try await holdPreview(rows, history: true, overlapping: overlapping)
        await model.confirm()
        try #require(model.phase == .done(imported: rows.count))
        return try await transactions.transactions(TransactionQuery()).sorted { $0.bookedAt < $1.bookedAt }
    }

    private func personalHold(also rows: [ParsedRow] = [], overlapping: Bool = false) async throws -> FinanceTransaction {
        let history = try await importHistory([Self.lunaHold] + rows, overlapping: overlapping)
        var hold = try #require(history.first { $0.isPending && $0.merchantRaw == "LUNA" })
        hold.note = "Бронь на двоих"
        hold.categoryID = FinanceCategory.systemID(for: "gifts")
        hold.categoryLocked = true
        try await transactions.save([hold])
        return try #require(try await transactions.transactions(TransactionQuery()).first { $0.id == hold.id })
    }

    /// Отвечаем только за одну из двух строк. Вторую нельзя проводить без ответа.
    private func saveSeparate(
        _ rows: [ParsedRow], at position: Int, hold: FinanceTransaction, overlapping: Bool = false
    ) async throws -> ImportModel {
        let model = try await holdPreview(rows, overlapping: overlapping)
        let review = try #require(model.plan?.holdReview)
        try #require(review.rows.map(\.position) == [1, 2])
        try #require(review.rows.allSatisfy { $0.candidates == [hold] })
        let row = try #require(review.rows.first { $0.position == position })
        await model.chooseHold(row.id, decision: .separate, reviewID: review.id)
        try #require(model.plan?.newTransactions.map(\.id) == [row.id])
        try #require(model.plan?.supersededHolds.isEmpty == true)
        return model
    }

    private func checkDeferred(
        _ model: ImportModel, hold: FinanceTransaction, position: Int, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let plan = try #require(model.plan)
        try #require(plan.duplicates == 1)
        #expect(plan.supersededHolds.isEmpty, "Холд снят без ответа", sourceLocation: sourceLocation)
        #expect(plan.newTransactions.isEmpty, "Отложенное проведение попало в запись", sourceLocation: sourceLocation)
        #expect(plan.holdReview?.rows.map(\.position) == [position], sourceLocation: sourceLocation)
        #expect(plan.holdReview?.rows.first?.candidates == [hold], sourceLocation: sourceLocation)
        #expect(!model.canConfirm, sourceLocation: sourceLocation)
    }

    @Test("Другой MCC у отдельной покупки не переносит заметку и категорию на отложенное проведение")
    func manualHoldDifferentMCC() async throws {
        let hold = try await personalHold()
        var other = Self.lunaPosting
        other.bookedAt.addTimeInterval(86_400)
        other.amount = Money(minorUnits: -3_488, currency: .byn)
        other.mcc = 5411
        let rows = [Self.lunaPosting, other]
        let first = try await saveSeparate(rows, at: 2, hold: hold)
        await first.confirm()
        try #require(first.phase == .done(imported: 1))

        let repeatModel = try await holdPreview(rows)
        try checkDeferred(repeatModel, hold: hold, position: 1)
        let leaked = repeatModel.plan?.newTransactions.filter { $0.note == hold.note || $0.categoryLocked }
        #expect(leaked?.isEmpty == true)
    }

    @Test("Повтор MOBILE BANK не снимает оставшийся холд после ручного выбора первого",
          arguments: [false, true], [0, 1])
    func manualHoldMobileBank(atPage: Bool, selected: Int) async throws {
        var first = Self.lunaHold
        first.description = "MOBILE BANK BLR, MINSK"
        var second = first
        second.bookedAt.addTimeInterval(86_400)
        let history = try await importHistory([first, second])
        try #require(history.count == 2 && history.allSatisfy(\.isPending))
        var posted = second
        posted.isPending = false
        posted.bookedAt.addTimeInterval(86_400)
        var rows: [ParsedRow] = []
        if atPage {
            rows.append(pageCredit())
            posted.previousPageDescription = "STAR " + posted.description
            posted.previousPageBreaks = [2]
        } else {
            posted.description = "MOBILEBANKBLR, MINSK"
        }
        rows.append(posted)
        let model = try await holdPreview(rows)
        let review = try #require(model.plan?.holdReview)
        let row = try #require(review.rows.first)
        try #require(row.candidates == history)
        await model.chooseHold(row.id, decision: .same(history[selected].id), reviewID: review.id)
        try #require(model.plan?.supersededHolds == [history[selected].id])
        await model.confirm()
        try #require(model.phase == .done(imported: rows.count))

        let repeated = try await holdPreview(rows)
        let plan = try #require(repeated.plan)
        try #require(plan.duplicates == rows.count && plan.newTransactions.isEmpty)
        #expect(plan.cancelledHolds.map(\.id).isEmpty)
        #expect(!repeated.canConfirm)
        await repeated.confirm()
        let live = try await transactions.transactions(TransactionQuery())
        #expect(live.filter(\.isPending).map(\.id) == [history[1 - selected].id])
        #expect(live.map(\.amount.minorUnits).reduce(0, +) == (atPage ? -6_720 : -7_020))
    }

    private func saveOnePosting() async throws -> (hold: FinanceTransaction, saved: FinanceTransaction) {
        let hold = try await personalHold()
        let rows = [Self.lunaPosting, Self.lunaPosting]
        let model = try await saveSeparate(rows, at: 1, hold: hold)
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let live = try await transactions.transactions(TransactionQuery())
        let saved = try #require(live.first { !$0.isPending })
        try #require(live.count == 2 && live.contains(hold))
        return (hold, saved)
    }

    @Test("Правка даты или мягкое удаление отдельной покупки не решает судьбу её соседа",
          arguments: [false, true])
    func manualHoldEditedPosting(deleted: Bool) async throws {
        let (hold, saved) = try await saveOnePosting()
        if deleted {
            try await transactions.delete(saved.id)
        } else {
            var moved = saved
            moved.bookedAt = Self.operationDay.addingTimeInterval(15 * 86_400)
            try await transactions.save([moved])
        }
        let keys = try await transactions.importFingerprints(accountID: hold.accountID)
        let key = try #require(saved.fingerprint)
        try #require(keys.exact.contains(key))
        let repeated = try await holdPreview([Self.lunaPosting, Self.lunaPosting])
        try checkDeferred(repeated, hold: hold, position: 2)
    }

    @Test("После возврата даты старое превью не может провести отложенную покупку без ответа")
    func manualHoldRestoredDate() async throws {
        let (hold, saved) = try await saveOnePosting()
        var moved = saved
        moved.bookedAt = Self.operationDay.addingTimeInterval(15 * 86_400)
        try await transactions.save([moved])
        let rows = [Self.lunaPosting, Self.lunaPosting]
        let opened = try await holdPreview(rows)
        let plan = try #require(opened.plan)
        try #require(plan.duplicates == 1)

        try await transactions.save([saved])
        let fresh = try await holdPreview(rows)
        let current = try #require(fresh.plan)
        try #require(current.holdReview?.rows.map(\.position) == [2])
        try #require(current.snapshot.earliest == plan.snapshot.earliest)
        try #require(current.snapshot.fingerprints == plan.snapshot.fingerprints)
        // Если при открытии уже требовался ответ, подтверждение должно быть
        // недоступно. Иначе старая автоматическая замена не должна пройти в GRDB.
        await opened.confirm()
        #expect(opened.phase != .done(imported: 1))
        let live = try await transactions.transactions(TransactionQuery())
        #expect(live.contains(hold))
        #expect(Set(live.map(\.id)) == [hold.id, saved.id])
    }

    /// Сравнение вызывается экраном заново при изменении набора входящих строк.
    private func comparePostings(_ model: ImportModel) async throws -> PostingMatches {
        try #require(model.postingQuery != nil)
        let watch = Task { await model.observePostingMatches() }
        defer { watch.cancel() }
        try await waitUntil { model.postingMatches != nil || model.phase != .preview }
        return try #require(model.postingMatches)
    }

    @Test("Подтверждённое другое описание платежа оставляет вторую строку для сверки")
    func manualHoldConfirmedPosting() async throws {
        var posted = Self.lunaPosting
        posted.postedAt = posted.bookedAt
        var old = posted
        old.description = "OLD"
        let hold = try await personalHold(also: [old], overlapping: true)
        let rows = [posted, posted]
        let model = try await saveSeparate(rows, at: 1, hold: hold, overlapping: true)
        let matches = try await comparePostings(model)
        let pair = try #require(matches.groups.first)
        try #require(pair.isSinglePair && pair.saved.first?.merchantRaw == "OLD")
        let incoming = pair.incoming[0]
        let original = pair.saved[0]
        await model.setPosting(incoming.id, matching: original.id, reviewID: matches.id)
        try #require(model.plan?.onlyPostingDecisions == true)
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 0))
        let keys = try await transactions.importFingerprints(accountID: hold.accountID)
        let key = try #require(incoming.fingerprint)
        try #require(!keys.exact.contains(key) && keys.confirmed[key]?.transactionID == original.id)

        let repeated = try await holdPreview(rows, overlapping: true)
        try #require(repeated.plan?.snapshot.usedPostingIDs == [original.id])
        try checkDeferred(repeated, hold: hold, position: 2)
    }

    @Test("До и после записи NOVA STAR доступны отдельные решения для LU NA и VE GA")
    func manualHoldIndependentPageRow() async throws {
        var vega = Self.lunaHold
        vega.description = "VEGA"
        vega.bookedAt.addTimeInterval(120)
        let history = try await importHistory([Self.lunaHold, vega])
        let luna = try #require(history.first { $0.merchantRaw == "LUNA" })
        let independent = try #require(history.first { $0.merchantRaw == "VEGA" })
        var credit = ParsedRow(bookedAt: Self.operationDay.addingTimeInterval(60),
                               amount: Money(minorUnits: 300, currency: .byn), description: "NOVA STAR")
        credit.previousPageDescription = "NOVA"
        credit.previousPageBreaks = [2]
        var disputed = Self.lunaPosting
        disputed.description = "LU NA"
        disputed.previousPageDescription = "STAR LU NA"
        disputed.previousPageBreaks = [2]
        var posted = Self.lunaPosting
        posted.description = "VE GA"
        posted.bookedAt.addTimeInterval(120)
        let rows = [credit, disputed, posted]

        // Кандидата даёт текущее описание LU NA. Прежнее STAR LU NA
        // не разрешает ни списание без ответа, ни подмену соседней строки.
        func checkLuna(_ review: HoldReview?, sourceLocation: SourceLocation = #_sourceLocation) {
            guard let review, let row = review.rows.first(where: { $0.position == 2 }) else {
                Issue.record("Нет выбора для LU NA на стыке страниц", sourceLocation: sourceLocation)
                return
            }
            #expect(row.posted.merchantRaw == "LU NA", sourceLocation: sourceLocation)
            #expect(row.candidates == [luna], sourceLocation: sourceLocation)
            #expect(review.choices[row.id] == nil, sourceLocation: sourceLocation)
            #expect(review.canUse(hold: luna.id, for: row.id), sourceLocation: sourceLocation)
        }

        let first = try await holdPreview(rows)
        try #require(first.plan?.newTransactions.map(\.merchantRaw) == ["NOVA STAR"])
        #expect(first.plan?.supersededHolds.isEmpty == true)
        checkLuna(first.plan?.holdReview)
        #expect(first.plan?.holdReview?.rows.first { $0.position == 3 }?.candidates == [independent])
        await first.confirm()
        try #require(first.phase == .done(imported: 1))

        let next = try await holdPreview(rows)
        try #require(next.plan?.duplicates == 1 && next.plan?.newTransactions.isEmpty == true)
        #expect(next.plan?.supersededHolds.isEmpty == true)
        checkLuna(next.plan?.holdReview)
        let review = try #require(next.plan?.holdReview)
        let row = try #require(review.rows.first { $0.position == 3 })
        try #require(row.posted.merchantRaw == "VE GA" && row.candidates == [independent])
        await next.chooseHold(row.id, decision: .same(independent.id), reviewID: review.id)
        checkLuna(next.plan?.holdReview)
        #expect(next.plan?.supersededHolds == [independent.id])
        #expect(next.plan?.newTransactions.map(\.id) == [row.id])
        await next.confirm()
        try #require(next.phase == .done(imported: 1))
        let live = try await transactions.transactions(TransactionQuery())
        #expect(live.contains(luna))
        #expect(live.map(\.merchantRaw).sorted() == ["LUNA", "NOVA STAR", "VE GA"])
    }

    @Test("Первая поездка METRO из общей партии не мешает отменить просроченный холд второй",
          arguments: ["initial", "delete", "edit"])
    func manualHoldMetroExpiry(change: String) async throws {
        let ride = ParsedRow(bookedAt: Self.operationDay.addingTimeInterval(2 * 3_600),
                             amount: Money(minorUnits: -90, currency: .byn), description: "METRO", mcc: 4111)
        var pending = ride
        pending.bookedAt.addTimeInterval(3_600)
        pending.isPending = true
        let history = try await importHistory([ride, pending])
        let hold = try #require(history.first { $0.isPending })
        let saved = try #require(history.first { !$0.isPending })
        try #require(hold.importBatchID != nil && hold.importBatchID == saved.importBatchID)
        if change == "delete" {
            try await transactions.delete(saved.id)
        } else if change == "edit" {
            var moved = saved
            moved.bookedAt.addTimeInterval(80 * 86_400)
            try await transactions.save([moved])
        }
        let model = try await holdPreview([ride])
        let plan = try #require(model.plan)
        try #require(plan.duplicates == 1 && plan.newTransactions.isEmpty)
        #expect(plan.holdReview == nil)
        #expect(plan.cancelledHolds.map(\.id) == [hold.id])
        await model.confirm()
        #expect(model.phase == .done(imported: 0))
        var balances = accounts.observeBalances().makeAsyncIterator()
        let amount = try await balances.next()?[hold.accountID]?.minorUnits ?? 0
        #expect(amount == (change == "delete" ? 0 : -90))
        let remaining = try await transactions.transactions(TransactionQuery())
        #expect(remaining.map(\.id) == (change == "delete" ? [] : [saved.id]))
    }

    @Test("Выбор отдельной LU NA сохраняет подтверждённую пару NOVA и OLD в превью и при записи")
    func manualHoldIndependentPosting() async throws {
        let old = ParsedRow(bookedAt: Self.operationDay, postedAt: Self.operationDay,
                            amount: Money(minorUnits: -500, currency: .byn), description: "OLD")
        let history = try await importHistory([Self.lunaHold, old], overlapping: true)
        let hold = try #require(history.first { $0.isPending })
        let original = try #require(history.first { !$0.isPending })
        var nova = old
        nova.description = "NOVA"
        var posted = Self.lunaPosting
        posted.description = "LU NA"
        posted.postedAt = posted.bookedAt
        let model = try await holdPreview([nova, posted], overlapping: true)
        let matches = try await comparePostings(model)
        let pair = try #require(matches.groups.first)
        try #require(pair.isSinglePair && pair.saved == [original])
        let incoming = pair.incoming[0]
        try #require(model.plan?.postingCandidates.map(\.id) == [incoming.id])
        await model.setPosting(incoming.id, matching: original.id, reviewID: matches.id)
        let selection = [incoming.id: original.id]
        try #require(model.postingSelection == selection)
        let review = try #require(model.plan?.holdReview)
        let row = try #require(review.rows.first)
        try #require(row.posted.merchantRaw == "LU NA" && row.candidates == [hold])
        await model.chooseHold(row.id, decision: .separate, reviewID: review.id)

        try #require(model.phase == .preview, "Независимый ответ не должен закрывать превью")
        #expect(model.postingSelection == selection)
        #expect(model.plan?.holdReview?.choices == [row.id: .separate])
        #expect(model.plan?.postingCandidates.map(\.id) == [incoming.id, row.id])
        #expect(model.plan?.excludedPostings.map(\.id) == [incoming.id])
        #expect(model.plan?.newTransactions.map(\.id) == [row.id])
        let preview = try #require(model.plan?.holdReview)
        await model.chooseHold(row.id, decision: nil, reviewID: preview.id)
        try #require(model.phase == .preview && model.postingSelection == selection)
        #expect(model.plan?.postingCandidates.map(\.id) == [incoming.id])
        let again = try #require(model.plan?.holdReview)
        await model.chooseHold(row.id, decision: .separate, reviewID: again.id)
        try #require(model.phase == .preview && model.postingSelection == selection)
        _ = try await comparePostings(model)
        model.overlapAccepted = true
        await model.confirm()
        try #require(model.phase == .done(imported: 1))
        let keys = try await transactions.importFingerprints(accountID: hold.accountID)
        let key = try #require(incoming.fingerprint)
        #expect(keys.confirmed[key]?.transactionID == original.id)
        let live = try await transactions.transactions(TransactionQuery())
        #expect(Set(live.map(\.id)) == [original.id, hold.id, row.id])
    }

    private func pageCredit() -> ParsedRow {
        var credit = ParsedRow(bookedAt: Self.operationDay.addingTimeInterval(60),
                               amount: Money(minorUnits: 300, currency: .byn), description: "NOVA STAR")
        credit.previousPageDescription = "NOVA"
        credit.previousPageBreaks = [2]
        return credit
    }

    private func disputedLuna() -> ParsedRow {
        var row = Self.lunaPosting
        row.description = "LU NA"
        row.previousPageDescription = "STAR LU NA"
        row.previousPageBreaks = [2]
        return row
    }

    /// Отпечаток различает эти покупки только порядковым номером.
    /// Холду соответствует исходная сумма в евро в обоих порядках строк.
    @Test("Спор на границе листов не скрывает одновременную покупку в другой валюте",
          arguments: [false, true], ["same", "separate", "later"])
    func manualHoldOtherCurrency(reverse: Bool, answer: String) async throws {
        let hold = try await personalHold()
        var other = Self.lunaPosting
        other.originalAmount = Money(minorUnits: -1_000, currency: .usd)
        let rows = reverse ? [other, pageCredit(), disputedLuna()] : [pageCredit(), disputedLuna(), other]
        let model = try await holdPreview(rows)
        let review = try #require(model.plan?.holdReview)
        try #require(review.rows.count == 1)
        let row = try #require(review.rows.first)
        #expect(row.position == (reverse ? 3 : 2) && row.candidates == [hold])
        if answer != "later" {
            await model.chooseHold(row.id, decision: answer == "same" ? .same(hold.id) : .separate, reviewID: review.id)
        }
        let plan = try #require(model.plan)
        #expect(plan.newTransactions.count == (answer == "later" ? 2 : 3))
        #expect(plan.newTransactions.contains { $0.originalAmount == other.originalAmount && $0.note.isEmpty })
        await model.confirm()
        let live = try await transactions.transactions(TransactionQuery())
        let balance = live.reduce(Int64(0)) { $0 + $1.amount.minorUnits }
        let expected: Int64 = answer == "same" ? -6_696 : (answer == "separate" ? -10_206 : -6_708)
        #expect(balance == expected)
        let repeated = try await holdPreview(rows)
        let again = try #require(repeated.plan)
        #expect(again.duplicates == (answer == "later" ? 2 : 3))
        #expect(!again.hasChanges && !repeated.canConfirm)
        #expect(again.holdReview?.rows.map(\.id) ?? [] == (answer == "later" ? [row.id] : []))
    }

    @Test("Отмена давней поездки не зависит от того, записан ли ответ по другому продавцу",
          arguments: [false, true])
    func manualHoldMetroAtPage(choose: Bool) async throws {
        let ride = ParsedRow(bookedAt: Self.operationDay.addingTimeInterval(2 * 3_600),
                             amount: Money(minorUnits: -90, currency: .byn), description: "METRO", mcc: 4111)
        var pending = ride
        pending.bookedAt.addTimeInterval(3_600)
        pending.isPending = true
        let first = try await importHistory([ride, pending])
        let metro = try #require(first.first { $0.isPending })
        let second = try await holdPreview([ride, pending, Self.lunaHold], fileName: "Ещё бронь")
        await second.confirm()
        try #require(second.phase == .done(imported: 1))
        let rows = [ride, pageCredit(), disputedLuna()]
        let model = try await holdPreview(rows)
        let review = try #require(model.plan?.holdReview)
        let row = try #require(review.rows.first)
        let hold = try #require(row.candidates.first)
        try #require(hold.merchantRaw == "LUNA" && hold.importBatchID != metro.importBatchID)
        if choose {
            await model.chooseHold(row.id, decision: .same(hold.id), reviewID: review.id)
        }
        #expect(model.plan?.cancelledHolds.map(\.id) == [metro.id])
        await model.confirm()
        let live = try await transactions.transactions(TransactionQuery())
        #expect(live.reduce(Int64(0)) { $0 + $1.amount.minorUnits } == (choose ? -3_288 : -3_300))
        let repeated = try await holdPreview(rows)
        #expect(repeated.plan?.hasChanges == false)
        #expect(repeated.plan?.cancelledHolds.isEmpty == true)
        #expect(repeated.plan?.holdReview?.rows.count ?? 0 == (choose ? 0 : 1))
    }

    @Test("Ответ по LUNA не переводит отложенную покупку VEGA на автоматическое проведение",
          arguments: [false, true], [false, true])
    func manualHoldStableReview(separate: Bool, differentSpelling: Bool) async throws {
        let luna = try await personalHold()
        var vega = Self.lunaHold
        vega.description = "VEGA"
        vega.amount = Money(minorUnits: -3_520, currency: .byn)
        vega.bookedAt.addTimeInterval(86_400)
        let second = try await holdPreview([Self.lunaHold, vega], fileName: "Две брони")
        await second.confirm()
        try #require(second.phase == .done(imported: 1))
        var hold = try #require(try await transactions.transactions(TransactionQuery()).first { $0.id != luna.id })
        hold.note = "Другой заказ"
        hold.categoryLocked = true
        hold.categoryID = FinanceCategory.systemID(for: "travel")
        try await transactions.save([hold])
        var posted = Self.lunaPosting
        posted.description = differentSpelling ? "VE GA" : "VEGA"
        posted.amount = Money(minorUnits: -3_488, currency: .byn)
        posted.bookedAt.addTimeInterval(86_400)
        let rows = [pageCredit(), disputedLuna(), posted]
        let model = try await holdPreview(rows)
        let review = try #require(model.plan?.holdReview)
        let row = try #require(review.rows.first { $0.position == 2 })
        let deferred = review.rows.first { $0.position == 3 }
        #expect((deferred != nil) == differentSpelling)
        await model.chooseHold(row.id, decision: separate ? .separate : .same(luna.id), reviewID: review.id)
        await model.confirm()
        let live = try await transactions.transactions(TransactionQuery())
        #expect(live.filter { $0.note == hold.note }.count == 1)
        #expect(live.first { $0.note == hold.note }?.isPending == (deferred != nil))
        let repeated = try await holdPreview(rows)
        let again = try #require(repeated.plan)
        #expect(!again.hasChanges && !repeated.canConfirm)
        #expect(again.supersededHolds.isEmpty)
        #expect(again.holdReview?.rows.map(\.id) ?? [] == [deferred?.id].compactMap { $0 })
    }

    /// Вторая загрузка приносит снимок той же выписки. Все решения,
    /// принятые по другим покупкам, уже находятся в истории.
    private func repeatAfterSeparate(
        _ rows: [ParsedRow], separate: Int, postponed: Int, nextFileName: String? = nil,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let model = try await holdPreview(rows)
        let first = try #require(model.plan?.holdReview, sourceLocation: sourceLocation)
        let paid = try #require(first.rows.first { $0.position == separate }, sourceLocation: sourceLocation)
        let pending = try #require(first.rows.first { $0.position == postponed }, sourceLocation: sourceLocation)
        await model.chooseHold(paid.id, decision: .separate, reviewID: first.id)
        try #require(model.canConfirm && model.plan?.newTransactions.count == rows.count - 1, sourceLocation: sourceLocation)
        try #require(model.plan?.supersededHolds.isEmpty == true, sourceLocation: sourceLocation)
        await model.confirm()
        try #require(model.phase == .done(imported: rows.count - 1), sourceLocation: sourceLocation)
        let before = try await transactions.transactions(TransactionQuery())
        let next = try await holdPreview(rows, fileName: nextFileName)
        let plan = try #require(next.plan, sourceLocation: sourceLocation)
        #expect(plan.duplicates == rows.count - 1, sourceLocation: sourceLocation)
        #expect(!next.canConfirm && !plan.hasChanges, sourceLocation: sourceLocation)
        #expect(plan.supersededHolds.isEmpty && plan.newTransactions.isEmpty, sourceLocation: sourceLocation)
        let review = try #require(plan.holdReview, sourceLocation: sourceLocation)
        #expect(review.rows.map(\.position) == [postponed], sourceLocation: sourceLocation)
        let left = try #require(review.rows.first, sourceLocation: sourceLocation)
        #expect(left.candidates == pending.candidates, sourceLocation: sourceLocation)
        let chosen = try #require(pending.candidates.first)
        await next.confirm()
        let untouched = try await transactions.transactions(TransactionQuery())
        #expect(Set(untouched) == Set(before), sourceLocation: sourceLocation)
        await next.chooseHold(left.id, decision: .same(chosen.id), reviewID: review.id)
        try #require(next.canConfirm && next.plan?.supersededHolds == [chosen.id], sourceLocation: sourceLocation)
        await next.confirm()
        try #require(next.phase == .done(imported: 1), sourceLocation: sourceLocation)
        let final = try await holdPreview(rows)
        #expect(final.plan?.duplicates == rows.count && !final.canConfirm, sourceLocation: sourceLocation)
    }

    @Test("Повтор не переопределяет покупку, у которой по разные стороны переноса есть два холда")
    func manualHoldBothNamesAfterSeparate() async throws {
        _ = try await personalHold()
        var second = Self.lunaHold
        second.description = "STAR LU NA"
        second.bookedAt.addTimeInterval(86_400)
        second.amount = Money(minorUnits: -3_520, currency: .byn)
        let history = try await holdPreview([Self.lunaHold, second], fileName: "Ещё бронь")
        await history.confirm()
        try #require(history.phase == .done(imported: 1))
        var single = Self.lunaPosting
        single.description = "STAR LUNA"
        single.amount = Money(minorUnits: -3_488, currency: .byn)
        var disputed = disputedLuna()
        disputed.bookedAt.addTimeInterval(86_400)
        try await repeatAfterSeparate([single, pageCredit(), disputed], separate: 1, postponed: 3)
    }

    @Test("Ответ и соседняя строка той же выписки не подтверждают старое положение разрыва",
          arguments: [false, true], [false, true])
    func manualHoldPageAfterFirstChoice(foreign: Bool, first: Bool) async throws {
        var pending = Self.lunaHold
        pending.description = "STAR LUNA"
        var single = Self.lunaPosting
        single.description = pending.description
        var disputed = disputedLuna()
        disputed.description = "LUNA"
        disputed.previousPageDescription = pending.description
        disputed.bookedAt.addTimeInterval(86_400)
        if foreign {
            single.amount = Money(minorUnits: -3_488, currency: .byn)
        } else {
            pending.amount = disputed.amount
            pending.originalAmount = nil
            single.originalAmount = nil
            disputed.originalAmount = nil
        }
        _ = try await importHistory([pending])
        let rows = first ? [single, pageCredit(), disputed] : [pageCredit(), disputed, single]
        try await repeatAfterSeparate(
            rows, separate: first ? 1 : 3, postponed: first ? 3 : 2,
            nextFileName: first ? nil : "Выгрузка за тот же период"
        )
    }

    @Test("Прежний текст на стыке совпал с отпечатком отдельной покупки из этой же партии",
          arguments: [false, true])
    func manualHoldSeparateMatchesPrior(newFile: Bool) async throws {
        _ = try await personalHold()
        var second = Self.lunaHold
        second.description = "STAR LUNA"
        second.bookedAt = Self.lunaPosting.bookedAt
        second.amount = Money(minorUnits: -3_520, currency: .byn)
        let history = try await holdPreview([Self.lunaHold, second], fileName: "Ещё бронь")
        await history.confirm()
        try #require(history.phase == .done(imported: 1))
        var single = Self.lunaPosting
        single.description = "STAR LU NA"
        var disputed = disputedLuna()
        disputed.description = "LUNA"
        disputed.previousPageDescription = second.description
        try await repeatAfterSeparate(
            [pageCredit(), disputed, single], separate: 3, postponed: 2,
            nextFileName: newFile ? "Новый файл" : nil
        )
    }

    @Test("Новое решение по первой из двух равных покупок не лишает вторую выбора",
          arguments: [false, true], [false, true])
    func manualHoldSameSecondAtBoundary(separateFirst: Bool, reverseNames: Bool) async throws {
        _ = try await personalHold()
        var first = disputedLuna()
        var last = Self.lunaPosting
        if !reverseNames {
            first.description = "LUNA"
            first.previousPageDescription = "STAR LUNA"
            last.description = "LU NA"
        }
        try await repeatAfterSeparate(
            [pageCredit(), first, last], separate: separateFirst ? 2 : 3, postponed: separateFirst ? 3 : 2
        )
    }

    @Test("Точный отпечаток канала не переносит личную заметку после ответа соседу на стыке")
    func manualHoldExactChannelWithNeighbor() async throws {
        var pending = Self.lunaHold
        pending.description = "MOBILE BANK BLR, MINSK"
        let first = try await importHistory([pending])
        var hold = try #require(first.first)
        hold.note = "Другой получатель"
        hold.categoryLocked = true
        hold.categoryID = FinanceCategory.systemID(for: "gifts")
        try await transactions.save([hold])
        var direct = pending
        direct.isPending = false
        var disputed = disputedLuna()
        disputed.description = pending.description
        disputed.previousPageDescription = "STAR " + pending.description
        disputed.bookedAt.addTimeInterval(86_400)
        try await repeatAfterSeparate([direct, pageCredit(), disputed], separate: 3, postponed: 1)
    }

    @Test("В полной выписке спор о двух холдах на стыке не скрывает независимую строку",
          arguments: [0, 1])
    func manualHoldTwoAtPage(selected: Int) async throws {
        var second = Self.lunaHold
        second.amount = Money(minorUnits: -3_520, currency: .byn)
        second.bookedAt.addTimeInterval(86_400)
        let history = try await importHistory([Self.lunaHold, second])
        var posted = Self.lunaPosting
        posted.bookedAt.addTimeInterval(86_400)
        posted.previousPageDescription = "STAR " + posted.description
        posted.previousPageBreaks = [2]
        let rows = [pageCredit(), posted]
        let model = try await holdPreview(rows)
        #expect(model.plan?.newTransactions.map(\.merchantRaw) == ["NOVA STAR"])
        let review = try #require(model.plan?.holdReview)
        let row = try #require(review.rows.first)
        try #require(row.position == 2 && row.candidates == history)
        await model.chooseHold(row.id, decision: .same(history[selected].id), reviewID: review.id)
        try #require(model.plan?.supersededHolds == [history[selected].id])
        await model.confirm()
        try #require(model.phase == .done(imported: 2))
        let repeated = try await holdPreview(rows)
        let plan = try #require(repeated.plan)
        #expect(plan.duplicates == 2 && !plan.hasChanges)
        let live = try await transactions.transactions(TransactionQuery())
        #expect(live.filter(\.isPending).map(\.id) == [history[1 - selected].id])
    }

    @Test("При новой выгрузке отложенное проведение сохраняется между партиями и после отмены другого холда",
          arguments: [false, true])
    func manualHoldMultipleBatches(cancelTrip: Bool) async throws {
        var pending = Self.lunaHold
        pending.description = "STAR LUNA"
        let metro = ParsedRow(bookedAt: Self.operationDay, amount: Money(minorUnits: -90, currency: .byn),
                              description: "METRO", mcc: 4111, isPending: true)
        let history = try await importHistory(cancelTrip ? [pending, metro] : [pending])
        var hold = try #require(history.first { $0.merchantRaw == pending.description })
        hold.note = "Другой заказ"
        hold.categoryLocked = true
        hold.categoryID = FinanceCategory.systemID(for: "gifts")
        try await transactions.save([hold])

        var single = Self.lunaPosting
        single.description = pending.description
        single.amount = Money(minorUnits: -3_488, currency: .byn)
        var disputed = disputedLuna()
        disputed.description = "LUNA"
        disputed.previousPageDescription = pending.description
        disputed.bookedAt.addTimeInterval(86_400)
        let rows = [single, pageCredit(), disputed]
        if !cancelTrip {
            let neighbor = try await holdPreview(rows)
            try #require(neighbor.plan?.newTransactions.map(\.merchantRaw) == ["NOVA STAR"])
            await neighbor.confirm()
            try #require(neighbor.phase == .done(imported: 1))
        }
        let first = try await holdPreview(rows)
        let review = try #require(first.plan?.holdReview)
        let own = try #require(review.rows.first { $0.position == 1 })
        await first.chooseHold(own.id, decision: .separate, reviewID: review.id)
        let cancelled = first.plan?.cancelledHolds.map(\.merchantRaw)
        #expect(cancelled == (cancelTrip ? ["METRO"] : []))
        await first.confirm()
        try #require(first.phase == .done(imported: cancelTrip ? 2 : 1))

        for file in ["Проведения", "Новый период"] {
            let model = try await holdPreview(rows, fileName: file)
            #expect(model.plan?.duplicates == 2)
            #expect(!model.canConfirm && model.plan?.supersededHolds.isEmpty == true)
            #expect(model.plan?.holdReview?.rows.map(\.position) == [3])
            #expect(model.plan?.holdReview?.rows.first?.candidates.map(\.id) == [hold.id])
        }
    }

    @Test("Код исходного холда не вытесняет строку проведения без MCC", arguments: [false, true])
    func manualHoldMissingMCCInPayment(identical: Bool) async throws {
        let hold = try await personalHold()
        var second = Self.lunaHold
        second.description = "STAR LU NA"
        second.bookedAt = Self.lunaPosting.bookedAt
        second.amount = Money(minorUnits: -3_520, currency: .byn)
        let history = try await holdPreview([Self.lunaHold, second], fileName: "Ещё бронь")
        await history.confirm()
        try #require(history.phase == .done(imported: 1))
        var other = try #require(try await transactions.transactions(TransactionQuery()).first { $0.id != hold.id })
        other.note = "Бронь на одного"
        try await transactions.save([other])
        var full = Self.lunaPosting
        full.bookedAt.addTimeInterval(86_400)
        var split = disputedLuna()
        split.bookedAt = full.bookedAt
        if identical { full.description = split.description }
        split.mcc = nil
        let rows = [pageCredit(), split, full]
        let preview = try await holdPreview(rows)
        let first = try #require(preview.plan?.holdReview)
        let chosen = try #require(first.rows.first { $0.position == 2 })
        try #require(first.canUse(hold: other.id, for: chosen.id))
        await preview.chooseHold(chosen.id, decision: .same(other.id), reviewID: first.id)
        try #require(preview.canConfirm)
        await preview.confirm()
        try #require(preview.phase == .done(imported: 2))

        let next = try await holdPreview(rows)
        let review = try #require(next.plan?.holdReview)
        let remaining = try #require(review.rows.first)
        #expect(remaining.position == 3 && remaining.posted.mcc == 5812)
        #expect(remaining.posted.merchantRaw == full.description)
        await next.chooseHold(remaining.id, decision: .same(hold.id), reviewID: review.id)
        await next.confirm()
        try #require(next.phase == .done(imported: 1))
        let live = try await transactions.transactions(TransactionQuery())
        let last = live.first { $0.note == hold.note }
        #expect(last?.merchantRaw == full.description && last?.mcc == 5812)
        #expect(live.first { $0.note == other.note }?.merchantRaw == split.description)
        let final = try await holdPreview(rows)
        #expect(final.plan?.duplicates == 3 && !final.canConfirm)
    }

    @Test("Перестановка покупок в ту же секунду не отдаёт отложенной строке чужой MCC или валюту",
          arguments: [false, true], [false, true])
    func manualHoldNewOrder(currency: Bool, page: Bool) async throws {
        let hold = try await personalHold()
        var wait = disputedLuna()
        if !page {
            wait.previousPageDescription = nil
            wait.previousPageBreaks = []
        }
        var separate = Self.lunaPosting
        if currency { separate.originalAmount = Money(minorUnits: -1_145, currency: .usd) }
        else { separate.mcc = 5411 }
        let first = try await holdPreview(page ? [pageCredit(), wait, separate] : [wait, separate])
        let review = try #require(first.plan?.holdReview)
        let last = page ? 3 : 2
        if let row = review.rows.first(where: { $0.position == last }) {
            await first.chooseHold(row.id, decision: .separate, reviewID: review.id)
        }
        try #require(first.canConfirm && first.plan?.supersededHolds.isEmpty == true)
        await first.confirm()
        try #require(first.phase == .done(imported: last - 1))

        wait.previousPageDescription = nil
        wait.previousPageBreaks = []
        for reverse in [true, false] {
            var rows = reverse ? [separate, wait] : [wait, separate]
            if page {
                var credit = pageCredit()
                credit.previousPageDescription = nil
                credit.previousPageBreaks = []
                rows.insert(credit, at: 0)
            }
            let model = try await holdPreview(rows, fileName: reverse ? "Другой порядок" : "Одним листом")
            let plan = try #require(model.plan)
            #expect(!model.canConfirm && plan.supersededHolds.isEmpty && plan.newTransactions.isEmpty)
            #expect(plan.duplicates == last - 1)
            let left = try #require(plan.holdReview?.rows.first)
            #expect(left.position == (reverse ? last : last - 1))
            #expect(left.posted.mcc == wait.mcc && left.posted.originalAmount == wait.originalAmount)
            #expect(left.posted.merchantRaw == wait.description && left.candidates == [hold])
        }
    }

    @Test("Повтор отдельного платежа на стыке листов сохраняет холд, с которым совпало прежнее описание",
          arguments: [false, true])
    func manualHoldPreviousDescription(withNeighbor: Bool) async throws {
        let hold = try await personalHold()
        var credit = ParsedRow(bookedAt: Self.operationDay.addingTimeInterval(60),
                               amount: Money(minorUnits: 300, currency: .byn), description: "NOVA LU")
        credit.previousPageDescription = "NOVA"
        credit.previousPageBreaks = [2]
        var disputed = Self.lunaPosting
        disputed.description = "NA"
        disputed.previousPageDescription = "LU NA"
        disputed.previousPageBreaks = [2]
        var rows = [credit, disputed]
        if withNeighbor {
            var other = Self.lunaPosting
            other.bookedAt.addTimeInterval(86_400)
            other.amount = Money(minorUnits: -3_488, currency: .byn)
            rows.append(other)
        }
        let first = try await holdPreview(rows)
        let review = try #require(first.plan?.holdReview)
        let entry = try #require(review.rows.first)
        try #require(entry.position == 2 && entry.candidates == [hold])
        await first.chooseHold(entry.id, decision: .separate, reviewID: review.id)
        await first.confirm()
        try #require(first.phase == .done(imported: 2))
        let repeated = try await holdPreview(rows)
        let plan = try #require(repeated.plan)
        #expect(plan.duplicates == 2 && plan.transactionsToSave.isEmpty)
        if withNeighbor {
            #expect(plan.holdReview?.rows.map(\.position) == [3])
            #expect(plan.holdReview?.rows.first?.candidates == [hold])
        }
        #expect(plan.supersededHolds.isEmpty)
        #expect(!repeated.canConfirm)
    }
}

/// Полная выписка БНБ с датами по Минску. Задаём результат разбора таблицы,
/// включая обе версии текста на стыке и отсутствие MCC у отдельной покупки.
private enum BNBReview {
    static func october(_ day: Int, hour: Int = 10) -> Date {
        DateComponents(calendar: Calendar(identifier: .gregorian), timeZone: ExchangeRateKey.minsk,
                       year: 2026, month: 10, day: day, hour: hour).date!
    }

    // С 01.10.2026 00:00:00 по 14.11.2026 23:59:59 включительно.
    static let period = DateInterval(start: october(1, hour: 0), duration: 45 * 86_400 - 1)
    static let eur = Money(minorUnits: -1_000, currency: .eur)
    static let usd = Money(minorUnits: -1_145, currency: .usd)

    static func hold(_ name: String = "LUNA", day: Int = 2, amount: Int64 = -3_510, mcc: Int = 5812) -> ParsedRow {
        ParsedRow(bookedAt: october(day), amount: Money(minorUnits: amount, currency: .byn),
                  originalAmount: eur, description: name, mcc: mcc, isPending: true)
    }

    static func posting(_ name: String, mcc: Int? = 5812, original: Money = eur) -> ParsedRow {
        ParsedRow(bookedAt: october(4), amount: Money(minorUnits: -3_498, currency: .byn),
                  originalAmount: original, description: name, mcc: mcc)
    }

    static let credit = ParsedRow(bookedAt: october(1), amount: Money(minorUnits: 300, currency: .byn),
                                  description: "NOVA STAR")

    static func atBoundary(_ first: ParsedRow, _ second: ParsedRow) -> [ParsedRow] {
        var credit = Self.credit
        credit.previousPageBreaks = [2]
        credit.previousPageDescription = "NOVA"
        var first = first
        first.previousPageBreaks = [2]
        first.previousPageDescription = "STAR " + first.description
        return [credit, first, second]
    }
}

extension ImportModelTests {
    private func bnbPreview(
        _ rows: [ParsedRow], fileName: String = "Проведения", initial: Bool = false
    ) async throws -> ImportModel {
        let bank = BankInfo(id: "by.bnb", name: "БНБ-Банк", country: "BY")
        let total = rows.reduce(Int64(10_000)) { $0 + $1.amount.minorUnits }
        let parser = FakeParser(
            id: "by.bnb.pdf", bank: bank, openingBalance: Money(minorUnits: 10_000, currency: .byn),
            closingBalance: Money(minorUnits: total, currency: .byn), rows: rows, period: BNBReview.period
        )
        let model = makeModel(parser, categorizer: RuleBasedTransactionCategorizer(
            repository: GRDBCategoryRuleRepository(database: database), builtIn: []
        ))
        let observing = Task { await model.observeAccounts() }
        defer { observing.cancel() }
        if !initial { try await waitUntil { model.accounts.count == 1 } }
        // Имя входит и в содержимое, поэтому другая выгрузка меняет хеш.
        await model.open(try file(fileName + ".csv", fileName))
        try #require(model.phase == .preview)
        if !initial {
            let account = try #require(model.accounts.first)
            try #require(model.target == .existing(account.id))
        }
        return model
    }

    /// Разные закреплённые категории и заметки позволяют обнаружить подмену,
    /// даже если две покупки совпали по времени, сумме и итоговому остатку.
    private func bnbHolds(_ rows: [ParsedRow]) async throws -> [FinanceTransaction] {
        let initial = try await bnbPreview(rows, fileName: "В обработке", initial: true)
        await initial.confirm()
        try #require(initial.phase == .done(imported: rows.count))
        var holds = try await transactions.transactions(TransactionQuery()).filter { $0.merchantRaw != "METRO" }
        for index in holds.indices {
            let luna = holds[index].merchantRaw == "LUNA"
            holds[index].note = luna ? "Бронь LUNA" : "Бронь STAR"
            holds[index].categoryID = FinanceCategory.systemID(for: luna ? "gifts" : "travel")
            holds[index].categoryLocked = true
        }
        try await transactions.save(holds)
        return try await transactions.transactions(TransactionQuery()).filter { $0.merchantRaw != "METRO" }
            .sorted { $0.bookedAt < $1.bookedAt }
    }

    private func bnbBalance(_ id: Account.ID) async throws -> Int64 {
        var balances = accounts.observeBalances().makeAsyncIterator()
        let current = try await balances.next()
        let balance = try #require(current?[id])
        try #require(balance.currency == .byn)
        return balance.minorUnits
    }

    @Test("БНБ 1. Отдельная STAR LUNA не подтверждает прежнее описание LUNA и не снимает оба холда",
          arguments: [false, true], [false, true])
    func manualHoldBNB1PartialChoice(newFile: Bool, cancelTrip: Bool) async throws {
        var pending = [BNBReview.hold(), BNBReview.hold("STAR LUNA", day: 3, amount: -3_520, mcc: 5411)]
        if cancelTrip {
            pending.append(ParsedRow(bookedAt: BNBReview.october(2, hour: 11),
                                     amount: Money(minorUnits: -90, currency: .byn),
                                     description: "METRO", mcc: 4111, isPending: true))
        }
        let holds = try await bnbHolds(pending)
        try #require(holds.count == 2)
        let rows = BNBReview.atBoundary(BNBReview.posting("LUNA", mcc: 5411), BNBReview.posting("STAR LUNA"))
        let first = try await bnbPreview(rows)
        let review = try #require(first.plan?.holdReview)
        try #require(review.rows.map(\.position) == [2, 3])
        let deferred = review.rows[0]
        let separate = review.rows[1]
        await first.chooseHold(separate.id, decision: .separate, reviewID: review.id)
        try #require(first.plan?.newTransactions.map(\.merchantRaw) == ["NOVA STAR", "STAR LUNA"])
        try #require(first.plan?.cancelledHolds.map(\.merchantRaw) == (cancelTrip ? ["METRO"] : []))
        await first.confirm()
        try #require(first.phase == .done(imported: 2))
        let before = try await transactions.transactions(TransactionQuery())
        let saved = try #require(before.first { $0.id == separate.id })
        try #require(saved.mcc == 5812 && saved.note.isEmpty && saved.categoryID == nil && !saved.categoryLocked)
        try #require(before.count == 4 && Set(holds).isSubset(of: Set(before)))
        let account = holds[0].accountID
        let balance = try await bnbBalance(account)
        try #require(balance == -228)

        let next = try await bnbPreview(rows, fileName: newFile ? "Другая выгрузка" : "Проведения")
        try #require((next.alreadyImported == nil) == newFile)
        let plan = try #require(next.plan)
        #expect(plan.duplicates == 2)
        #expect(plan.holdReview?.rows.map(\.position) == [2])
        #expect(plan.holdReview?.rows.first?.candidates.map(\.id) == deferred.candidates.map(\.id))
        #expect(plan.newTransactions.map(\.note) == [])
        #expect(plan.replacedHolds.map(\.merchantRaw) == [])
        #expect(plan.cancelledHolds.map(\.merchantRaw) == [])
        #expect(next.canConfirm == false)
        await next.confirm()
        let after = try await transactions.transactions(TransactionQuery())
        let result = try await bnbBalance(account)
        #expect(result == -228)
        #expect(Set(after) == Set(before))
    }

    @Test("БНБ 2. Покупка без MCC уже проведена, для второго ответа остаётся строка 3 с MCC 5812")
    func manualHoldBNB2MissingMCC() async throws {
        let holds = try await bnbHolds([
            BNBReview.hold(mcc: 5411), BNBReview.hold("STAR LU NA", day: 3, amount: -3_520, mcc: 5812)
        ])
        try #require(holds.count == 2)
        let rows = BNBReview.atBoundary(BNBReview.posting("LU NA", mcc: nil), BNBReview.posting("LU NA"))
        let first = try await bnbPreview(rows)
        let review = try #require(first.plan?.holdReview)
        let chosen = try #require(review.rows.first { $0.position == 2 })
        try #require(chosen.posted.mcc == nil && review.canUse(hold: holds[1].id, for: chosen.id))
        await first.chooseHold(chosen.id, decision: .same(holds[1].id), reviewID: review.id)
        try #require(first.plan?.supersededHolds == [holds[1].id])
        await first.confirm()
        try #require(first.phase == .done(imported: 2))
        let before = try await transactions.transactions(TransactionQuery())
        let saved = try #require(before.first { $0.id == chosen.id })
        try #require(saved.mcc == nil && saved.categoryID == holds[1].categoryID && saved.categoryLocked)
        try #require(saved.note == holds[1].note && before.contains(holds[0]))
        let balance = try await bnbBalance(saved.accountID)
        try #require(balance == 3_292)

        let next = try await bnbPreview(rows)
        try #require(next.plan?.duplicates == 2)
        let current = try #require(next.plan?.holdReview)
        try #require(current.rows.count == 1)
        let remaining = current.rows[0]
        #expect(remaining.position == 3)
        #expect(remaining.posted.mcc == 5812)
        #expect(remaining.posted.merchantRaw == "LU NA" && remaining.candidates == [holds[0]])
        await next.chooseHold(remaining.id, decision: .same(holds[0].id), reviewID: current.id)
        await next.confirm()
        try #require(next.phase == .done(imported: 1))
        let live = try await transactions.transactions(TransactionQuery())
        let second = try #require(live.first { $0.id == remaining.id })
        #expect(live.count == 3 && live.contains(saved) && !live.contains { $0.isPending })
        #expect(second.merchantRaw == "LU NA" && second.mcc == 5812)
        #expect(second.note == holds[0].note && second.categoryID == holds[0].categoryID && second.categoryLocked)
        let result = try await bnbBalance(saved.accountID)
        #expect(result == 3_304)
        let final = try await bnbPreview(rows)
        #expect(final.plan?.duplicates == 3 && final.plan?.holdReview == nil && !final.canConfirm)
    }

    @Test("БНБ 3. После правки или удаления USD обратный порядок оставляет на сверке только EUR",
          arguments: ["сумма", "дата", "удаление"])
    func manualHoldBNB3EditedUSD(change: String) async throws {
        let hold = try #require(try await bnbHolds([BNBReview.hold()]).first)
        let eur = BNBReview.posting("LU NA")
        let usd = BNBReview.posting("LUNA", original: BNBReview.usd)
        let first = try await bnbPreview(BNBReview.atBoundary(eur, usd))
        let review = try #require(first.plan?.holdReview)
        try #require(review.rows.map(\.position) == [2] && review.rows.first?.posted.originalAmount == eur.originalAmount)
        try #require(first.plan?.newTransactions.map(\.merchantRaw) == ["NOVA STAR", "LUNA"])
        await first.confirm()
        try #require(first.phase == .done(imported: 2))
        let live = try await transactions.transactions(TransactionQuery())
        var saved = try #require(live.first { $0.originalAmount == usd.originalAmount })
        try #require(saved.note.isEmpty && saved.categoryID == nil && !saved.categoryLocked)
        let expected: Int64
        switch change {
        case "сумма":
            saved.amount = Money(minorUnits: -3_499, currency: .byn)
            try await transactions.save([saved])
            expected = 3_291
        case "дата":
            saved.bookedAt.addTimeInterval(60 * 86_400)
            try await transactions.save([saved])
            expected = 3_292
        default:
            try await transactions.delete(saved.id)
            expected = 6_790
        }
        let before = try await transactions.transactions(TransactionQuery())
        let balance = try await bnbBalance(hold.accountID)
        try #require(balance == expected && before.contains(hold))
        let key = try #require(saved.fingerprint)
        let fingerprints = try await transactions.fingerprints(accountID: hold.accountID)
        try #require(fingerprints.contains(key))

        // В новой выгрузке обе покупки на одном листе, USD теперь идёт первой.
        let next = try await bnbPreview([BNBReview.credit, usd, eur], fileName: "Одним листом")
        let plan = try #require(next.plan)
        #expect(plan.duplicates == 2)
        #expect(plan.holdReview?.rows.map(\.position) == [3])
        #expect(plan.holdReview?.rows.first?.posted.originalAmount == BNBReview.eur)
        #expect(plan.holdReview?.rows.first?.posted.merchantRaw == "LU NA")
        #expect(plan.holdReview?.rows.first?.candidates.map(\.id) == [hold.id])
        #expect(plan.newTransactions.map(\.originalAmount) == [])
        #expect(plan.supersededHolds.isEmpty && !next.canConfirm)
        await next.confirm()
        let after = try await transactions.transactions(TransactionQuery())
        let result = try await bnbBalance(hold.accountID)
        #expect(result == expected)
        #expect(Set(after) == Set(before))
    }

    @Test("БНБ 4. Изменение суммы или кода не переносит ответ с LU NA 5812 на LUNA 5411",
          arguments: [false, true])
    func manualHoldBNB4ConcurrentEdit(changeCode: Bool) async throws {
        let hold = try #require(try await bnbHolds([BNBReview.hold()]).first)
        let disputed = BNBReview.posting("LU NA")
        let independent = BNBReview.posting("LUNA", mcc: 5411)
        let first = try await bnbPreview([disputed, independent])
        let review = try #require(first.plan?.holdReview)
        try #require(review.rows.map(\.position) == [1, 2])
        let separate = review.rows[1]
        try #require(separate.posted.mcc == 5411)
        await first.chooseHold(separate.id, decision: .separate, reviewID: review.id)
        await first.confirm()
        try #require(first.phase == .done(imported: 1))

        let next = try await bnbPreview([independent, disputed], fileName: "Обратный порядок")
        let shown = try #require(next.plan?.holdReview)
        try #require(shown.rows.map(\.position) == [2])
        let row = shown.rows[0]
        try #require(row.posted.merchantRaw == "LU NA" && row.posted.mcc == 5812 && row.candidates == [hold])
        let live = try await transactions.transactions(TransactionQuery())
        var saved = try #require(live.first { $0.id == separate.id })
        try #require(saved.mcc == 5411 && saved.note.isEmpty && saved.categoryID == nil && !saved.categoryLocked)
        if changeCode {
            // Отпечаток и кандидаты останутся теми же, а номер строки
            // изменится. Ответ нельзя перенести с одной строки на другую.
            saved.mcc = 5812
        } else {
            saved.amount = Money(minorUnits: -3_499, currency: .byn)
        }
        try await transactions.save([saved])
        let before = try await transactions.transactions(TransactionQuery())
        let balance = try await bnbBalance(hold.accountID)
        try #require(balance == (changeCode ? 2_992 : 2_991) && before.contains(hold))

        await next.chooseHold(row.id, decision: .same(hold.id), reviewID: shown.id)
        // Если пересчёт изменил строку, ответ должен быть отклонён. Если
        // строка сохранилась, разрешён перенос только на показанную LU NA.
        let ready = next.canConfirm
        if changeCode { #expect(!ready) }
        if ready {
            let plan = try #require(next.plan)
            #expect(plan.holdReview?.rows.map(\.position) == [2])
            #expect(plan.newTransactions.map(\.merchantRaw) == ["LU NA"])
            #expect(plan.newTransactions.compactMap(\.mcc) == [5812])
            #expect(plan.supersededHolds == [hold.id])
        } else {
            let stale = ImportModel.Phase.failed(ImportModel.message(for: ImportCommitError.stalePreview))
            #expect(next.phase == stale || (next.phase == .preview && next.plan?.holdReview?.choices.isEmpty == true))
        }
        await next.confirm()
        let after = try await transactions.transactions(TransactionQuery())
        let result = try await bnbBalance(hold.accountID)
        if ready {
            try #require(next.phase == .done(imported: 1))
            let replaced = try #require(after.first { $0.id != saved.id })
            #expect(after.count == 2 && !replaced.isPending)
            #expect(replaced.merchantRaw == "LU NA" && replaced.mcc == 5812)
            #expect(replaced.amount == disputed.amount && replaced.originalAmount == BNBReview.eur)
            #expect(replaced.note == hold.note && replaced.categoryID == hold.categoryID && replaced.categoryLocked)
            #expect(after.filter { $0.mcc == 5411 }.map(\.id) == [saved.id])
            #expect(after.contains { $0.id == saved.id && $0.amount == saved.amount && $0.categoryID == nil && $0.note.isEmpty })
            #expect(result == 3_003)
        } else {
            #expect(Set(after) == Set(before))
            #expect(result == balance)
        }
    }
}
