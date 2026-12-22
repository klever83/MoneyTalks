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
