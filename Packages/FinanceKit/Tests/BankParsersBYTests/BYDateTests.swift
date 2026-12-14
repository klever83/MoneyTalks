@testable import BankParsersBY
import Foundation
import Domain
import StatementImport
import Testing

@Suite("Календарные даты в белорусских выписках")
struct BYDateTests {
    @Test("Сутки 29 февраля по минскому времени")
    func dayBoundaries() throws {
        let start = try Date("2024-02-28T21:00:00Z", strategy: .iso8601)
        #expect(BYDate.date("29.02.2024") == start)
        #expect(BYDate.dateTime("29.02.2024 00:00") == start)
        #expect(BYDate.dateTime("29.02.2024 00:00:00") == start)
        #expect(BYDate.dateTime("29.02.2024 23:59:59") == start.addingTimeInterval(86_399))
        #expect(BYDate.dateTime("01.03.2024 00:00:00") == start.addingTimeInterval(86_400))
    }

    @Test("Несуществующее местное время при переводе часов в Минске")
    func missingHour() {
        #expect(BYDate.dateTime("27.03.2011 02:30") == nil)
    }

    @Test("Альфа не переносит дату в соседний месяц", arguments: [
        "29.02.2023", "30.02.2024", "31.04.2024", "00.03.2024", "01.00.2024", "01.13.2024",
    ])
    func alfa(_ invalid: String) throws {
        var pdf = AlfabankParserTests.statement()
        let original = try AlfabankParserTests.parse(pdf)
        try pdf.replace("05.10.2026", with: invalid)
        let result = try AlfabankParserTests.parse(pdf)
        check(result, original, omitting: 2, invalid: invalid)
    }

    @Test("Альфа проверяет и дату совершения в примечании")
    func alfaCard() throws {
        var pdf = AlfabankParserTests.statement()
        let original = try AlfabankParserTests.parse(pdf)
        try pdf.replace("12.10.2026", with: "01.03.2024", page: 1)
        try pdf.replace("20261010 WARSZAWA Покупка товара / получение услуг SHOP ABROAD",
                        with: "20240230 WARSZAWA Покупка товара / получение услуг SHOP ABROAD", page: 1)
        let result = try AlfabankParserTests.parse(pdf)
        check(result, original, omitting: 3, invalid: "20240230")
    }

    @Test("Альфа сохраняет восьмизначный номер в начале примечания", arguments: [
        "12345678 Перевод", "20261234 Перевод", "20261005 Перевод",
        "20261234 Зачисление перевода TEST PAYOUT", "20261234 Прочее поступление", "20261005 Прочее поступление",
    ])
    func alfaReference(_ reference: String) throws {
        var pdf = AlfabankParserTests.statement()
        try pdf.replace("Зачисление перевода TEST PAYOUT от 05.10.2026", with: reference)
        let result = try AlfabankParserTests.parse(pdf)
        let row = try #require(result.rows.dropFirst().first)
        #expect(row.description == reference)
        #expect(row.bookedAt == BYDate.date("06.10.2026"))
        #expect(result.warnings.isEmpty)
    }

    @Test("БНБ проверяет дату, часы, минуты и секунды", arguments: [
        "30.02.2024", "24:00:00", "12:60:00", "23:59:60",
    ])
    func bnb(_ invalid: String) throws {
        var pdf = BNBBankParserTests.statement()
        let original = try BNBBankParserTests.parse(pdf)
        try pdf.replace(invalid.contains(":") ? "11:43:54" : "07.10.2026", with: invalid, page: 1)
        let result = try BNBBankParserTests.parse(pdf)
        check(result, original, omitting: 1, invalid: invalid)
    }

    @Test("Ошибка даты не позволяет ни заменить, ни отменить холд, информационная подсказка не мешает отмене",
          arguments: [true, false])
    func incompleteStatement(invalid: Bool) throws {
        var pdf = BNBBankParserTests.statement()
        if invalid { try pdf.replace("31.10.2026", with: "31.09.2026", page: 2) }
        let result = try BNBBankParserTests.parse(pdf)
        let account = Account(name: "Карта", kind: .card, currency: .byn)
        let hold = FinanceTransaction(
            accountID: account.id, bookedAt: try #require(BYDate.date("01.10.2026")),
            amount: Money(minorUnits: -441, currency: .byn), merchantRaw: "SHOP TEST",
            source: .imported, isPending: true
        )
        var sameAmount = hold
        sameAmount.id = FinanceTransaction.ID()
        sameAmount.amount = try #require(result.rows.first?.amount)
        sameAmount.bookedAt = try #require(result.rows.first?.bookedAt)
        sameAmount.merchantRaw = try #require(result.rows.first?.description)
        let plan = ImportPlanner.plan(
            statement: result, bank: BankParsersBY.bnb, account: account, isNewAccount: false,
            existingFingerprints: [], existingAccounts: [account], earliestTransactionDate: hold.bookedAt,
            recentTransactions: [], accountTransactions: invalid ? [hold, sameAmount] : [hold], walletName: "Наличные"
        )
        #expect(!result.warnings.isEmpty)
        #expect(plan.supersededHolds == (invalid ? [] : [hold.id]))
    }

    @Test("БСБ не подменяет ошибочную дату транзакции датой операции", arguments: ["30-02-2024", "2024-02-30"])
    func bsbTransaction(_ invalid: String) throws {
        var pdf = BSBBankParserTests.statement()
        // У следующей операции знак можно определить только по изменению остатка.
        try pdf.replace("Отмена списания P2P", with: "Перевод")
        let original = try BSBBankParserTests.parse(pdf)
        #expect(original.rows.dropFirst(2).first?.amount.minorUnits == 9_000)
        try pdf.replace("11-10-2026", with: invalid, x: 172)
        let result = try BSBBankParserTests.parse(pdf)
        check(result, original, omitting: 1, invalid: invalid)
        #expect(result.openingBalance == nil && result.closingBalance == nil)
    }

    @Test("БСБ проверяет дату операции и при наличии даты транзакции", arguments: ["30-02-2024", "2024-02-30"])
    func bsbOperation(_ invalid: String) throws {
        var pdf = BSBBankParserTests.statement()
        let original = try BSBBankParserTests.parse(pdf)
        try pdf.replace("12-10-2026", with: invalid, x: 64)
        let result = try BSBBankParserTests.parse(pdf)
        check(result, original, omitting: 1, invalid: invalid)
    }

    @Test("БСБ берёт дату операции, если дата транзакции отсутствует")
    func bsbEmptyTransaction() throws {
        var pdf = BSBBankParserTests.statement()
        try pdf.replace("12-10-2026", with: "29-02-2024", x: 64)
        try pdf.replace("11-10-2026", with: "", x: 172)
        let result = try BSBBankParserTests.parse(pdf)
        #expect(result.rows.count == 6)
        #expect(result.rows.dropFirst().first?.bookedAt == BYDate.date("29.02.2024"))
        #expect(!result.warnings.contains { $0.message.contains("№") })
    }

    @Test("Беларусбанк проверяет время без секунд", arguments: ["30.02.2024", "24:00", "23:60"])
    func belarusbank(_ invalid: String) throws {
        var rows = BelarusbankParserTests.rows
        let original = try BelarusbankParserTests.parse(BelarusbankParserTests.statement(rows: rows, closing: "620.51"))
        if invalid.contains(":") {
            rows[1].performed.time = invalid
        } else {
            rows[1].performed.date = invalid
        }
        let result = try BelarusbankParserTests.parse(BelarusbankParserTests.statement(rows: rows, closing: "620.51"))
        check(result, original, omitting: 1, invalid: invalid)
    }

    @Test("Белинвестбанк проверяет дату и время между двумя проведёнными покупками", arguments: [
        "2024-02-30", "2024-13-01", "24:00:00", "23:59:60",
    ])
    func belinvestbank(_ invalid: String) throws {
        var pdf = BelinvestbankParserTests.card()
        // Вставляем покупку в конце первой страницы, следующая находится на второй.
        pdf.pages[0] += [
            .init(text: "2024-02-29", x: 31, y: 350),
            .init(text: "23:59:59", x: 31, y: 364),
            .init(text: "Покупка", x: 201, y: 350),
            .init(text: "-1.00/0.00 BYN", x: 390, y: 350),
            .init(text: "59.00 BYN", x: 452, y: 350),
            .init(text: "ПРОВЕДЕНО", x: 487, y: 350),
        ]
        let original = try BelinvestbankParserTests.parseCard(pdf)
        #expect(original.rows.dropFirst(2).first?.bookedAt == BYDate.dateTime("29.02.2024 23:59:59"))
        try pdf.replace(invalid.contains(":") ? "23:59:59" : "2024-02-29", with: invalid)
        let result = try BelinvestbankParserTests.parseCard(pdf)
        check(result, original, omitting: 2, invalid: invalid)
        #expect(result.openingBalance == nil && result.closingBalance == nil)
    }

    @Test("Оплати предупреждает о несуществующей дате операции")
    func wallet() throws {
        var pdf = BelinvestbankParserTests.wallet()
        let original = try BelinvestbankParserTests.parseWallet(pdf)
        try pdf.replace("12.08.2026", with: "30.02.2024")
        let result = try BelinvestbankParserTests.parseWallet(pdf)
        check(result, original, omitting: 1, invalid: "30.02.2024")
    }

    @Test("Приорбанк не теряет строку с ошибкой и не приклеивает её к соседней")
    func priorbank() throws {
        func parse(_ pdf: PDFFixture) throws -> ParsedStatement {
            let document = try PDFStatementReader.document(from: pdf.data(), fileName: "prior.pdf")
            return try PriorbankParser().parse(document)
        }
        var contract = PriorbankParserTests.statement()
        let originalContract = try parse(contract)
        try contract.replace("20.10.2026 00:00:00", with: "30.02.2024 00:00:00", page: 1)
        check(try parse(contract), originalContract, omitting: 4, invalid: "30.02.2024")

        var account = PriorbankAccountStatementTests.statement()
        let originalAccount = try parse(account)
        try account.replace("15.11.2024", with: "30.02.2024")
        check(try parse(account), originalAccount, omitting: 1, invalid: "30.02.2024")
    }

    private func check(_ result: ParsedStatement, _ original: ParsedStatement, omitting index: Int, invalid: String) {
        var expected = original.rows
        guard expected.indices.contains(index) else {
            Issue.record("В исходной выписке нет операции №\(index + 1)")
            return
        }
        expected.remove(at: index)
        #expect(result.rows == expected)
        #expect(result.warnings.contains { warning in
            warning.message.contains(invalid) && (warning.line != nil || warning.message.contains("№"))
        })
    }
}

private extension PDFFixture {
    mutating func replace(_ text: String, with replacement: String, page: Int = 0, x: CGFloat? = nil) throws {
        let index = try #require(pages[page].firstIndex { $0.text == text && (x == nil || $0.x == x) })
        pages[page][index].text = replacement
    }
}
