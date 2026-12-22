import Domain
import Foundation
import StatementImport

/// Приорбанк: «Выписка по контракту» из интернет-банка, PDF (экспорт из Word).
/// «Выписку по счету» (другой документ, по текущему счёту за любой период) разбирает
/// `PriorbankAccountStatement`: в списке банков это тот же Приорбанк.
///
/// Строка операции: дата и время, операция (тип, страна, город, мерчант), сумма и валюта операции,
/// дата проведения, комиссия, обороты в валюте счёта. Текст в PDF чистый, поэтому строки
/// разбираются по просветам между ячейками, без поиска колонок.
/// Раздел «Заблокированные суммы» не импортируется: эти операции придут проведёнными в следующей выписке.
/// «Гашение основного долга» тоже: банк показывает его в контракте, но не включает в обороты и баланс.
public struct PriorbankParser: StatementParser {
    public let id: ParserID = "by.priorbank.pdf"
    public let bank = BankParsersBY.priorbank
    public let formats: Set<StatementFormat> = [.pdf]

    /// Просвет между ячейками строки: шире пробела между словами, уже расстояния между колонками.
    private let cellGap: CGFloat = 6

    public init() {}

    public func confidence(for document: StatementDocument) -> Double {
        guard case let .layout(layout) = document.content else { return 0 }
        let text = layout.text
        var score = 0.0
        if text.contains("prior.by") { score += 0.6 }
        if text.contains("Выписка по контракту") { score += 0.3 }
        if text.contains("Обороты") { score += 0.1 }
        return max(min(score, 1), PriorbankAccountStatement.confidence(text: text))
    }

    /// В контракте берём только одну явно сокращённую карту. Несколько карт, даже с
    /// одинаковым окончанием, не дают оснований запомнить весь файл за одной из них.
    /// Сверяем зачисления, списания и комиссию по итогам выбранной валюты.
    /// Даже при верном конечном остатке расхождение делает выписку неполной
    /// для замены начального остатка. Суммы операций остаются с учётом комиссии.
    public func parse(_ document: StatementDocument) throws(ParseError) -> ParsedStatement {
        guard case let .layout(layout) = document.content else { throw .unsupportedFormat }
        if PriorbankAccountStatement.matches(layout.text) {
            return try PriorbankAccountStatement.parse(layout)
        }
        let lines = layout.lines

        // В контракте может быть несколько счетов в разных валютах, у каждого свой блок
        // «Валюта счета: … Начальный баланс: …» и свои итоги. Импортируем блок первой валюты.
        var accountCurrency: Currency?
        var contractCurrency: Currency?
        var otherCurrencies: [String] = []
        var otherCurrencyRows = 0
        var inOtherCurrency = false
        let cardNumber = Self.cardNumber(in: layout)
        var period: DateInterval?
        var opening: Decimal?
        var totals: ContractTotals?
        var drafts: [(line: Int, row: Draft)] = []
        var warnings: [ParseWarning] = []
        var blockedCount = 0
        var inBlockedSection = false
        // Последняя строка операции: к ней приклеиваются перенесённые строки описания.
        var lastRow: (number: Int, frame: CGRect, description: ClosedRange<CGFloat>)?

        for (index, line) in lines.enumerated() {
            let text = line.text
            if contractCurrency == nil, let match = text.firstMatch(of: /Валюта контракта ([A-Z]{3})/) {
                contractCurrency = Currency(code: String(match.1))
            }
            if let match = text.firstMatch(of: /Валюта счета: ([A-Z]{3})/) {
                let code = String(match.1)
                if accountCurrency == nil { accountCurrency = Currency(code: code) }
                inOtherCurrency = code != accountCurrency?.code
                if inOtherCurrency, !otherCurrencies.contains(code) { otherCurrencies.append(code) }
                inBlockedSection = false
            }
            if period == nil, let match = text.firstMatch(of: /Период выписки (\d{2}\.\d{2}\.\d{4}) - (\d{2}\.\d{2}\.\d{4})/),
               let start = BYDate.date(String(match.1)), let end = BYDate.date(String(match.2)) {
                period = DateInterval(start: start, end: end.addingTimeInterval(86_399))
            }
            if opening == nil, !inOtherCurrency, let caption = text.range(of: "Начальный баланс:") {
                let amounts = try StatementAmount.priorColumns(String(text[caption.upperBound...]))
                if amounts.count == 1 { opening = amounts[0] }
            }
            if text.hasPrefix("Всего в данной валюте"), !inOtherCurrency, totals == nil, index + 1 < lines.count {
                totals = try ContractTotals(StatementAmount.priorColumns(lines[index + 1].text))
            }
            if text.hasPrefix("Заблокированные суммы") {
                inBlockedSection = true
                lastRow = nil
                continue
            }
            if text.hasPrefix("Операции по") {
                inBlockedSection = false
            }

            let segments = line.segmentWords(minGap: cellGap)
            let texts = segments.map { $0.map(\.text).joined(separator: " ") }
            guard let first = texts.first, first.firstMatch(of: /^\d{2}\.\d{2}\.\d{4} \d{2}:\d{2}/) != nil else {
                if let last = lastRow, drafts.last?.line == last.number,
                   Self.isContinuation(line.frame, below: last.frame, description: last.description) {
                    drafts[drafts.count - 1].row.description += " " + text
                    lastRow?.frame = line.frame
                } else {
                    lastRow = nil
                }
                continue
            }
            lastRow = nil
            if inOtherCurrency {
                otherCurrencyRows += 1
                continue
            }
            if inBlockedSection {
                blockedCount += 1
                continue
            }
            if texts.count > 1, texts[1].hasPrefix("Гашение основного долга") {
                warnings.append(ParseWarning(line: index + 1, reason: .principalRepayment))
                continue
            }
            guard let bookedAt = BYDate.dateTime(first), texts.count >= 6,
                  let draft = Self.draft(from: texts, bookedAt: bookedAt) else {
                warnings.append(ParseWarning(line: index + 1, reason: .unreadableRow(text)))
                continue
            }
            if let commission = draft.commission, commission != 0 {
                warnings.append(ParseWarning(
                    line: index + 1, reason: .commission(amount: commission, description: draft.description)
                ))
            }
            drafts.append((index + 1, draft))
            // Описание — ячейки между датой и пятью последними колонками; перенос должен лечь в те же границы.
            let descriptionWords = segments.dropFirst().dropLast(5).flatMap { $0 }
            if let minX = descriptionWords.map(\.frame.minX).min(),
               let amountMinX = segments.dropLast(4).last?.map(\.frame.minX).min() {
                lastRow = (index + 1, line.frame, minX...amountMinX)
            }
        }

        guard let accountCurrency = accountCurrency ?? contractCurrency else { throw .missingColumn("Валюта счета") }
        if !otherCurrencies.isEmpty {
            warnings.append(ParseWarning(reason: .otherCurrencies(
                selected: accountCurrency.code, skippedCount: otherCurrencyRows, skipped: otherCurrencies
            )))
        }

        var rows: [ParsedRow] = []
        for (_, draft) in drafts {
            rows.append(try draft.row(accountCurrency: accountCurrency))
        }

        if layout.uncertainWords > 0 {
            warnings.append(ParseWarning(reason: .uncertainText(words: layout.uncertainWords)))
        }
        if blockedCount > 0 {
            warnings.append(BankParsersBY.pendingWarning(count: blockedCount, periodEnd: period?.end))
        }
        if let totals {
            warnings += totals.checkTurnovers(drafts)
        }
        let closing = totals?.closing
        if let opening, let closing {
            let total = rows.reduce(opening) { $0 + $1.amount.decimalValue }
            if total != closing {
                warnings.append(ParseWarning(reason: .balanceMismatch(expected: closing, actual: total)))
            }
        } else {
            warnings.append(BankParsersBY.noCheckWarning)
        }

        return ParsedStatement(
            accountHint: AccountHint(maskedNumber: cardNumber, currency: accountCurrency, source: .card),
            period: period,
            openingBalance: try StatementAmount.balance(opening, currency: accountCurrency),
            closingBalance: try StatementAmount.balance(closing, currency: accountCurrency),
            rows: rows,
            warnings: warnings
        )
    }

    /// Извлекаем номер только из шапки первой страницы. Перевод может содержать
    /// «Карта:» в описании, в том числе на отдельной строке в колонке операции.
    /// Второй заголовок карты на том же поле документа делает выбор неоднозначным.
    private static func cardNumber(in layout: TextLayout) -> String? {
        guard let page = layout.pages.first else { return nil }
        let header = page.lines.prefix { line in
            let text = line.text
            return !text.hasPrefix("Операции по") && !text.hasPrefix("Заблокированные суммы")
                && !text.contains("Дата транзакции") && !text.hasPrefix("Всего ")
                && !text.contains(/^\d{2}\.\d{2}\.\d{4} \d{2}:\d{2}/)
        }
        let text = header.map(\.text).joined(separator: "\n")
        guard text.contains("Выписка по контракту"), text.matches(of: /Карта:/).count == 1,
              let match = text.firstMatch(of: /Карта: \.+([0-9]{4})(?=\s|$)/),
              let label = header.lazy.flatMap(\.words).first(where: { $0.text == "Карта:" }) else { return nil }
        // Дальше проверяем только наличие ещё одного заголовка в той же колонке.
        // В описании перевода строка начинается правее, под колонкой «Операция».
        for (index, page) in layout.pages.enumerated() {
            let body = page.lines.dropFirst(index == 0 ? header.count : 0)
            if body.contains(where: { line in
                guard let first = line.words.first, first.text == "Карта:" else { return false }
                return first.frame.minX < label.frame.maxX && label.frame.minX < first.frame.maxX
            }) { return nil }
        }
        return String(match.1)
    }

    /// Итоги всего счёта в одной валюте. Промежуточные итоги по контракту,
    /// блокировки и движения по другим валютным счетам в сверку не входят.
    private struct ContractTotals {
        let credited: Decimal
        let debited: Decimal
        let commission: Decimal
        let closing: Decimal

        /// Без четвёртой колонки последнее число может оказаться комиссией.
        /// В итогах списания и комиссия могут быть показаны без минуса.
        init?(_ columns: [Decimal]) {
            guard columns.count == 4 else { return nil }
            credited = columns[0]
            debited = abs(columns[1])
            commission = abs(columns[2])
            closing = columns[3]
        }

        /// В строке «Обороты» комиссия уже удержана, а возврат уже зачислен.
        /// Сначала вычитаем поправку со знаком, затем разделяем приход и расход.
        /// В валюте покупки сумма может отличаться и даже не иметь знака.
        func checkTurnovers(_ drafts: [(line: Int, row: Draft)]) -> [ParseWarning] {
            var credit: Decimal = 0
            var debit: Decimal = 0
            var fees: Decimal = 0
            for (line, draft) in drafts {
                guard let adjustment = draft.commission else {
                    return [ParseWarning(line: line, reason: .unreadableAmount)]
                }
                let principal = draft.accountAmount - adjustment
                credit += max(principal, 0)
                debit -= min(principal, 0)
                fees += adjustment
            }
            var warnings: [ParseWarning] = []
            if credit != credited || debit != debited {
                warnings.append(ParseWarning(reason: .creditsMismatch(
                    credited: credited, debited: debited, actualCredit: credit, actualDebit: debit
                )))
            }
            // Комиссии и возвраты взаимно уменьшают итог. Модуль берём только после суммирования.
            if abs(fees) != commission {
                warnings.append(ParseWarning(reason: .commissionMismatch(expected: commission, actual: abs(fees))))
            }
            return warnings
        }
    }

    // MARK: - Строка операции

    private struct Draft {
        var bookedAt: Date
        var postedAt: Date
        var description: String
        var amount: Decimal
        var currency: Currency
        var accountAmount: Decimal
        var commission: Decimal?

        func row(accountCurrency: Currency) throws(ParseError) -> ParsedRow {
            let signed = try StatementAmount.checked(accountAmount, currency: accountCurrency)
            var original: Money?
            if currency != accountCurrency {
                // Сумма операции в выписке бывает без знака (гашение долга), знак берём из оборотов.
                let magnitude = abs(amount)
                original = try StatementAmount.checked(signed.isNegative ? -magnitude : magnitude, currency: currency)
            }
            return ParsedRow(
                bookedAt: bookedAt, postedAt: postedAt, amount: signed, originalAmount: original, description: description
            )
        }
    }

    /// `[дата время] [операция…] [сумма] [валюта] [дата проведения] [комиссия] [обороты]`
    private static func draft(from segments: [String], bookedAt: Date) -> Draft? {
        let tail = segments.suffix(5)
        let values = Array(tail)
        guard values[1].wholeMatch(of: /[A-Z]{3}/) != nil,
              let postedAt = BYDate.date(values[2]),
              let amount = AmountParser.decimal(from: values[0]),
              let accountAmount = AmountParser.decimal(from: values[4])
        else { return nil }
        let description = segments.dropFirst().dropLast(5).joined(separator: " ")
        return Draft(
            bookedAt: bookedAt,
            postedAt: postedAt,
            description: description,
            amount: amount,
            currency: Currency(code: values[1]),
            accountAmount: accountAmount,
            commission: AmountParser.decimal(from: values[3])
        )
    }

    /// Перенесённая строка описания: сразу под строкой операции, в границах колонки «Операция».
    private static func isContinuation(_ frame: CGRect, below previous: CGRect, description: ClosedRange<CGFloat>) -> Bool {
        let gap = frame.minY - previous.maxY
        return gap >= -1 && gap < previous.height
            && frame.minX >= description.lowerBound - 2
            && frame.maxX <= description.upperBound
    }
}
