import Domain
import Foundation
@testable import FeatureImport
import StatementImport
import Testing

extension ImportModelTests {
    @Test("Пересечение разных масок требует проверки даже при ручном выборе того же счёта")
    func overlapConfirmation() async throws {
        let bank = BankInfo(id: "test.bank", name: "Тестбанк", country: "BY", hasOverlappingFormats: true)
        let first = makeModel(FakeParser(bank: bank, rows: Self.rows))
        let a = Task { await first.observeAccounts() }
        let b = Task { await first.observeBatches() }
        defer { a.cancel(); b.cancel() }
        await first.open(try file())
        try await waitUntil { !first.overlapBlocksImport }
        await first.confirm()
        #expect(first.phase == .done(imported: 2))
        try await waitUntil { first.accounts.count == 1 }
        var card = try #require(first.accounts.first)
        card.maskedNumber = "9999"
        try await accounts.save(card)

        let other = ParsedRow(bookedAt: Self.day, amount: Self.rows[0].amount, description: "EVROOPT")
        let model = makeModel(FakeParser(bank: bank, rows: [other]))
        let c = Task { await model.observeAccounts() }
        let d = Task { await model.observeBatches() }
        defer { c.cancel(); d.cancel() }
        try await waitUntil { model.accounts.count == 1 && model.batches.count == 1 }
        await model.open(try file("other.csv", "Иной формат"))
        #expect(model.target == .new)
        #expect(model.overlaps.count == 1 && model.overlapBlocksImport)
        await model.confirm()
        #expect(model.phase == .preview)
        model.overlapAccepted = true
        await model.setTarget(.existing(card.id))
        #expect(model.overlapBlocksImport)
        model.overlapAccepted = true
        await model.confirm()
        #expect(model.phase == .done(imported: 1))
        model.reset()
        #expect(!model.overlapAccepted)
    }

    @Test("Предупреждения нет для другой валюты или непересекающегося периода", arguments: [true, false])
    func unrelatedPeriod(otherCurrency: Bool) async throws {
        let bank = BankInfo(id: "test.bank", name: "Тестбанк", country: "BY", hasOverlappingFormats: true)
        let model = makeModel(FakeParser(bank: bank, rows: Self.rows))
        let a = Task { await model.observeAccounts() }
        let b = Task { await model.observeBatches() }
        defer { a.cancel(); b.cancel() }
        await model.open(try file())
        try await waitUntil { !model.overlapBlocksImport }
        await model.confirm()
        try await waitUntil { model.accounts.count == 1 && model.batches.count == 1 }
        if otherCurrency {
            var card = try #require(model.accounts.first)
            card.currency = .usd
            card.openingBalance = .zero(.usd)
            try await accounts.save(card)
        }
        let row = ParsedRow(bookedAt: Self.day.addingTimeInterval(otherCurrency ? 0 : 86_400),
                            amount: Self.rows[0].amount, description: "Другая покупка")
        let second = makeModel(FakeParser(bank: bank, rows: [row]))
        let c = Task { await second.observeAccounts() }
        let e = Task { await second.observeBatches() }
        defer { c.cancel(); e.cancel() }
        try await waitUntil { second.accounts.count == 1 && second.batches.count == 1 }
        await second.open(try file("new.csv", "Другие данные"))
        #expect(second.overlaps.isEmpty && !second.overlapBlocksImport)
    }
}
