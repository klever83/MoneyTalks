import Domain
import Foundation
import StatementImport

/// Белинвестбанк: «Мини-выписка по карточке» из интернет-банка, PDF.
///
/// Таблица из двенадцати колонок, шапка только на первой странице: дата операции, дата обработки,
/// карта, код авторизации, тип, MCC, место, сумма в валюте транзакции, сумма и комиссия в валюте
/// счёта (`-1.15/0.00 BYN`), остаток после операции, статус, номер в ЕРИП. Строки идут от новых
/// к старым, ячейки выровнены по верху. Остатков на начало и конец периода в выписке нет, есть
/// остаток после каждой операции и обороты «Приход» и «Расход»: по ним и сверяемся.
///
/// Заблокированные суммы (статус «ЗАБЛОКИРОВАНО», в валюте счёта `0.00/0.00`) не импортируются,
/// как и у Приорбанка: они придут проведёнными в следующей выписке.
public struct BelinvestbankParser: StatementParser {
    public let id: ParserID = "by.belinvestbank.card.pdf"
    public let bank = BankParsersBY.belinvestbank
    public let formats: Set<StatementFormat> = [.pdf]

    private static let columnCount = 12

    public init() {}

    public func confidence(for document: StatementDocument) -> Double {
        guard case let .layout(layout) = document.content else { return 0 }
        let text = layout.text
        var score = 0.0
        if text.contains("Белинвестбанк") || text.contains("BLBBBY2X") { score += 0.5 }
        if text.contains("Мини-выписка по карточке") { score += 0.5 }
        return min(score, 1)
    }

    public func parse(_ document: StatementDocument) throws(ParseError) -> ParsedStatement {
        guard case let .layout(layout) = document.content else { throw .unsupportedFormat }
        let lines = layout.lines

        var accountCurrency: Currency?
        var period: DateInterval?
        var card: String?
        var income: Decimal?
        var expense: Decimal?
        for line in lines {
            let text = line.text
            if accountCurrency == nil, let match = text.firstMatch(of: /^Валюта счета: ([A-Z]{3})/) {
                accountCurrency = Currency(code: String(match.1))
            }
            if text.hasPrefix("Мини-выписка по карточке") {
                card = text.firstMatch(of: /\*{4} \*{4} \*{4} (\d{4})/).map { String($0.1) }
                if let match = text.firstMatch(of: /с (\d{2}\.\d{2}\.\d{4}) по (\d{2}\.\d{2}\.\d{4})/),
                   let start = BYDate.date(String(match.1)), let end = BYDate.date(String(match.2)) {
                    period = DateInterval(start: start, end: end.addingTimeInterval(86_399))
                }
            }
            if income == nil, let match = text.firstMatch(of: /^Приход: (-?\d[\d ]*(?:\.\d+)?) [A-Z]{3}/) {
                income = AmountParser.decimal(from: String(match.1))
            }
            if expense == nil, let match = text.firstMatch(of: /^Расход: (-?\d[\d ]*(?:\.\d+)?) [A-Z]{3}/) {
                expense = AmountParser.decimal(from: String(match.1))
            }
        }
        guard let accountCurrency else { throw .missingColumn("Валюта счета") }
        guard let headerIndex = lines.firstIndex(where: { line in line.words.contains { $0.text == "Карточки" } }) else {
            throw .missingTableHeader
        }
        // Шапка в пять строк; кончается перед первой операцией.
        let headerEnd = lines[headerIndex...].firstIndex(where: Self.startsWithDate) ?? lines.endIndex
        let boundaries = TableExtractor.columnBoundaries(for: Array(lines[headerIndex..<headerEnd]), minGap: 5)
        guard boundaries.count == Self.columnCount - 1 else { throw .missingTableHeader }

        // На следующем листе до первой даты может продолжаться «Место проведения».
        var table = PagedStatementTable(descriptionColumn: 6)
        for (index, page) in layout.pages.enumerated() {
            let first = page.lines.firstIndex(where: Self.startsWithDate) ?? page.lines.endIndex
            let prefix = page.lines[..<first]
            var start = page.lines.startIndex
            if prefix.contains(where: { $0.words.contains { $0.text == "Карточки" } }) {
                start = prefix.lastIndex(where: { $0.text == "операции" }).map { $0 + 1 } ?? first
            }
            let body = page.lines[start...].prefix { line in
                !["Стр.", "Приход:", "Расход:"].contains(line.words.first?.text ?? "")
            }
            // Старая версия начинала каждый лист с даты и отбрасывала весь текст над ней.
            table.append(Array(body), pageIndex: index, page: page, boundaries: boundaries,
                         previousIncludedPrefix: false) { cells in
                cells[0].firstMatch(of: /^\d{4}-\d{2}-\d{2}/) != nil
            }
        }

        var rows: [ParsedRow] = []
        var warnings = table.warnings
        var blocked = 0
        var skippedOperation = false
        /// Остаток после операции и её полная сумма (с комиссией), по порядку выписки.
        var chain: [(balance: Decimal, total: Decimal)] = []
        // Обе версии пропускают блокировки. Если они стоят первыми на
        // новом листе, парой для сверки остаётся ближайшая проведённая операция.
        var afterBlocked: [Int] = []
        for (index, cells) in table.rows.enumerated() {
            if cells[10].replacingOccurrences(of: " ", with: "").hasPrefix("ЗАБЛОКИРОВ") {
                if let before = table.previousCells[index - 1], let current = table.previousCells[index] {
                    afterBlocked.append(contentsOf: current.boundaries.filter(before.boundaries.contains))
                }
                blocked += 1
                continue
            }
            defer { afterBlocked.removeAll() }
            guard let bookedAt = Self.dateTime(cells[0]),
                  let (amount, fee) = Self.amountAndFee(cells[8], currency: accountCurrency),
                  let balance = Self.balance(cells[9], currency: accountCurrency)
            else {
                skippedOperation = true
                warnings.append(ParseWarning(
                    reason: .unreadableTransaction(number: index + 1, details: cells.joined(separator: " | "))
                ))
                continue
            }
            let type = cells[4]
            let place = cells[6]
            let description = type == "Покупка" && !place.isEmpty
                ? place
                : [type, place].filter { !$0.isEmpty }.joined(separator: " ")
            var original: Money?
            if let operation = try StatementAmount.money(cells[7]), operation.currency != accountCurrency {
                original = operation
            }
            // Код авторизации повторяется со временем, поэтому в паре с моментом операции.
            let reference = cells[3].isEmpty ? nil : "\(Int64(bookedAt.timeIntervalSince1970))/\(cells[3])"
            let first = rows.count
            rows.append(ParsedRow(
                bookedAt: bookedAt,
                amount: try StatementAmount.checked(amount, currency: accountCurrency),
                originalAmount: original,
                description: description,
                mcc: Int(cells[5]),
                bankReference: reference
            ))
            if fee != 0 {
                rows.append(ParsedRow(
                    bookedAt: bookedAt,
                    amount: try StatementAmount.checked(-abs(fee), currency: accountCurrency),
                    description: "Комиссия: \(description)",
                    bankReference: reference.map { "\($0)/fee" }
                ))
            }
            // При отсутствии кода авторизации отпечаток зависит от текста
            // места. Сопоставляем и отдельную комиссию той же операции.
            let previous = table.previousCells[index]
            let breaks = afterBlocked + (previous?.boundaries ?? [])
            if !breaks.isEmpty {
                let oldPlace = previous?.text ?? place
                let values = previous?.values ?? cells
                let old = type == "Покупка" ? oldPlace
                    : [type, oldPlace].filter { !$0.isEmpty }.joined(separator: " ")
                // Перенос у разделителя, пробелы в числе и десятичная
                // запятая не проходили проверку суммы в прежней версии.
                let skipped = values[8].wholeMatch(of: /-?\d+(?:\.\d+)?\/-?\d+(?:\.\d+)?(?: [A-Z]{3})?/) == nil
                    || values[9].wholeMatch(of: /-?\d+(?:\.\d+)?(?: [A-Z]{3})?/) == nil
                for offset in first..<rows.count {
                    rows[offset].previouslySkippedAmount = skipped
                    rows[offset].previousPageBreaks = breaks
                    rows[offset].previousPageDescription = offset == first ? old : "Комиссия: \(old)"
                }
            }
            chain.append((balance, amount - abs(fee)))
        }

        if blocked > 0 {
            warnings.append(BankParsersBY.pendingWarning(count: blocked, periodEnd: period?.end))
        }
        // Строки от новых к старым: остаток каждой — остаток следующей (более старой) плюс сумма.
        for (newer, older) in zip(chain, chain.dropFirst()) where newer.balance != older.balance + newer.total {
            warnings.append(ParseWarning(
                reason: .runningBalanceMismatch(previous: older.balance, change: newer.total, balance: newer.balance)
            ))
            break
        }
        let credited = rows.map(\.amount.decimalValue).filter { $0 > 0 }.reduce(0, +)
        let debited = -rows.map(\.amount.decimalValue).filter { $0 < 0 }.reduce(0, +)
        if let income, let expense {
            if income != credited || expense != debited {
                warnings.append(ParseWarning(reason: .turnoverMismatch(
                    income: income, expense: expense, actualIncome: credited, actualExpense: debited
                )))
            }
        } else {
            warnings.append(BankParsersBY.noCheckWarning)
        }

        // Если пропустили проведённую операцию, из остатков соседних строк
        // нельзя восстановить начальный или конечный баланс счёта.
        let closing = skippedOperation ? nil : chain.first?.balance
        let opening = skippedOperation ? nil : chain.last.map { $0.balance - $0.total }
        return ParsedStatement(
            accountHint: AccountHint(maskedNumber: card, currency: accountCurrency),
            period: period,
            openingBalance: try StatementAmount.balance(opening, currency: accountCurrency),
            closingBalance: try StatementAmount.balance(closing, currency: accountCurrency),
            rows: rows,
            warnings: warnings
        )
    }

    private static func startsWithDate(_ line: TextLine) -> Bool {
        line.words.first?.text.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) != nil
    }

    /// `2026-11-04 11:56:29`
    private static func dateTime(_ text: String) -> Date? {
        guard let match = text.wholeMatch(of: /(\d{4})-(\d{2})-(\d{2}) (\d{2}):(\d{2}):(\d{2})/) else { return nil }
        return BYDate.date(year: match.1, month: match.2, day: match.3,
                           hour: match.4, minute: match.5, second: match.6)
    }

    /// В ячейке «сумма/комиссия» перевод строки рядом с косой чертой становится пробелом.
    private static func amountAndFee(_ text: String, currency: Currency) -> (Decimal, Decimal)? {
        guard let match = text.wholeMatch(of: /([-0-9., ]+?) ?\/ ?([-0-9., ]+?)(?: ([A-Z]{3}))?/),
              match.3.map({ String($0) == currency.code }) ?? true,
              let amount = StatementAmount.decimal(String(match.1)),
              let fee = StatementAmount.decimal(String(match.2))
        else { return nil }
        return (amount, fee)
    }

    /// «32.51 BYN» или «24.46».
    private static func balance(_ text: String, currency: Currency) -> Decimal? {
        guard let match = text.wholeMatch(of: /([-0-9., ]+)(?: ([A-Z]{3}))?/),
              match.2.map({ String($0) == currency.code }) ?? true else { return nil }
        return StatementAmount.decimal(String(match.1))
    }
}
