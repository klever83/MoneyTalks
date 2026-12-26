import Domain
import Foundation
import StatementImport

/// Беларусбанк: «Выписка по счету» из мобильного приложения, PDF (iText).
///
/// Таблица из 11 колонок: номер карты, дата и время совершения, дата и время отражения,
/// наименование операции, место, валюта операции, «Приход»/«Расход», сумма в валюте операции,
/// сумма в валюте счёта, остаток после операции, MCC. Ячейки многострочные и выровнены по центру,
/// а текст в PDF записан по колонкам, поэтому таблица собирается по координатам (`TableExtractor`).
/// Границы колонок берутся по шапке таблицы.
public struct BelarusbankParser: StatementParser {
    public let id: ParserID = "by.belarusbank.pdf"
    public let bank = BankParsersBY.belarusbank
    public let formats: Set<StatementFormat> = [.pdf]

    enum Column: Int, CaseIterable {
        case card, performedAt, postedAt, name, place, currency, direction, amount, accountAmount, balance, mcc
    }

    public init() {}

    public func confidence(for document: StatementDocument) -> Double {
        guard case let .layout(layout) = document.content else { return 0 }
        let text = layout.text
        var score = 0.0
        // BIC Беларусбанка AKBBBY2X входит в IBAN счёта.
        if text.contains(/IBAN: BY\d{2}AKBB/) { score += 0.6 }
        if text.contains("Регистрационный номер приложения") { score += 0.2 }
        if text.contains("Выписка по счету") { score += 0.1 }
        if text.contains("МСС") { score += 0.1 }
        return min(score, 1)
    }

    public func parse(_ document: StatementDocument) throws(ParseError) -> ParsedStatement {
        guard case let .layout(layout) = document.content else { throw .unsupportedFormat }
        let lines = layout.lines

        var accountCurrency: Currency?
        var period: DateInterval?
        var opening: Decimal?
        var closing: Decimal?
        for line in lines {
            let text = line.text
            if let match = text.firstMatch(of: /^Валюта счета: ([A-Z]{3})/) {
                accountCurrency = Currency(code: String(match.1))
            }
            if let match = text.firstMatch(of: /за период (\d{2}\.\d{2}\.\d{4}) - (\d{2}\.\d{2}\.\d{4})/),
               let start = BYDate.date(String(match.1)), let end = BYDate.date(String(match.2)) {
                period = DateInterval(start: start, end: end.addingTimeInterval(86_399))
            }
            if let match = text.wholeMatch(of: /Остаток на начало периода: (-?[\d ]+[.,]\d{2})(?: [A-Z]{3})?/) {
                opening = StatementAmount.decimal(String(match.1))
            }
            if let match = text.wholeMatch(of: /Остаток на конец периода: (-?[\d ]+[.,]\d{2})(?: [A-Z]{3})?/) {
                closing = StatementAmount.decimal(String(match.1))
            }
        }
        guard let accountCurrency else { throw .missingColumn("Валюта счета") }

        // Шапка таблицы: от строки «Дата» до строки «по счету». Слова шапки стоят строго
        // в своих колонках, поэтому по ним видно, сколько колонок и где они примерно.
        guard let headerStart = lines.firstIndex(where: { $0.text == "Дата" }),
              let headerEnd = lines[headerStart...].firstIndex(where: { $0.text == "по счету" })
        else { throw .missingTableHeader }
        let headerLines = Array(lines[headerStart...headerEnd])
        let headerBoundaries = TableExtractor.columnBoundaries(for: headerLines)
        guard headerBoundaries.count == Column.allCases.count - 1 else { throw .missingTableColumns }

        // Номер у нижнего поля не входит в последнюю операцию и не задаёт
        // границы колонок. Для проверки соседства сохраняем исходный лист.
        let pages = layout.pages.map { page in
            let footer = PagedStatementTable.PrintedNumber(page) == nil ? nil : page.lines.last
            // Дробь вплотную под временем может быть последней строкой «Места».
            let above = page.lines.dropLast().last?.frame ?? .zero
            return TableExtractor.tableLines(
                in: TextLayout(pages: [page]),
                isHeader: { $0.text == "по счету" },
                isFooter: {
                    $0 == footer && $0.frame.minY >= page.size.height * 0.95
                        && $0.frame.minY - above.maxY >= above.height
                }
            )
        }
        // Шапка центрирована и уже данных: длинное «Место» может перейти середину просвета шапки
        // и уехать в «Валюту». Поэтому точные границы — по просветам в данных, если они дают те же
        // колонки, что и шапка (пустая во всей выписке колонка, например, их не даст); иначе по шапке.
        // Порог 3 pt: шире пробела в номере карты (~2 pt), уже самого узкого отступа колонок (~5 pt).
        let fromData = TableExtractor.columnBoundaries(for: pages.flatMap { $0 }, minGap: 3)
        // Граница из данных должна лежать между соседними границами шапки: тогда колонки те же.
        let sameColumns = fromData.count == headerBoundaries.count && fromData.indices.allSatisfy { index in
            (index == 0 || fromData[index] > headerBoundaries[index - 1])
                && (index == fromData.count - 1 || fromData[index] < headerBoundaries[index + 1])
        }
        let boundaries = sameColumns ? fromData : headerBoundaries
        var table = PagedStatementTable(
            descriptionColumn: Column.place.rawValue, centerColumn: Column.direction.rawValue,
            amountColumns: [Column.amount.rawValue, Column.accountAmount.rawValue]
        )
        var priorDescriptions: [Int: String] = [:]
        let missing = Self.readPages(
            pages, layout: layout, boundaries: boundaries, into: &table, priorDescriptions: &priorDescriptions
        )

        var rows: [ParsedRow] = []
        var warnings = table.warnings
        var card: String?
        for (index, cells) in table.rows.enumerated() {
            guard !table.uncertainAmountRows.contains(index) else { continue }
            func cell(_ column: Column) -> String { cells[column.rawValue] }
            guard let bookedAt = BYDate.dateTime(cell(.performedAt)),
                  let magnitude = StatementAmount.wrappedDecimal(cell(.accountAmount)),
                  cell(.direction) == "Приход" || cell(.direction) == "Расход"
            else {
                warnings.append(ParseWarning(
                    reason: .unreadableTransaction(number: index + 1, details: cells.joined(separator: " | "))
                ))
                continue
            }
            let sign: Decimal = cell(.direction) == "Расход" ? -1 : 1
            if cell(.currency).wholeMatch(of: /[A-Z]{3}/) == nil || cell(.mcc).wholeMatch(of: /\d*/) == nil {
                warnings.append(ParseWarning(
                    reason: .uncertainColumns(number: index + 1, currency: "Валюта", mcc: "МСС")
                ))
            }
            var original: Money?
            let currencyCode = cell(.currency)
            if currencyCode.wholeMatch(of: /[A-Z]{3}/) != nil, currencyCode != accountCurrency.code {
                if let amount = StatementAmount.wrappedDecimal(cell(.amount)) {
                    original = try StatementAmount.checked(sign * abs(amount), currency: Currency(code: currencyCode))
                } else if cell(.amount).contains(where: \.isNumber) {
                    throw .amountOutOfRange
                }
            }
            if card == nil, let match = cell(.card).firstMatch(of: /(\d{4})$/) {
                card = String(match.1)
            }
            let description = [cell(.name), cell(.place)].filter { !$0.isEmpty }.joined(separator: " ")
            rows.append(ParsedRow(
                bookedAt: bookedAt,
                amount: try StatementAmount.checked(sign * abs(magnitude), currency: accountCurrency),
                originalAmount: original,
                description: description,
                mcc: Int(cell(.mcc))
            ))
            rows[rows.count - 1].pageDetail = cell(.place)
            let previous = missing[index]
            rows[rows.count - 1].printedPlace = ParsedRow.PrintedPlace(
                name: cell(.name), detail: cell(.place),
                previous: previous?.printed == cell(.place) ? previous?.full : nil, priorDescription: priorDescriptions[index]
            )
            rows[rows.count - 1].unassignedPageTail = table.unassignedTails[index]
            // При пустом «Месте» продолжение с прошлого листа шло сразу после названия.
            if cell(.place).isEmpty, !cell(.name).isEmpty {
                rows[rows.count - 1].pageDetailPrefix = cell(.name)
            }
            if let previous = table.previousCells[index], let last = rows.indices.last {
                rows[last].previousPageBreaks = previous.boundaries
                rows[last].previousPageDescription = [previous.values[Column.name.rawValue], previous.text]
                    .filter { !$0.isEmpty }.joined(separator: " ")
            }
        }

        if layout.uncertainWords > 0 {
            warnings.append(ParseWarning(reason: .uncertainText(words: layout.uncertainWords)))
        }
        if let opening, let closing {
            let total = rows.reduce(opening) { $0 + $1.amount.decimalValue }
            if total != closing {
                warnings.append(ParseWarning(reason: .balanceMismatch(expected: closing, actual: total)))
            }
        } else {
            warnings.append(BankParsersBY.noCheckWarning)
        }

        return ParsedStatement(
            accountHint: AccountHint(maskedNumber: card, currency: accountCurrency),
            period: period,
            openingBalance: try StatementAmount.balance(opening, currency: accountCurrency),
            closingBalance: try StatementAmount.balance(closing, currency: accountCurrency),
            rows: rows,
            warnings: warnings
        )
    }
}
