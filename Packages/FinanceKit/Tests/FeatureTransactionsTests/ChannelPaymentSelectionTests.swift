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
}
