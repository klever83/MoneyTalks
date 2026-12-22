import BankParsersBY
import Domain
import Foundation
import StatementImport
import Testing

@Suite("Приорбанк")
struct PriorbankParserTests {
    /// Разметка как у «Выписки по контракту» из интернет-банка, данные выдуманные.
    static func statement(
        currency: String = "BYN",
        opening: String = "1 000.00",
        totals: String = "2 588.00 3 537.11 0.00 50.89"
    ) -> PDFFixture {
        var pdf = PDFFixture()
        pdf.text("Выписка по контракту Период выписки 01.10.2026 - 31.10.2026", x: 56, y: 76)
        pdf.text("Номер контракта: …….0001 Валюта контракта \(currency)", x: 56, y: 88)
        pdf.text("Карта: ........4321 VISA GOLD", x: 56, y: 99)
        pdf.text("ФИО: Иван Тестов", x: 56, y: 111)
        pdf.text("Валюта счета: \(currency) Начальный баланс: \(opening)", x: 56, y: 157)

        func header(_ y: CGFloat) {
            pdf.text("Дата транзакции", x: 64, y: y)
            pdf.text("Операция", x: 276, y: y)
            pdf.text("Сумма", x: 463, y: y)
            pdf.text("Валюта", x: 522, y: y)
            pdf.text("Дата", x: 588, y: y)
            pdf.text("Комиссия/", x: 640, y: y)
            pdf.text("Обороты", x: 700, y: y)
        }
        func row(_ y: CGFloat, _ date: String, _ operation: String, _ amount: String, _ currency: String, _ booked: String, _ turnover: String) {
            pdf.text(date, x: 56, y: y)
            pdf.text(operation, x: 154, y: y)
            pdf.text(amount, x: 487, y: y, .right)
            pdf.text(currency, x: 515, y: y)
            pdf.text(booked, x: 572, y: y)
            pdf.text("0.00", x: 653, y: y, .right)
            pdf.text(turnover, x: 735, y: y, .right)
        }

        pdf.text("Операции по ........0001", x: 56, y: 216)
        header(240)
        row(264, "30.10.2026 00:00:00", "Поступление на контракт клиента 000000-00000-000001", "2 500.00", currency, "30.10.2026", "2 500.00")
        row(276, "30.10.2026 00:00:00", "Payment From Client Contract 000000-00000-000001", "-2 500.00", currency, "30.10.2026", "-2 500.00")
        row(288, "16.10.2026 00:00:00", "Гашение основного долга", "300.00", currency, "16.10.2026", "-300.00")
        pdf.text("Всего по контракту Зачислено Списано Комиссия/Money-back Изменение баланса", x: 56, y: 407)

        pdf.text("Операции по ........4321", x: 56, y: 466)
        header(490)
        row(513, "29.10.2026 14:44:45", "CH Payment BLR MINSK P2P_SDBO", "88.00", currency, "29.10.2026", "88.00")
        pdf.text("https://www.prior.by/web/Cabinet/BankCards/ 01.11.2026 10:00:00", x: 56, y: 537)

        pdf.newPage()
        row(65, "29.10.2026 00:00:00", "Retail BLR MINSK SHOP \"TEST\"", "-12.50", currency, "30.10.2026", "-12.50")
        row(77, "20.10.2026 00:00:00", "Retail KAZ ALMATY YANDEX.GO", "-1 920.00", "KZT", "21.10.2026", "-13.61")
        row(89, "05.10.2026 00:00:00", "Retail BLR MINSK AZS N12", "-1 011.00", currency, "06.10.2026", "-1 011.00")
        pdf.text("Всего в данной валюте Зачислено Списано Комиссия/Money-back Конечный баланс", x: 56, y: 130)
        pdf.text(totals, x: 56, y: 142)

        pdf.text("Заблокированные суммы по ........4321", x: 56, y: 200)
        pdf.text("06.11.2026 13:14:38", x: 56, y: 220)
        pdf.text("Retail BLR MINSK", x: 154, y: 220)
        pdf.text("18.00", x: 487, y: 220, .right)
        pdf.text("BYN", x: 515, y: 220)
        pdf.text("KAFE \"TEST\"", x: 154, y: 231)
        return pdf
    }

    private func parse(_ pdf: PDFFixture) throws -> ParsedStatement {
        let document = try PDFStatementReader.document(from: pdf.data(), fileName: "prior.pdf")
        #expect(PriorbankParser().confidence(for: document) >= 0.9)
        return try PriorbankParser().parse(document)
    }

    @Test("Операции, суммы, валюты и шапка выписки")
    func parsesStatement() throws {
        let statement = try parse(Self.statement())
        #expect(statement.accountHint == AccountHint(maskedNumber: "4321", currency: .byn, source: .card))
        #expect(statement.openingBalance == Money(minorUnits: 100_000, currency: .byn))
        #expect(statement.closingBalance == Money(minorUnits: 5_089, currency: .byn))

        #expect(statement.rows.map(\.amount.minorUnits) == [250_000, -250_000, 8_800, -1_250, -1_361, -101_100])
        #expect(statement.rows.map(\.description) == [
            "Поступление на контракт клиента 000000-00000-000001",
            "Payment From Client Contract 000000-00000-000001",
            "CH Payment BLR MINSK P2P_SDBO",
            "Retail BLR MINSK SHOP \"TEST\"",
            "Retail KAZ ALMATY YANDEX.GO",
            "Retail BLR MINSK AZS N12",
        ])
    }

    @Test("Реквизиты перевода не создают и не заменяют маску карты в шапке", arguments: [false, true])
    func cardInPaymentDetails(header: Bool) throws {
        var pdf = Self.statement()
        if !header { pdf.pages[0].removeAll { $0.text.hasPrefix("Карта:") } }
        let row = try #require(pdf.pages[0].firstIndex { $0.text.hasPrefix("CH Payment") })
        pdf.pages[0][row].text = "Перевод Карта: ........9876"
        let statement = try parse(pdf)
        #expect(statement.rows.contains { $0.description == "Перевод Карта: ........9876" })
        #expect(statement.accountHint.maskedNumber == (header ? "4321" : nil))
        #expect(statement.accountKey(for: BankParsersBY.priorbank)?.digits == (header ? "4321" : nil))
    }

    @Test("Отдельная строка с картой после начала операций не заменяет отсутствующую шапку")
    func cardBelowHeader() throws {
        var pdf = Self.statement()
        pdf.pages[0].removeAll { $0.text.hasPrefix("Карта:") }
        pdf.text("Карта: ........4321", x: 56, y: 126)
        let statement = try parse(pdf)
        #expect(statement.accountHint.maskedNumber == nil && statement.rows.count == 6)
    }

    @Test("Перенос детали перевода в колонке описания не скрывает карту из шапки")
    func cardInContinuation() throws {
        var pdf = Self.statement()
        pdf.text("Карта: ........9876", x: 154, y: 100)
        let statement = try parse(pdf)
        #expect(statement.accountHint.maskedNumber == "4321")
        #expect(statement.rows.last?.description.hasSuffix("Карта: ........9876") == true)
    }

    @Test("Два поля карты в шапке не дают ключ даже при разном выравнивании")
    func twoCardsInHeader() throws {
        var pdf = Self.statement()
        pdf.pages[0].append(.init(text: "Карта: ........4321", x: 65, y: 126))
        let statement = try parse(pdf)
        #expect(statement.rows.count == 6 && statement.accountHint.maskedNumber == nil)
    }

    @Test("Две карты в контракте не определяют одну маску, даже при совпадающем окончании",
          arguments: ["4321", "9876"])
    func multipleCards(digits: String) throws {
        var pdf = Self.statement()
        pdf.text("Карта: ........\(digits)", x: 56, y: 126)
        let statement = try parse(pdf)
        #expect(statement.rows.count == 6)
        #expect(statement.accountHint.source == .card && statement.accountHint.maskedNumber == nil)
        #expect(statement.accountKey(for: BankParsersBY.priorbank) == nil)
    }

    @Test("Операция в другой валюте: сумма в валюте счёта и исходная сумма со знаком")
    func foreignCurrency() throws {
        let row = try #require(try parse(Self.statement()).rows.first { $0.description.contains("ALMATY") })
        #expect(row.amount == Money(minorUnits: -1_361, currency: .byn))
        #expect(row.originalAmount == Money(minorUnits: -192_000, currency: Currency(code: "KZT")))
    }

    @Test("Дата и время операции по Минску; 00:00:00 значит, что банк время не дал")
    func dates() throws {
        let rows = try parse(Self.statement()).rows
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Minsk"))
        let p2p = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: rows[2].bookedAt)
        #expect(p2p == DateComponents(year: 2026, month: 10, day: 29, hour: 14, minute: 44, second: 45))
        #expect(rows[2].postedAt == calendar.date(from: DateComponents(year: 2026, month: 10, day: 29)))
        #expect(rows[3].bookedAt == calendar.date(from: DateComponents(year: 2026, month: 10, day: 29)))
        #expect(rows[3].postedAt == calendar.date(from: DateComponents(year: 2026, month: 10, day: 30)))
    }

    @Test("Гашение долга и заблокированные суммы не импортируются, баланс сходится")
    func skippedRowsAndBalance() throws {
        let warnings = try parse(Self.statement()).warnings.map(\.message)
        #expect(warnings.contains { $0.hasPrefix("Гашение основного долга") })
        #expect(warnings.contains { $0.hasPrefix("Заблокированные суммы не импортированы (1)") })
        #expect(!warnings.contains { $0.hasPrefix("Сумма операций не сходится") })
    }

    @Test("Если баланс не сходится, парсер предупреждает")
    func balanceMismatch() throws {
        var pdf = Self.statement()
        pdf.text("01.10.2026 00:00:00", x: 56, y: 101)
        pdf.text("Retail BLR MINSK EXTRA", x: 154, y: 101)
        pdf.text("-1.00", x: 487, y: 101, .right)
        pdf.text("BYN", x: 515, y: 101)
        pdf.text("01.10.2026", x: 572, y: 101)
        pdf.text("0.00", x: 653, y: 101, .right)
        pdf.text("-1.00", x: 735, y: 101, .right)
        let warnings = try parse(pdf).warnings.map(\.message)
        #expect(warnings.contains { $0.hasPrefix("Сумма операций не сходится") })
    }

    @Test("Валютный счёт: обороты в валюте счёта")
    func usdAccount() throws {
        let statement = try parse(Self.statement(currency: "USD"))
        #expect(statement.accountHint.currency == .usd)
        let kzt = try #require(statement.rows.first { $0.description.contains("ALMATY") })
        #expect(kzt.amount.currency == .usd)
        #expect(kzt.originalAmount?.currency == Currency(code: "KZT"))
    }

    @Test("Чужие выписки парсер не забирает")
    func lowConfidenceForOthers() throws {
        var pdf = PDFFixture()
        pdf.text("Выписка по счету", x: 20, y: 20)
        pdf.text("07.10.2026 Оплата товаров -5.00 BYN", x: 20, y: 40)
        let document = try PDFStatementReader.document(from: pdf.data(), fileName: "other.pdf")
        #expect(PriorbankParser().confidence(for: document) < 0.5)
    }

    /// Строка операции в том же месте, что и в `statement()`: для дополнительных случаев.
    private static func extraRow(
        _ pdf: inout PDFFixture, y: CGFloat, operation: String, amount: String, currency: String = "BYN",
        commission: String = "0.00", turnover: String
    ) {
        pdf.text("01.10.2026 10:00:00", x: 56, y: y)
        pdf.text(operation, x: 154, y: y)
        pdf.text(amount, x: 487, y: y, .right)
        pdf.text(currency, x: 515, y: y)
        pdf.text("01.10.2026", x: 572, y: y)
        pdf.text(commission, x: 653, y: y, .right)
        pdf.text(turnover, x: 735, y: y, .right)
    }

    @Test("Ненулевая комиссия: предупреждение по операции")
    func commission() throws {
        var pdf = Self.statement()
        Self.extraRow(&pdf, y: 101, operation: "Retail BLR MINSK ATM", amount: "-100.00", commission: "-1.50", turnover: "-101.50")
        let statement = try parse(pdf)
        #expect(statement.rows.count == 7)
        #expect(statement.warnings.contains { $0.message.hasPrefix("Комиссия/Money-back -1.5") && $0.line != nil })
    }

    @Test("При пустом блоке BYN предупреждение указывает один пропущенный платёж в USD")
    func emptyFirstCurrency() throws {
        var pdf = PDFFixture()
        pdf.text("prior.by Выписка по контракту", x: 56, y: 40)
        pdf.text("Валюта счета: BYN Начальный баланс: 0.00", x: 56, y: 60)
        pdf.text("Всего в данной валюте Зачислено Списано Комиссия/Money-back Конечный баланс", x: 56, y: 80)
        pdf.text("0.00 0.00 0.00 0.00", x: 56, y: 92)
        pdf.text("Валюта счета: USD Начальный баланс: 10.00", x: 56, y: 112)
        pdf.text("Операции по ........4321", x: 56, y: 132)
        pdf.text("Обороты", x: 700, y: 132)
        Self.extraRow(&pdf, y: 152, operation: "Retail TEST", amount: "-5.00", currency: "USD", turnover: "-5.00")

        let statement = try parse(pdf)
        #expect(statement.accountHint.currency == .byn)
        #expect(statement.rows.isEmpty)
        let warning = try #require(statement.warnings.first)
        #expect(warning.reason == .otherCurrencies(selected: "BYN", skippedCount: 1, skipped: ["USD"]))
        #expect(warning.localizedMessage().contains("для импорта выбран блок BYN, пропущено 1 в USD"))
    }

    @Test("Сверенные обороты контракта учитывают комиссию, но не блокировки, основной долг и другой счёт")
    func contractOpeningBalance() throws {
        var pdf = Self.statement(totals: "2 588.00 3 547.11 1.50 39.39")
        Self.extraRow(&pdf, y: 101, operation: "Retail BLR MINSK SHOP", amount: "-10.00",
                      commission: "-1.50", turnover: "-11.50")
        pdf.text("Валюта счета: USD Начальный баланс: 10.00", x: 56, y: 300)
        Self.extraRow(&pdf, y: 340, operation: "Retail USA SHOP", amount: "-5.00", currency: "USD", turnover: "-5.00")
        let statement = try parse(pdf)
        let reasons = Set(statement.warnings.map(\.reason))
        try #require(reasons == [
            .commission(amount: -1.50, description: "Retail BLR MINSK SHOP"), .principalRepayment,
            .blockedAmounts(count: 1, periodEnd: statement.period?.end),
            .otherCurrencies(selected: "BYN", skippedCount: 1, skipped: ["USD"])
        ])
        let account = Account(name: "Карта", kind: .card, currency: .byn, bankID: BankParsersBY.priorbank.id)
        let plan = ImportPlanner.plan(
            statement: statement, bank: BankParsersBY.priorbank, account: account, isNewAccount: false,
            existingFingerprints: [], existingAccounts: [account], earliestTransactionDate: nil,
            recentTransactions: [], walletName: "Наличные"
        )
        #expect(plan.updatesOpeningBalance && plan.account.openingBalance.minorUnits == 100_000)
        let balance = plan.newTransactions.reduce(plan.account.openingBalance.minorUnits) { $0 + $1.amount.minorUnits }
        #expect(balance == 3_939)
    }

    /// Зачисление 10 BYN за вычетом комиссии и покупка на 20 BYN с возвратом.
    /// У покупки указана исходная сумма в USD без знака.
    private static func adjustedContract(totals: String, opening: String = "1 000.00") -> PDFFixture {
        var pdf = statement(opening: opening, totals: totals)
        extraRow(&pdf, y: 101, operation: "Перевод", amount: "10.00", commission: "-1.50", turnover: "8.50")
        extraRow(&pdf, y: 113, operation: "Магазин", amount: "5.00", currency: "USD",
                 commission: "+0.50", turnover: "-19.50")
        return pdf
    }

    @Test("Приход и расход сверяются до комиссии и возврата, в историю попадает оборот со знаком",
          arguments: ["2 598.00 3 557.11 1.00 39.89", "+ 2 598.00 - 3 557.11 - 1.00 39.89"])
    func signedContractTotals(_ totals: String) throws {
        let statement = try parse(Self.adjustedContract(totals: totals))
        #expect(statement.rows.suffix(2).map(\.amount.minorUnits) == [850, -1_950])
        #expect(statement.rows.last?.originalAmount == Money(minorUnits: -500, currency: .usd))
        #expect(Set(statement.warnings.map(\.reason)) == [
            .commission(amount: -1.50, description: "Перевод"), .commission(amount: 0.50, description: "Магазин"),
            .principalRepayment, .blockedAmounts(count: 1, periodEnd: statement.period?.end)
        ])
    }

    @Test("Расхождение даже одной колонки запрещает предложение при пересечении с прежней партией",
          arguments: ["credit", "debit", "commission", "both", "noOpening"])
    func contractTurnoverMismatch(_ variant: String) throws {
        let credit = variant == "credit" || variant == "both" || variant == "noOpening"
        let debit = variant == "debit" || variant == "both"
        let fee = variant == "commission"
        let totals = [credit ? "2598.01" : "2598.00", debit ? "3557.12" : "3557.11",
                      fee ? "1.01" : "1.00", "39.89"].joined(separator: " ")
        let statement = try parse(Self.adjustedContract(
            totals: totals, opening: variant == "noOpening" ? "" : "1 000.00"
        ))
        let mismatch: ParseWarning.Reason = fee ? .commissionMismatch(expected: Decimal(101) / 100, actual: 1) : .creditsMismatch(
            credited: Decimal(credit ? 259_801 : 259_800) / 100, debited: Decimal(debit ? 355_712 : 355_711) / 100,
            actualCredit: 2_598, actualDebit: Decimal(355_711) / 100
        )
        #expect(statement.warnings.contains(ParseWarning(reason: mismatch)))
        let account = Account(name: "Карта", kind: .card, currency: .byn, bankID: BankParsersBY.priorbank.id)
        let plan = ImportPlanner.plan(
            statement: statement, bank: BankParsersBY.priorbank, account: account, isNewAccount: false,
            existingFingerprints: [], existingAccounts: [account], earliestTransactionDate: statement.period?.start,
            recentTransactions: [], walletName: "Наличные"
        )
        #expect(plan.proposedOpeningBalance == nil && !plan.updatesOpeningBalance && plan.accountsToSave.isEmpty)
    }

    @Test("Нечитаемая комиссия не превращается в ноль и не меняет проведённую сумму")
    func unreadableContractCommission() throws {
        var pdf = Self.statement(totals: "2 588.00 3 547.11 1.50 39.39")
        Self.extraRow(&pdf, y: 101, operation: "Магазин", amount: "-10.00", commission: "?", turnover: "-11.50")
        let statement = try parse(pdf)
        #expect(statement.rows.last?.amount.minorUnits == -1_150)
        #expect(statement.warnings.contains { $0.reason == .unreadableAmount && $0.line != nil })
        #expect(!statement.warnings.contains { if case .creditsMismatch = $0.reason { true } else { false } })
    }

    @Test("Вторая валюта счёта в контракте не смешивается с первой")
    func secondAccountCurrency() throws {
        var pdf = Self.statement()
        pdf.text("Валюта счета: USD Начальный баланс: 10.00", x: 56, y: 300)
        pdf.text("Операции по ........4321", x: 56, y: 320)
        Self.extraRow(&pdf, y: 340, operation: "Retail USA NEW YORK SHOP", amount: "-5.00", currency: "USD", turnover: "-5.00")
        pdf.text("Всего в данной валюте Зачислено Списано Комиссия/Money-back Конечный баланс", x: 56, y: 360)
        pdf.text("0.00 5.00 0.00 5.00", x: 56, y: 372)

        let statement = try parse(pdf)
        #expect(statement.accountHint.currency == .byn)
        #expect(statement.rows.count == 6)
        #expect(statement.rows.allSatisfy { $0.amount.currency == .byn })
        #expect(statement.closingBalance == Money(minorUnits: 5_089, currency: .byn))
        let messages = statement.warnings.map(\.message)
        #expect(messages.contains { $0.contains("пропущено 1 в USD") })
        #expect(!messages.contains { $0.hasPrefix("Сумма операций не сходится") })
    }

    @Test("Перенесённая строка описания приклеивается к операции")
    func wrappedDescription() throws {
        var pdf = Self.statement()
        Self.extraRow(&pdf, y: 101, operation: "Retail BLR MINSK", amount: "0.00", turnover: "0.00")
        pdf.text("SHOP \"VERY LONG NAME\"", x: 154, y: 110)
        let rows = try parse(pdf).rows
        #expect(rows.last?.description == "Retail BLR MINSK SHOP \"VERY LONG NAME\"")
        #expect(rows.dropLast().map(\.description).allSatisfy { !$0.contains("VERY LONG") })
    }

    @Test("Итоги от 1000 без разделителя разрядов")
    func totalsWithoutSeparators() throws {
        let statement = try parse(Self.statement(opening: "2 000.00", totals: "2588.00 3537.11 0.00 1050.89"))
        #expect(statement.closingBalance == Money(minorUnits: 105_089, currency: .byn))
        #expect(!statement.warnings.contains { $0.message.hasPrefix("Сумма операций не сходится") })
    }
}
