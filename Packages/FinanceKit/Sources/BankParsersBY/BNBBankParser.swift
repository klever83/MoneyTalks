import Domain
import Foundation
import StatementImport

/// БНБ-Банк: «Выписка по счёту» из интернет-банка, PDF.
///
/// Первая страница — сводка (период, валюта, карта, остатки и обороты), со второй идёт таблица
/// из девяти колонок с необязательным повтором шапки: дата отображения по счёту, дата и время
/// совершения, тип операции, описание, сумма в валюте операции, сумма в валюте счёта, остаток,
/// город, MCC. Ячейки многострочные и выровнены по верху, суммы со знаком через пробел: `- 11.45 BYN`.
///
/// В выписку попадают и операции, которые банк ещё не обработал («В обработке» вместо даты
/// отображения). Остаток на конец периода их уже учитывает, поэтому они импортируются холдами
/// (`ParsedRow.isPending`): остаток счёта совпадает с банковским, а проведённая операция из
/// следующей выписки заменит холд (`HoldMatcher`).
public struct BNBBankParser: StatementParser {
    public let id: ParserID = "by.bnb.pdf"
    public let bank = BankParsersBY.bnb
    public let formats: Set<StatementFormat> = [.pdf]

    private static let columnCount = 9

    public init() {}

    public func confidence(for document: StatementDocument) -> Double {
        guard case let .layout(layout) = document.content else { return 0 }
        let text = layout.text
        var score = 0.0
        if text.contains("«БНБ-Банк»") { score += 0.5 }
        if text.contains(/BY\d{2}BLNB/) { score += 0.3 }
        if text.contains("Дата и время") && text.contains("отображения по") { score += 0.2 }
        return min(score, 1)
    }

    public func parse(_ document: StatementDocument) throws(ParseError) -> ParsedStatement {
        guard case let .layout(layout) = document.content else { throw .unsupportedFormat }

        var accountCurrency: Currency?
        var period: DateInterval?
        var opening: Decimal?
        var closing: Decimal?
        var card: String?
        for line in layout.lines {
            let text = line.text
            if accountCurrency == nil, let match = text.firstMatch(of: /^Валюта счёта ([A-Z]{3})/) {
                accountCurrency = Currency(code: String(match.1))
            }
            if period == nil, let match = text.firstMatch(of: /^Период (\d{2}\.\d{2}\.\d{4}) - (\d{2}\.\d{2}\.\d{4})/),
               let start = BYDate.date(String(match.1)), let end = BYDate.date(String(match.2)) {
                period = DateInterval(start: start, end: end.addingTimeInterval(86_399))
            }
            // Знак может стоять через пробел, как в таблице: `- 12.00 BYN`.
            if opening == nil, let match = text.firstMatch(of: /^Остаток на начало периода ([+-]?\s?\d[\d ]*(?:\.\d+)?) [A-Z]{3}/) {
                opening = AmountParser.decimal(from: String(match.1))
            }
            if closing == nil, let match = text.firstMatch(of: /^Остаток на конец периода ([+-]?\s?\d[\d ]*(?:\.\d+)?) [A-Z]{3}/) {
                closing = AmountParser.decimal(from: String(match.1))
            }
            if card == nil, let match = text.firstMatch(of: /^Информация о картах \d\*{3} \*{4} \*{4} (\d{4})/) {
                card = String(match.1)
            }
        }
        guard let accountCurrency else { throw .missingColumn("Валюта счёта") }

        func isPageNumber(_ line: TextLine) -> Bool {
            line.text.wholeMatch(of: /\d+\/\d+/) != nil
        }

        var table = PagedStatementTable(descriptionColumn: 3, amountColumns: [4, 5])
        var withoutHeader = Set<Int>()
        var leadingDetails: [Int: String] = [:]
        var warnings: [ParseWarning] = []
        var lastBoundaries: [CGFloat]?
        for (index, page) in layout.pages.enumerated() {
            let header = Self.header(in: page.lines)
            // Номер над таблицей не обрезает данные. После первой операции
            // номер отделяет нижний колонтитул, который не должен менять описание.
            let lines = page.lines[(header?.upperBound ?? 0)...]
            let start = header == nil ? lines.firstIndex { Self.looksLikeOperation($0.text) } : lines.startIndex
            let body = lines[(start ?? lines.endIndex)...].prefix { !isPageNumber($0) }
            if let header {
                let boundaries = TableExtractor.columnBoundaries(for: Array(page.lines[header]), minGap: 4)
                guard boundaries.count == Self.columnCount - 1 else { throw .missingTableHeader }
                lastBoundaries = boundaries
                table.append(Array(body), pageIndex: index, page: page, boundaries: boundaries) { cells in
                    cells[1].firstMatch(of: /^\d{2}\.\d{2}\.\d{4}/) != nil
                }
            } else {
                // На последнем листе может не быть ни даты, ни повторной шапки.
                // Окончание суммы относится к предыдущему листу даже в этом случае.
                let interrupted = lastBoundaries.map {
                    table.interruptedCents(
                        beforeFirstDate: lines[..<(start ?? lines.endIndex)], pageIndex: index,
                        boundaries: $0, skipNextInTable: false
                    )
                } ?? false
                guard let start else {
                    // После последней покупки может остаться только её описание.
                    // Без шапки опираемся на колонки предыдущей таблицы. Служебные
                    // строки и обрыв суммы не принимаем за часть названия.
                    let top = page.size.height * 0.2
                    let tail = lines.drop { $0.frame.minY < top && isPageNumber($0) }
                        .prefix { !isPageNumber($0) }
                    if !interrupted, let boundaries = lastBoundaries, let first = tail.first,
                       first.frame.minY < top,
                       tail.allSatisfy({ table.onlyDescription($0, boundaries: boundaries) }) {
                        table.appendPage([], prefix: Array(tail), body: [], pageIndex: index,
                                         page: page, boundaries: boundaries, previousIncludedPrefix: false)
                    }
                    continue
                }
                let above = Self.linesAbove(start, in: lines, boundaries: lastBoundaries)
                let continuation = try Self.continuation(
                    in: body, above: above, boundaries: lastBoundaries, currency: accountCurrency,
                    table: table, interrupted: interrupted
                )
                if let boundaries = lastBoundaries, !continuation.incomplete {
                    // Ближние строки со знаками и названием уже вошли в проверенные операции.
                    // Хвост предыдущего описания ищем выше них, до первого разрыва в колонке.
                    let prefix = lines[..<above.startIndex].reversed().prefix {
                        table.onlyDescription($0, boundaries: boundaries)
                    }
                    let start = table.rows.count
                    // Вплотную к дате текст уже вошёл в первую операцию.
                    // Для сверки сохраняем только чистую колонку описания.
                    if table.previousRowPage == index - 1, !above.isEmpty,
                       above.allSatisfy({ table.onlyDescription($0, boundaries: boundaries) }) {
                        leadingDetails[start] = above.map(\.text).joined(separator: " ")
                    }
                    withoutHeader.formUnion(start..<(start + continuation.rows.count))
                    table.appendPage(
                        continuation.rows, prefix: Array(prefix.reversed()), body: lines[above.startIndex..<body.endIndex],
                        pageIndex: index, page: page, boundaries: boundaries, previousIncludedPrefix: false
                    )
                } else {
                    table.appendPartial(continuation.rows, pageIndex: index)
                    warnings.append(ParseWarning(reason: .missingHeader(page: index + 1)))
                }
            }
        }

        var rows: [ParsedRow] = []
        warnings += table.warnings
        var pendingDates: [Date] = []
        var lastParsed: Int?
        let purchase = "Безналичная оплата"
        let compactPurchase = purchase.filter { !$0.isWhitespace }
        for (index, cells) in table.rows.enumerated() {
            guard !table.uncertainAmountRows.contains(index) else { continue }
            guard let bookedAt = BYDate.dateTime(cells[1]),
                  let amount = try Self.money(cells[5]), amount.currency == accountCurrency
            else {
                warnings.append(ParseWarning(
                    reason: .unreadableTransaction(number: index + 1, details: cells.joined(separator: " | "))
                ))
                continue
            }
            // Начисления по нулям (капитализация без процентов) в выписке есть, но это не операции.
            guard amount.minorUnits != 0 else { continue }
            let isPending = cells[0].hasPrefix("В обработке")
            if isPending { pendingDates.append(bookedAt) }

            // У покупок оставляем название магазина, у остальных операций важен и тип.
            func prefix(_ type: String) -> String {
                type == purchase ? "" : type
            }
            func description(of values: [String]) -> String {
                let details = values[3]
                guard !details.isEmpty, details != "-" else { return values[2] }
                return [prefix(values[2]), details].filter { !$0.isEmpty }.joined(separator: " ")
            }
            let original = try StatementAmount.money(cells[4], wrapped: true, originalFor: accountCurrency)
            rows.append(ParsedRow(
                bookedAt: bookedAt,
                amount: amount,
                originalAmount: original,
                description: description(of: cells),
                mcc: Int(cells[8]),
                isPending: isPending
            ))
            rows[rows.count - 1].pageDetail = cells[3]
            rows[rows.count - 1].unassignedPageTail = table.unassignedTails[index]
            // Не перескакиваем через пропущенную строку или нулевое начисление.
            if let leading = leadingDetails[index], lastParsed == index - 1 {
                rows[rows.count - 2].nextPagePrefix = leading
                rows[rows.count - 1].leadingPagePrefix = leading
            }
            lastParsed = index
            // Правила отображения и сохранённые ключи остаются прежними.
            // Разрыв слова мог помешать скрыть тип в другой версии выписки.
            if cells[2].filter({ !$0.isWhitespace }) == compactPurchase {
                rows[rows.count - 1].pageOptionalPrefix = purchase
            }
            if cells[3] == "-" || (cells[3].isEmpty && !cells[2].isEmpty) {
                // В пустой колонке раньше мог остаться только хвост прошлой покупки.
                // Если банк печатал прочерк, он также входил в старую деталь.
                rows[rows.count - 1].pageDetailPrefix = prefix(cells[2])
            }
            if let previous = table.previousCells[index], let last = rows.indices.last {
                rows[last].previousPageBreaks = previous.boundaries
                rows[last].previousPageDescription = description(of: previous.values)
                // Без шапки прежний парсер проверял сразу три денежные колонки.
                // С шапкой запятая в сумме покупки не мешала прочитать списание.
                let commaInDetails = previous.values[4].contains(",") || previous.values[6].contains(",")
                rows[last].previouslySkippedAmount = previous.values[5].contains(",")
                    || (withoutHeader.contains(index) && commaInDetails)
            }
        }

        if let earliest = pendingDates.min() {
            // Проведённая операция приходит с датой совершения, то есть внутри этого периода:
            // следующая выписка должна его захватить, иначе холд не заменится.
            warnings.append(ParseWarning(
                reason: .pendingTransactions(count: pendingDates.count, earliest: earliest), isInformational: true
            ))
        }
        if layout.uncertainWords > 0 {
            warnings.append(ParseWarning(reason: .uncertainText(words: layout.uncertainWords)))
        }
        if let opening, let closing {
            let total = rows.map(\.amount).reduce(opening) { $0 + $1.decimalValue }
            if total != closing {
                warnings.append(ParseWarning(reason: .closingMismatch(expected: closing, actual: total)))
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

    private static func looksLikeOperation(_ text: String) -> Bool {
        // Две даты либо статус и дата. Если одна дата потеряна, ищем как минимум
        // две суммы, чтобы не принять дату справки и одиночную сумму за операцию.
        if text.contains(/^(?:В обработке|\d{2}\.\d{2}\.\d{4}(?: [\d:]+)?) \d{2}\.\d{2}\.\d{4}/) { return true }
        return text.contains(/\d{2}\.\d{2}\.\d{4}/)
            && text.matches(of: /(?:^| )[+-]?\d+[.,]\d{2}(?= |$)/).count >= 2
    }

    /// От первой даты идём вверх по соседним строкам. Большой просвет или номер
    /// страницы отделяет служебный текст от многострочной операции.
    private static func linesAbove(
        _ start: Int, in lines: ArraySlice<TextLine>, boundaries: [CGFloat]?
    ) -> ArraySlice<TextLine> {
        let height = lines[start].frame.height
        var top = start
        while top > lines.startIndex {
            let previous = lines[top - 1]
            guard previous.text.wholeMatch(of: /\d+\/\d+/) == nil else { break }
            let gap = lines[top].frame.minY - previous.frame.maxY
            // Знак может быть единственным словом через пустую строку.
            // Отдалённую полную сумму из служебной шапки не присоединяем.
            if gap > height {
                guard let boundaries, gap <= 2 * height,
                      containsSign(previous, boundaries: boundaries) else { break }
            }
            top -= 1
        }
        // Пропускать отдельный знак молча нельзя. При слишком большом
        // расстоянии передаём его на проверку, не меняя знак самой покупки.
        if let boundaries, let sign = lines[..<top].lastIndex(where: { containsSign($0, boundaries: boundaries) }) {
            top = sign
        }
        return lines[top..<start]
    }

    private static func containsSign(_ line: TextLine, boundaries: [CGFloat]) -> Bool {
        // Учитываем и другие тире: неподдерживаемый знак должен привести
        // к предупреждению, а не к положительной сумме.
        TableExtractor.cells(of: line, boundaries: boundaries)[4...5].contains {
            $0.contains(/[+−\p{Pd}]/) && !$0.contains(/\d/)
        }
    }

    /// На странице без шапки ищем признаки операции независимо от координат: при сдвиге
    /// колонок нужно предупредить о пропуске, даже если итоговый остаток сошёлся.
    private static func continuation(
        in lines: ArraySlice<TextLine>, above: ArraySlice<TextLine>, boundaries: [CGFloat]?, currency: Currency,
        table: PagedStatementTable, interrupted: Bool
    ) throws(ParseError) -> (rows: [[String]], incomplete: Bool) {
        guard let boundaries else { return ([], true) }
        // Знаки и начало описания могут занимать разные строки. Цифры с отдельной
        // строки склеивать опасно: «1» и «0.01» дадут «10.01».
        let amounts = above.flatMap { TableExtractor.cells(of: $0, boundaries: boundaries)[4...5] }
        let hasAmount = amounts.contains { $0.contains(/[\d+−\p{Pd}]/) }
        let distantSign = zip(above, above.dropFirst() + lines.prefix(1)).contains { upper, lower in
            lower.frame.minY - upper.frame.maxY > 2 * lower.frame.height
        }
        let skipFirst = interrupted
            || (hasAmount && (distantSign || !amounts.allSatisfy { ["", "-", "−", "+"].contains($0) }))
        let onlyPlace = !above.isEmpty && above.allSatisfy { table.onlyDescription($0, boundaries: boundaries) }
        var body = Array(lines)
        if (hasAmount || onlyPlace) && !skipFirst { body.insert(contentsOf: above, at: 0) }
        func isAnchor(_ cells: [String]) -> Bool {
            looksLikeOperation(cells.filter { !$0.isEmpty }.joined(separator: " "))
        }
        let joined = table.joiningCents(body, boundaries: boundaries, isAnchor: isAnchor)
        let candidates = TableExtractor.rows(joined, boundaries: boundaries, isAnchor: isAnchor)
        // Импортируем только строки, совпадающие с разметкой последней шапки.
        func valid(_ cells: [String]) throws(ParseError) -> Bool {
            // При сдвиге страницы сумма может попасть в соседнюю колонку, а на её
            // место — остаток. Проверяем три денежных поля независимо друг от друга.
            guard let operation = try money(cells[4]), let account = try money(cells[5]),
                  account.currency == currency else { return false }
            let balance = cells[6].filter { !$0.isWhitespace }
            guard try money(balance)?.currency == currency || balance.wholeMatch(of: /[+-]?\d+\.\d{2}/) != nil else {
                return false
            }
            if cells[2] == "Безналичная оплата", operation.currency == currency, operation != account {
                return false
            }
            return (cells[0].hasPrefix("В обработке") || cells[0].contains(/^\d{2}\.\d{2}\.\d{4}/))
                && BYDate.dateTime(cells[1]) != nil && !cells[2].isEmpty
        }
        var rows: [[String]] = []
        for cells in candidates.dropFirst(skipFirst ? 1 : 0) where try valid(cells) {
            rows.append(cells)
        }
        return (rows, rows.isEmpty || rows.count != candidates.count)
    }

    /// Строки шапки таблицы на странице: от строки с «Остаток» до строки, которая начинается со «счёту».
    private static func header(in lines: [TextLine]) -> Range<Int>? {
        guard let end = lines.firstIndex(where: { $0.words.first?.text == "счёту" && $0.words.contains { $0.text == "совершения" } }),
              let start = lines[..<end].lastIndex(where: { line in line.words.contains { $0.text == "Остаток" } })
        else { return nil }
        return start..<(end + 1)
    }

    /// `- 11.45 BYN`, `100.00 BYN`, `- 1 250.00 USD`
    private static func money(_ text: String) throws(ParseError) -> Money? {
        try StatementAmount.money(text, wrapped: true)
    }
}
