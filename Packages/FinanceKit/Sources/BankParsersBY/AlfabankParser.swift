import Domain
import Foundation
import StatementImport

/// Альфа-Банк: «Выписка по операциям, совершенным по банковскому счету» из интернет-банка, PDF (iText).
///
/// Таблица из четырёх колонок: дата, примечание, сумма в валюте счёта, сумма в валюте операции
/// (суммы со знаком и кодом валюты, например `-21.3 BYN`). Примечание многострочное, с рваным
/// правым краем, а дата и суммы выровнены по центру строки, поэтому колонки берутся по шапке,
/// а не по просветам в данных. У карточных операций примечание начинается с даты совершения
/// `ГГГГММДД`; она точнее даты в колонке (это дата отражения по счёту).
public struct AlfabankParser: StatementParser {
    public let id: ParserID = "by.alfabank.pdf"
    public let bank = BankParsersBY.alfabank
    public let formats: Set<StatementFormat> = [.pdf]

    private static let amountHeaderWords: Set<String> = ["Сумма", "в", "валюте", "счета", "операции"]

    public init() {}

    public func confidence(for document: StatementDocument) -> Double {
        guard case let .layout(layout) = document.content else { return 0 }
        let text = layout.text
        var score = 0.0
        if text.contains("\"АЛЬФА-БАНК\"") { score += 0.5 }
        if text.contains(/BY\d{2}ALFA/) { score += 0.3 }
        if text.contains("Выписка по операциям, совершенным по банковскому счету") { score += 0.2 }
        return min(score, 1)
    }

    public func parse(_ document: StatementDocument) throws(ParseError) -> ParsedStatement {
        guard case let .layout(layout) = document.content else { throw .unsupportedFormat }
        let lines = layout.lines

        var accountCurrency: Currency?
        var period: DateInterval?
        var opening: Decimal?
        var closing: Decimal?
        var card: String?
        for line in lines {
            let text = line.text
            if accountCurrency == nil, let match = text.firstMatch(of: /^Валюта счета ([A-Z]{3})/) {
                accountCurrency = Currency(code: String(match.1))
            }
            if period == nil, let match = text.firstMatch(of: /^Период (\d{2}\.\d{2}\.\d{4}) - (\d{2}\.\d{2}\.\d{4})/),
               let start = BYDate.date(String(match.1)), let end = BYDate.date(String(match.2)) {
                period = DateInterval(start: start, end: end.addingTimeInterval(86_399))
            }
            if opening == nil, let match = text.firstMatch(of: /^Баланс на начало периода ([-0-9., ]+) [A-Z]{3}\b/) {
                opening = StatementAmount.decimal(String(match.1))
            }
            if closing == nil, let match = text.firstMatch(of: /^Баланс на конец периода ([-0-9., ]+) [A-Z]{3}\b/) {
                closing = StatementAmount.decimal(String(match.1))
            }
            if card == nil, text.hasPrefix("Привязанные карты"), let match = text.firstMatch(of: /\(\d\*+(\d{4})\)/) {
                card = String(match.1)
            }
        }
        guard let accountCurrency else { throw .missingColumn("Валюта счета") }
        let pages = layout.pages.map { page in
            TableExtractor.tableLines(
                in: TextLayout(pages: [page]),
                isHeader: Self.isHeaderTail,
                isFooter: { $0.text.wholeMatch(of: /\d+ \/ \d+/) != nil }
            ).map(Self.joiningAmounts)
        }
        guard let boundaries = Self.columnBoundaries(lines, table: pages.flatMap({ $0 })) else {
            throw .missingTableHeader
        }
        var table = PagedStatementTable(descriptionColumn: 1, centerColumn: 0)
        for (index, page) in layout.pages.enumerated() {
            table.append(pages[index], pageIndex: index, page: page, boundaries: boundaries) { cells in
                cells[0].wholeMatch(of: /\d{2}\.\d{2}\.\d{4}/) != nil
            }
        }

        var rows: [ParsedRow] = []
        var warnings = table.warnings
        for (index, cells) in table.rows.enumerated() {
            guard let postedAt = BYDate.date(cells[0]),
                  let amount = try StatementAmount.money(cells[2]), amount.currency == accountCurrency
            else {
                warnings.append(ParseWarning(
                    reason: .unreadableTransaction(number: index + 1, details: cells.joined(separator: " | "))
                ))
                continue
            }
            guard let (bookedAt, note) = Self.cardDetails(cells[1], postedAt: postedAt) else {
                warnings.append(ParseWarning(
                    reason: .invalidDate(number: index + 1, value: String(cells[1].prefix(8)))
                ))
                continue
            }
            let original = try StatementAmount.money(cells[3], originalFor: accountCurrency)
            rows.append(ParsedRow(bookedAt: bookedAt, amount: amount, originalAmount: original, description: note))
            rows[rows.count - 1].pageDetail = note
            rows[rows.count - 1].unassignedPageTail = table.unassignedTails[index]
            if note != cells[1] {
                rows[rows.count - 1].pageCard = .original(text: cells[1], postedAt: postedAt)
            } else if cells[1].first?.isNumber == true {
                // Перенос мог разделить и само слово маркера. Одна строка
                // с нового листа иногда уже вошла в ячейку, несколько строк
                // остаются отдельно. Дату проверяем только для предупреждения.
                let full = [cells[1], table.unassignedTails[index]].compactMap { $0 }.joined(separator: " ")
                if let card = Self.cardDetails(full, postedAt: postedAt, checkingBreak: true), card.note != full {
                    rows[rows.count - 1].pageCard = .completed(note: card.note, bookedAt: card.date)
                }
            }
            // Маркер «возврат покупки» мог быть разделён страницами. Старое описание
            // могло распознаться с другой датой, поэтому разбираем обе версии независимо.
            if let previous = table.previousCells[index], let last = rows.indices.last,
               let prior = Self.cardDetails(previous.text, postedAt: postedAt) {
                rows[last].previousPageBreaks = previous.boundaries
                rows[last].previousPageDescription = prior.note
                rows[last].previousPageDate = prior.date
                // Прежний парсер принимал в сумме по счёту только точку.
                // Разделитель в соседней колонке валюты покупки не влиял на импорт.
                rows[last].previouslySkippedAmount = previous.values[2].contains(",")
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

    private static let cardMarkers = [
        "покупка товара", "получение услуг", "выдача наличных", "снятие наличных", "возврат покупки",
    ]
    private static let marker = #"\b(?:"# + cardMarkers.joined(separator: "|") + #")\b"#

    /// Между словами сохраняем разделитель и обе внешние границы маркера.
    /// Пробелы внутри слов допустимы только при проверке прежнего описания.
    private static let wrappedMarker = #"\b(?:"# + cardMarkers.map { phrase in
        phrase.split(separator: " ").map { word in
            word.map(String.init).joined(separator: #"\s*"#)
        }.joined(separator: #"\s+"#)
    }.joined(separator: "|") + #")\b"#

    private static func cardDetails(
        _ text: String, postedAt: Date, checkingBreak: Bool = false
    ) -> (date: Date, note: String)? {
        var note = text
        var bookedAt = postedAt
        // Карточная операция: «20261104 MINSK Покупка товара / …», дата совершения в начале.
        // В пределах 60 дней год может отличаться максимум на один. Иначе это просто номер.
        if let match = note.firstMatch(of: /^(\d{4})(\d{2})(\d{2})\s/),
           note.lowercased().range(of: checkingBreak ? wrappedMarker : marker, options: .regularExpression) != nil,
           let year = Int(match.1), abs(year - BYDate.calendar.component(.year, from: postedAt)) <= 1 {
            if let date = BYDate.date(year: match.1, month: match.2, day: match.3) {
                if abs(date.timeIntervalSince(postedAt)) < 60 * 86_400 {
                    bookedAt = date
                    note = String(note[match.range.upperBound...])
                }
            } else {
                return nil
            }
        }
        return (bookedAt, note)
    }

    /// Последняя строка шапки таблицы: только слова заголовков сумм, заканчивается на «операции».
    private static func isHeaderTail(_ line: TextLine) -> Bool {
        line.words.last?.text == "операции" && line.words.allSatisfy { amountHeaderWords.contains($0.text) }
    }

    /// Три границы: дата | примечание | сумма в валюте счёта | сумма в валюте операции.
    /// Суммы стоят под своими заголовками, а примечание кончается левее заголовка суммы в валюте счёта.
    /// Слово относится к колонке по своей середине, поэтому граница — чуть левее начала заголовка.
    private static func columnBoundaries(_ lines: [TextLine], table: [TextLine]) -> [CGFloat]? {
        guard let headerIndex = lines.firstIndex(where: { line in line.words.contains { $0.text == "Примечание" } }),
              let noteHeader = lines[headerIndex].words.first(where: { $0.text == "Примечание" }),
              let dateHeader = lines[headerIndex].words.first(where: { $0.text == "Дата" })
        else { return nil }

        let block = lines[max(0, headerIndex - 3)...min(lines.count - 1, headerIndex + 3)]
        let amountWords = block
            .flatMap(\.words)
            .filter { $0.frame.minX > noteHeader.frame.maxX && amountHeaderWords.contains($0.text) }
        let amountBoundaries = TableExtractor.columnBoundaries(for: [TextLine(words: amountWords)], minGap: 8)
        guard amountBoundaries.count == 1 else { return nil }
        let split = amountBoundaries[0]
        guard let accountStart = amountWords.filter({ $0.frame.midX < split }).map(\.frame.minX).min(),
              let operationStart = amountWords.filter({ $0.frame.midX > split }).map(\.frame.minX).min()
        else { return nil }

        // Даты в колонке «Дата» выровнены по центру под заголовком; примечание начинается сразу за ними.
        let dateEnd = table
            .flatMap(\.words)
            .filter { $0.frame.minX < dateHeader.frame.maxX && $0.text.wholeMatch(of: /\d{2}\.\d{2}\.\d{4}/) != nil }
            .map(\.frame.maxX)
            .max() ?? dateHeader.frame.maxX + 12
        return [dateEnd + 2, accountStart - 3, operationStart - 3]
    }

    /// Суммы прижаты вправо, и у большой суммы первая группа разрядов может встать левее начала
    /// заголовка и по середине слова уйти в примечание: `-123 456.78 BYN`. Поэтому группы разрядов
    /// перед кодом валюты склеиваются в одно слово, и сумма попадает в колонку целиком.
    private static func joiningAmounts(_ line: TextLine) -> TextLine {
        var words = line.words.sorted { $0.frame.minX < $1.frame.minX }
        var index = 1
        while index < words.count {
            defer { index += 1 }
            guard words[index].text.wholeMatch(of: /[A-Z]{3}/) != nil,
                  words[index - 1].text.wholeMatch(of: /-?\d+(?:[.,]\d+)?/) != nil
            else { continue }
            var start = index - 1
            while start > 0,
                  words[start].text.wholeMatch(of: /\d{3}(?:[.,]\d+)?/) != nil,
                  words[start - 1].text.wholeMatch(of: /-?\d{1,3}/) != nil,
                  words[start].frame.minX - words[start - 1].frame.maxX < words[start].frame.height * 0.6 {
                start -= 1
            }
            guard start < index - 1 else { continue }
            let group = words[start..<index]
            let frame = group.dropFirst().reduce(group[start].frame) { $0.union($1.frame) }
            words.replaceSubrange(start..<index, with: [TextWord(text: group.map(\.text).joined(separator: " "), frame: frame)])
            index = start + 1
        }
        return TextLine(words: words)
    }
}
