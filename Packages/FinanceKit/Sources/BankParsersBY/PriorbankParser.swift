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
        var cardNumber: String?
        var period: DateInterval?
        var opening: Decimal?
        var closing: Decimal?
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
            if cardNumber == nil, let match = text.firstMatch(of: /Карта: \.+(\d{4})/) {
                cardNumber = String(match.1)
            }
            if period == nil, let match = text.firstMatch(of: /Период выписки (\d{2}\.\d{2}\.\d{4}) - (\d{2}\.\d{2}\.\d{4})/),
               let start = BYDate.date(String(match.1)), let end = BYDate.date(String(match.2)) {
                period = DateInterval(start: start, end: end.addingTimeInterval(86_399))
            }
            if opening == nil, !inOtherCurrency, let match = text.firstMatch(of: /Начальный баланс: ([+−-]?[0-9][0-9, ]*\.[0-9]+)/) {
                opening = AmountParser.decimal(from: String(match.1))
            }
            if text.hasPrefix("Всего в данной валюте"), !inOtherCurrency, closing == nil, index + 1 < lines.count {
                // Строка под заголовком итогов: зачислено, списано, комиссия, конечный баланс.
                closing = Self.closingBalance(in: lines[index + 1].text)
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
        // Самопроверка: начальный баланс плюс обороты должен дать конечный.
        if let opening, let closing {
            let total = rows.reduce(opening) { $0 + $1.amount.decimalValue }
            if total != closing {
                warnings.append(ParseWarning(reason: .balanceMismatch(expected: closing, actual: total)))
            }
        }

        return ParsedStatement(
            accountHint: AccountHint(maskedNumber: cardNumber, currency: accountCurrency),
            period: period,
            openingBalance: try StatementAmount.balance(opening, currency: accountCurrency),
            closingBalance: try StatementAmount.balance(closing, currency: accountCurrency),
            rows: rows,
            warnings: warnings
        )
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

    // MARK: - Числа и даты

    /// В последнем столбце стоит остаток. При повреждении числа нельзя подставить
    /// соседнюю комиссию или отрезать дробные знаки до проверки точности.
    private static func closingBalance(in text: String) -> Decimal? {
        guard let match = text.firstMatch(of: /(?:^| )([+−-]?[0-9]+(?:[ ,][0-9]{3})*\.[0-9]+)(?: [A-Z]{3})?$/)
        else { return nil }
        return AmountParser.decimal(from: String(match.1))
    }
}
