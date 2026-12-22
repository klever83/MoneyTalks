import Categorization
import Domain
@testable import FeatureTransactions
import Foundation
import Persistence
import SwiftUI
import Testing

extension TransactionsViewModelTests {
    @Test("Один ответ после исключения строки сохраняет только выбранные платежи и не создаёт правила")
    func channelPaymentGroupAnswer() async throws {
        let suite = "ChannelPayments-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let card = try await cardAccount()
        let other = try await cardAccount()
        let rows = (0..<3).map { _ in imported("MOBILE BANK", account: card, minor: -750) }
        let neighbor = imported("MOBILE BANK", account: other, minor: -750)
        try await transactions.save(rows + [neighbor])
        let session = try #require(await review.startSession())
        let question = try #require(session.current)
        let channel = try #require(review.channels.first)
        let list = channel.paymentList(in: .frequent)
        let group = try #require(list.groups.values.first)
        var selection = Set<FinanceTransaction.ID>()
        #expect(ChannelPaymentReply([:], in: channel) == nil)
        #expect(channel.selecting(selection) == nil)
        group.setSelected(true, in: &selection)
        selection.remove(rows[1].id)
        let choices = Dictionary(uniqueKeysWithValues: selection.map { ($0, QuickReview.ChannelAnswer.expense(gifts)) })
        let reply = try #require(ChannelPaymentReply(choices, in: channel))
        #expect(reply.own == nil)
        #expect(reply.marked.totals == [Money(minorUnits: -1_500, currency: .byn)])
        let later = imported("MOBILE BANK", account: card, minor: -750)
        try await transactions.save([later])
        review.receive(try await transactions.transactions(TransactionQuery()))
        let available = try #require(channel.unchanged(in: review.channels))
        #expect(available.transactions == channel.transactions)
        await reply.save(in: session, questionID: question.id)
        #expect(session.current == nil && session.ownTransfers == 0)
        let saved = try await transactions.transactions(TransactionQuery())
        let paid = saved.filter { $0.categoryID == gifts && $0.categoryLocked }
        #expect(Set(paid.map(\.id)) == [rows[0].id, rows[2].id])
        #expect(saved.allSatisfy { $0.kind == .expense && $0.transferPairID == nil })
        let remaining = try #require(review.channels.first)
        #expect(Set(remaining.transactions.map(\.id)) == [rows[1].id, neighbor.id, later.id])
        let nextGroup = try #require(remaining.paymentList(in: .frequent).groups.values.first)
        #expect(nextGroup.ids == [rows[1].id, later.id])
        #expect(try await rules.rules().isEmpty)
    }

    @Test("Разные ответы сохраняются по ID. Из двух валют в подтверждение входит только валюта своего перевода")
    func channelPaymentMixedAnswers() async throws {
        let card = try await cardAccount()
        let rows = (0..<3).map { _ in imported("MOBILE BANK", account: card, minor: -700) }
        let usd = Account(name: "Валютная карта", kind: .card, currency: .usd)
        try await accounts.save(usd)
        var dollars = imported("MOBILE BANK", account: usd, minor: -700)
        dollars.amount.currency = .usd
        let suite = "ChannelPayments-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        try await transactions.save(rows + [dollars])
        let session = try #require(await review.startSession())
        let question = try #require(session.current)
        let channel = try #require(review.channels.first)
        let answers: ChannelPaymentReply.Answers = [
            rows[0].id: .ownTransfer, rows[1].id: .expense(gifts), dollars.id: .expense(groceries),
        ]
        let reply = try #require(ChannelPaymentReply(answers, in: channel))
        #expect(reply.marked.totals == [Money(minorUnits: -1_400, currency: .byn), dollars.amount])
        let own = try #require(reply.own)
        #expect(own.transactions.map(\.id) == [rows[0].id])
        #expect(own.totals == [rows[0].amount])
        let message = review.transfersSummary(own)
        #expect(message.contains("BYN") && !message.contains("USD"))
        var invalid = answers
        invalid[FinanceTransaction.ID()] = .ownTransfer
        #expect(ChannelPaymentReply(invalid, in: channel) == nil)

        await reply.save(in: session, questionID: question.id)
        #expect(session.current == nil && session.ownTransfers == 1)
        let saved = try await transactions.transactions(TransactionQuery())
        #expect(saved.first { $0.id == rows[0].id }?.kind == .transfer)
        #expect(saved.first { $0.id == rows[1].id }?.categoryID == gifts)
        #expect(saved.first { $0.id == dollars.id }?.categoryID == groceries)
        #expect(review.channels.first?.transactions.map(\.id) == [rows[2].id])
        #expect(try await rules.rules().isEmpty)
    }

    @Test("Открытый вопрос канала исключает изменённый платёж и пересчитывает сумму")
    func channelSessionSnapshot() async throws {
        let suite = "ChannelPayments-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let card = try await cardAccount()
        let first = imported("MOBILE BANK", account: card)
        let second = imported("MOBILE BANK", account: card)
        try await transactions.save([first, second])
        let session = try #require(await review.startSession())
        let question = try #require(session.current)
        var edited = try await stored(second)
        edited.amount.minorUnits = -2_000
        try await transactions.save([edited])
        review.receive(try await transactions.transactions(TransactionQuery()))
        guard case .channel(let group) = session.current else {
            Issue.record("Неизменённый платёж должен остаться в вопросе")
            return
        }
        #expect(session.initialChannelCount(for: question.id) == 2)
        #expect(group.transactions.map(\.id) == [first.id])
        #expect(group.totals == [first.amount])
        #expect(group.paymentList(in: .frequent).groups.isEmpty)
        await session.answerChannel(question.id, answers: [first.id: .expense(gifts)])
        #expect(session.current == nil)
        let remaining = try #require(review.channels.first)
        #expect(remaining.transactions.map(\.id) == [second.id])
        #expect(remaining.totals == [edited.amount])
        #expect(try await stored(second).categoryID == nil)
    }

    @Test("Изменение суммы в открытой анкете отменяет весь устаревший ответ до и после уведомления",
          arguments: [false, true])
    func channelPaymentChanged(notified: Bool) async throws {
        let suite = "ChannelPayments-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let review = UncategorizedViewModel(transactions: transactions, rules: rules, defaults: defaults)
        let card = try await cardAccount()
        let own = imported("MOBILE BANK", account: card)
        let payment = imported("MOBILE BANK", account: card)
        let removed = imported("MOBILE BANK", account: card)
        try await transactions.save([own, payment, removed])
        let session = try #require(await review.startSession())
        let question = try #require(session.current)
        let original = try #require(review.channels.first)
        let choice = try #require(ChannelPaymentReply([own.id: .ownTransfer, payment.id: .expense(gifts)], in: original))

        var edited = try await stored(payment)
        edited.amount.minorUnits = -2_000
        var categorized = try await stored(removed)
        categorized.categoryID = groceries
        categorized.categoryLocked = true
        let later = imported("MOBILE BANK", account: card)
        try await transactions.save([edited, categorized, later])
        let changed = try await transactions.transactions(TransactionQuery())
        if notified { review.receive(changed) }
        await choice.save(in: session, questionID: question.id)
        #expect(session.current?.id == question.id && session.ownTransfers == 0)
        #expect(review.errorMessage != nil)
        #expect(try await transactions.transactions(TransactionQuery()) == changed)

        review.receive(changed)
        let available = try #require(original.unchanged(in: review.channels))
        #expect(available.transactions.map(\.id) == [own.id])
        #expect(available.paymentList(in: .frequent).groups.isEmpty)
        #expect(original.unchanged(in: []) == nil)
        review.errorMessage = nil
        let retry = try #require(ChannelPaymentReply([own.id: .ownTransfer], in: available))
        await retry.save(in: session, questionID: question.id)
        #expect(session.current == nil && session.ownTransfers == 1 && review.errorMessage == nil)
        let rest = try #require(review.channels.first)
        #expect(Set(rest.transactions.map(\.id)) == [edited.id, later.id])
        #expect(rest.totals == [Money(minorUnits: -3_000, currency: .byn)])
        #expect(try await rules.rules().isEmpty)
    }

    @Test("Заголовок группы переносится на узком экране, отдельные действия доступны при частичном выборе")
    func channelPaymentHeaderLayout() throws {
        let card = Account(name: "Карта для повседневных расходов и поездок в другие города", kind: .card, currency: .byn)
        let first = imported("MOBILE BANK", account: card, minor: -12_345_678)
        var earlier = imported("MOBILE BANK", account: card, minor: -12_345_678)
        earlier.bookedAt = first.bookedAt.addingTimeInterval(-90 * 86_400)
        let channel = try #require(QuickReview.channelGroups([first, earlier]).first)
        let group = try #require(channel.paymentList(in: .frequent).groups[first.id])
        // Измеряем раскладку без растеризации и без графического устройства.
        func height(_ width: CGFloat, _ selection: Set<FinanceTransaction.ID>?) throws -> CGFloat {
            let header = ChannelPaymentGroupHeader(
                group: group, amount: first.amount, account: card.name, selection: selection.map { .constant($0) }
            )
            .environment(\.dynamicTypeSize, .accessibility5)
            let renderer = ImageRenderer(content: header)
            renderer.proposedSize = ProposedViewSize(width: width, height: nil)
            var size: CGSize?
            renderer.render { measured, _ in size = measured }
            let measured = try #require(size)
            #expect(measured.width <= width)
            return measured.height
        }
        let mixed = try height(252, nil)
        let empty = try height(252, [])
        let partial = try height(252, [first.id])
        let full = try height(252, group.ids)
        #expect(mixed > 0 && mixed < empty && mixed < full)
        #expect(partial > empty && partial > full)
        #expect(try height(800, [first.id]) < partial)
    }

    @Test("При совпадении дат и сумм одноимённые карты различимы по сокращённым маскам")
    func channelPaymentAccountMasks() throws {
        let first = Account(name: "Карта", kind: .card, currency: .byn, maskedNumber: "0042")
        let second = Account(name: first.name, kind: .card, currency: .byn, maskedNumber: "•• 5678")
        let unique = Account(name: "Резерв", kind: .card, currency: .byn, maskedNumber: "9999")
        let titles = ChannelAccountTitles([second, unique, first])
        #expect(titles[first.id] == "Карта •• 0042")
        #expect(titles[second.id] == "Карта •• 5678")
        #expect(titles[unique.id] == unique.name)

        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let payments = [first, second, first, second].map { card in
            var item = imported("MOBILE BANK", account: card, minor: -700)
            item.bookedAt = date
            return item
        }
        let channel = try #require(QuickReview.channelGroups(payments).first)
        let list = channel.paymentList(in: .frequent)
        try #require(list.groups.count == 2)
        for (start, group) in list.groups {
            let item = try #require(list.transactions.first { $0.id == start })
            let labels = list.transactions.filter { group.ids.contains($0.id) }.compactMap { titles[$0.accountID] }
            let title = try #require(titles[item.accountID])
            #expect(labels == [title, title])
        }
    }

    @Test("Совпадающие маски получают стабильные номера, полные реквизиты и ID остаются скрыты")
    func channelPaymentAccountNumbers() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let first = Account(name: "Карта", kind: .card, currency: .byn, maskedNumber: "0042", createdAt: date)
        let second = Account(name: first.name, kind: .card, currency: .byn, maskedNumber: "•• 0042", createdAt: date)
        let later = Account(name: first.name, kind: .card, currency: .byn, maskedNumber: "0042",
                            createdAt: date.addingTimeInterval(1))
        let invalid = Account(name: first.name, kind: .card, currency: .byn, maskedNumber: "0000111122223333")
        let missing = Account(name: first.name, kind: .card, currency: .byn)
        let cards = [first, second, later, invalid, missing]
        let titles = ChannelAccountTitles(cards)
        let reversed = ChannelAccountTitles(cards.reversed())
        let labels = try cards.map { card in
            let title = try #require(titles[card.id])
            #expect(title == reversed[card.id])
            #expect(!title.contains(card.id.description))
            #expect(!title.contains("3333"))
            return title
        }
        #expect(Set(labels).count == cards.count)
        let ordered = [first, second].sorted { $0.id.rawValue < $1.id.rawValue } + [later]
        for (index, card) in ordered.enumerated() {
            let title = try #require(titles[card.id])
            #expect(title.hasSuffix("\(index + 1) · Карта •• 0042"))
        }
        let manual = Account(name: labels[0], kind: .current, currency: .byn)
        let allCards = cards + [manual]
        let colliding = ChannelAccountTitles(allCards)
        #expect(colliding[manual.id] == manual.name)
        let distinctTitles = Set(allCards.compactMap { colliding[$0.id] })
        #expect(distinctTitles.count == allCards.count)
    }

    @Test("Выбор категории переживает изменение соседа, но отменяется при изменении выбранной строки")
    func channelPaymentCategoryTarget() throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let a = imported("MOBILE BANK", account: card)
        var b = imported("MOBILE BANK", account: card)
        let c = imported("MOBILE BANK", account: card)
        let review = UncategorizedViewModel(transactions: transactions, rules: rules)
        review.receive([a, b, c])
        let original = try #require(review.channels.first)
        let row = ChannelAnswerTarget.row(a.id)
        let group = ChannelAnswerTarget.selection([a.id, c.id])

        b.amount.minorUnits -= 1
        review.receive([a, b, c])
        let available = try #require(original.unchanged(in: review.channels))
        let changed = Set(original.transactions.map(\.id)).subtracting(available.transactions.map(\.id))
        #expect(changed == [b.id])
        #expect(!row.isAffected(by: changed))
        #expect(!group.isAffected(by: changed))
        #expect(ChannelAnswerTarget.row(b.id).isAffected(by: changed))
        #expect(ChannelAnswerTarget.selection([a.id, b.id]).isAffected(by: changed))
        #expect(group.isAffected(by: [c.id]))
        #expect(!row.isAffected(by: [c.id]))
        #expect(row.isAffected(by: [a.id]))
    }

    @Test("Короткая сводка занимает только высоту текста, длинной остаётся не более 40% панели")
    func channelPaymentSummaryLayout() throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn)
        let rows = Currency.supported.map { currency in
            var item = imported("MOBILE BANK", account: card, minor: -Int64.max)
            item.amount.currency = currency
            return item
        }
        let short = try #require(QuickReview.channelGroups([rows[0]]).first)
        let long = try #require(QuickReview.channelGroups(rows).first)
        func measure(_ marked: QuickReview.ChannelGroup?, _ available: CGFloat, width: CGFloat,
                     type: DynamicTypeSize = .large) throws -> CGFloat {
            let summary = ChannelPaymentSummary(marked: marked, count: rows.count, availableHeight: available)
                .environment(\.dynamicTypeSize, type)
            let renderer = ImageRenderer(content: summary)
            // Реальный стек предлагает сводке свободную высоту. С неопределённой
            // высотой тест не заметит растяжение одной строки до предела.
            renderer.proposedSize = ProposedViewSize(width: width, height: available)
            var height: CGFloat?
            renderer.render { size, _ in height = size.height }
            return try #require(height)
        }
        for marked in [nil, short] {
            let compact = try measure(marked, 500, width: 350)
            #expect(compact > 0 && compact < 100)
            #expect(try measure(marked, 800, width: 350) == compact)
        }
        let full = try measure(long, 1_000, width: 160, type: .accessibility5)
        let limited = try measure(long, 150, width: 160, type: .accessibility5)
        #expect(full > limited)
        #expect(limited == 60)
    }
}
