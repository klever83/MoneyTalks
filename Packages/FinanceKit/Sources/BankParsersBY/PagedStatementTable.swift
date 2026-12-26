import Foundation
import StatementImport

/// Координаты сравниваем только внутри листа. До первой даты могут оказаться как
/// окончание предыдущего описания, так и верх центрированной ячейки новой операции.
struct PagedStatementTable {
    private let descriptionColumn: Int
    private let centerColumn: Int?
    private let amountColumns: [Int]
    /// Ненадёжные координаты запрещают склеивать описание, но не исключают,
    /// что цифра со следующего листа относится к последнему платежу.
    private(set) var previousRowPage: Int?
    private var pageEndingAtBottom: (index: Int, number: PrintedNumber?)?
    /// Для сверки со старым импортом восстанавливаем обе ячейки на границе листов.
    private(set) var previousCells: [Int: (boundaries: [Int], text: String, values: [String])] = [:]
    /// Текст из одной колонки над датой, который нельзя уверенно присоединить
    /// к последней строке прошлого листа. Нужен только для предупреждения о повторе.
    private(set) var unassignedTails: [Int: String] = [:]
    /// Нераспределённая часть суммы могла изменить обе соседние строки.
    /// Пропускаем их до получения выписки с цельными суммами.
    private(set) var uncertainAmountRows = Set<Int>()
    private(set) var rows: [[String]] = []
    private(set) var warnings: [ParseWarning] = []

    init(descriptionColumn: Int, centerColumn: Int? = nil, amountColumns: [Int] = []) {
        self.descriptionColumn = descriptionColumn
        self.centerColumn = centerColumn
        self.amountColumns = amountColumns
    }

    /// Неполная страница не подтверждает перенос описания. Если её последняя
    /// прочитанная сумма прерывается, следующий лист всё равно проверяем.
    mutating func appendPartial(_ continuation: [[String]], pageIndex: Int) {
        rows += continuation
        previousRowPage = continuation.isEmpty ? nil : pageIndex
        pageEndingAtBottom = nil
    }

    /// В БНБ знак или начало суммы следующей покупки может быть выше первой даты.
    /// Отдельные цифры после неполной дробной части на прошлом листе неоднозначны.
    /// При отсутствии шапки читающий продолжение парсер сам исключает первую строку.
    mutating func interruptedCents(
        beforeFirstDate prefix: ArraySlice<TextLine>, pageIndex: Int, boundaries: [CGFloat],
        skipNextInTable: Bool
    ) -> Bool {
        guard previousRowPage == pageIndex - 1, let last = rows.indices.last, !prefix.isEmpty else { return false }
        let incomplete = amountColumns.filter { rows[last][$0].contains(/[0-9][.,][0-9]?(?: ?[A-Z]{3})?$/) }
        guard !incomplete.isEmpty, prefix.contains(where: { line in
            let cells = TableExtractor.cells(of: line, boundaries: boundaries)
            return incomplete.contains { cells[$0].wholeMatch(of: /[0-9]{1,2}(?: ?[A-Z]{3})?/) != nil }
        }) else { return false }
        uncertainAmountRows.insert(last)
        if skipNextInTable { uncertainAmountRows.insert(rows.count) }
        warnings.append(ParseWarning(reason: .unassignedAmount(page: pageIndex + 1)))
        return true
    }

    /// Решение парсера конкретного формата для текста над первой датой.
    /// Без дополнительных признаков применяется обычная проверка расположения ячеек.
    enum LeadingText { case automatic, firstRow, unassigned }

    /// Возвращаем и строки отдельных ячеек до склейки, пока различимы границы строк PDF.
    @discardableResult
    mutating func append(
        _ lines: [TextLine], pageIndex: Int, page: TextPage, boundaries: [CGFloat],
        previousIncludedPrefix: Bool = true, leadingText: LeadingText = .automatic, isAnchor: ([String]) -> Bool
    ) -> [TableExtractor.Row] {
        func cells(_ index: Int) -> [String] {
            TableExtractor.cells(of: lines[index], boundaries: boundaries)
        }
        let first = lines.indices.first { isAnchor(cells($0)) } ?? lines.endIndex
        if centerColumn == nil, !amountColumns.isEmpty {
            _ = interruptedCents(
                beforeFirstDate: lines[..<first], pageIndex: pageIndex, boundaries: boundaries,
                skipNextInTable: first < lines.endIndex
            )
        }
        let start = switch leadingText {
        case .automatic: firstRowStart(in: lines, pageIndex: pageIndex, first: first, cells: cells, isAnchor: isAnchor)
        case .firstRow: lines.startIndex
        case .unassigned: first
        }
        let body = joiningCents(Array(lines[start...]), boundaries: boundaries, isAnchor: isAnchor)
        let local = TableExtractor.rows(in: [body], boundaries: boundaries, isAnchor: isAnchor)
        appendPage(local.map(\.cells), prefix: Array(lines[..<start]), body: lines[start...],
                   pageIndex: pageIndex, page: page, boundaries: boundaries,
                   previousIncludedPrefix: previousIncludedPrefix, allowContinuation: leadingText != .unassigned)
        return local
    }

    mutating func appendPage(
        _ local: [[String]], prefix: [TextLine], body: ArraySlice<TextLine>,
        pageIndex: Int, page: TextPage, boundaries: [CGFloat], previousIncludedPrefix: Bool,
        allowContinuation: Bool = true
    ) {
        if let line = prefix.first {
            let column = descriptionColumn
            let before = prefix.map { TableExtractor.cells(of: $0, boundaries: boundaries) }
            let fragment = before[0]
            let frame = line.frame
            // Для повторного импорта важен и неоднозначный фрагмент. Раньше
            // TableExtractor относил все ячейки перед датой к первой операции.
            // У Белинвестбанка и БНБ без шапки фрагмент не учитывался.
            // Эти значения нужны только для сверки пары, а не для новых операций.
            if let last = rows.indices.last, var oldNext = local.first {
                if previousIncludedPrefix {
                    for i in oldNext.indices {
                        oldNext[i] = (before.map { $0[i] } + [oldNext[i]]).filter { !$0.isEmpty }.joined(separator: " ")
                    }
                }
                // Единственная операция на промежуточной странице участвует
                // в двух парах. Её исходное описание взяли на первом стыке.
                if var earlier = previousCells[last] {
                    earlier.boundaries.append(pageIndex)
                    previousCells[last] = earlier
                } else {
                    previousCells[last] = ([pageIndex], rows[last][column], rows[last])
                }
                previousCells[last + 1] = ([pageIndex], oldNext[column], oldNext)
            }
            // Перенос должен отдельно стоять у верхнего поля сразу после заполненного листа.
            // Смешанные колонки и фрагменты вплотную к новой строке оставляем на проверку.
            var attached = false
            if allowContinuation, prefix.count == 1, let previous = pageEndingAtBottom, previous.index == pageIndex - 1,
               page.uncertainWords == 0, PrintedNumber.consecutive(previous.number, PrintedNumber(page)),
               frame.minY < page.size.height * 0.2, onlyDescription(fragment),
               let last = rows.indices.last, !rows[last][column].isEmpty, rows[last][column] != "-",
               let next = local.first, !next[column].isEmpty, next[column] != "-" {
                if let first = body.first, first.frame.minY - frame.maxY >= frame.height {
                    rows[last][column] += " " + fragment[column]
                    attached = true
                }
            }
            if !attached {
                // Для проверки риска повтора достаточно текста в одной колонке.
                // Наличие новой даты и правила старого парсера определяют только
                // прежние описания пары, а не сохранность окончания на этом листе.
                if previousRowPage == pageIndex - 1, let last = rows.indices.last,
                   before.allSatisfy(onlyDescription) {
                    unassignedTails[last] = before.map { $0[column] }.joined(separator: " ")
                }
                let amountFragment = !amountColumns.isEmpty && before.contains { cells in
                    amountColumns.contains { cells[$0].contains(/[0-9+−-]/) }
                }
                if amountFragment, centerColumn != nil {
                    // Пример на стыке листов — «12.3», «4» и «0.01».
                    // Ни 12.30, ни соседнее «4 0.01» нельзя принять за подтверждённую сумму.
                    if let last = rows.indices.last, previousRowPage == pageIndex - 1 {
                        uncertainAmountRows.insert(last)
                    }
                    if !local.isEmpty { uncertainAmountRows.insert(rows.count) }
                    warnings.append(ParseWarning(reason: .unassignedAmount(page: pageIndex + 1)))
                } else {
                    warnings.append(ParseWarning(reason: .unassignedFragment(page: pageIndex + 1)))
                }
            }
        }

        rows += local
        previousRowPage = local.isEmpty ? nil : pageIndex
        if !local.isEmpty, page.uncertainWords == 0, let bottom = body.last?.frame.maxY,
           bottom >= page.size.height * 0.85 {
            pageEndingAtBottom = (pageIndex, PrintedNumber(page))
        } else {
            pageEndingAtBottom = nil
        }
    }

    func onlyDescription(_ line: TextLine, boundaries: [CGFloat]) -> Bool {
        onlyDescription(TableExtractor.cells(of: line, boundaries: boundaries))
    }

    private func onlyDescription(_ cells: [String]) -> Bool {
        !cells[descriptionColumn].isEmpty && cells.indices.allSatisfy { $0 == descriptionColumn || cells[$0].isEmpty }
    }

    /// Соседние листы PDF могут быть несоседними в выписке. Если нумерация есть
    /// только с одной стороны разрыва, принадлежность фрагмента тоже не подтверждена.
    struct PrintedNumber {
        let current: Int
        let total: Int?

        init?(_ page: TextPage) {
            guard let footer = page.lines.last?.text else { return nil }
            if let match = footer.wholeMatch(of: /(\d+) ?\/ ?(\d+)/),
               let current = Int(match.1), let total = Int(match.2) {
                self.current = current
                self.total = total
            } else if let match = footer.wholeMatch(of: /Стр\. (\d+)/), let current = Int(match.1) {
                self.current = current
                self.total = nil
            } else {
                return nil
            }
        }

        static func consecutive(_ previous: Self?, _ next: Self?) -> Bool {
            guard let previous, let next else { return previous == nil && next == nil }
            return previous.current > 0 && next.current - 1 == previous.current
                && next.total == previous.total && next.current <= (next.total ?? Int.max)
        }
    }

    /// До склейки строк ещё можно отличить перенос «12.3» / «4» от пробела внутри «12.3 4».
    /// Переносим только одну цифру из той же колонки, не пересекая дату новой операции.
    func joiningCents(
        _ lines: [TextLine], boundaries: [CGFloat], isAnchor: ([String]) -> Bool
    ) -> [TextLine] {
        guard !amountColumns.isEmpty else { return lines }
        func column(_ word: TextWord) -> Int {
            boundaries.firstIndex { word.frame.midX < $0 } ?? boundaries.count
        }
        var result = lines
        // Между двумя частями суммы Беларусбанк может печатать текст другой колонки.
        var fractionLine: [Int: Int] = [:]
        var hasAnchor = false
        for (i, line) in lines.enumerated() {
            let cells = TableExtractor.cells(of: line, boundaries: boundaries)
            if isAnchor(cells) {
                // Фрагменты до первой даты уже отнесены к первой операции.
                if hasAnchor { fractionLine.removeAll() }
                hasAnchor = true
            }
            for amount in amountColumns where !cells[amount].isEmpty {
                let upper = fractionLine.removeValue(forKey: amount)
                if cells[amount].contains(/[0-9][.,][0-9]$/) {
                    fractionLine[amount] = i
                    continue
                }
                guard let upper, cells[amount].wholeMatch(of: /[0-9](?: ?[A-Z]{3})?/) != nil,
                      let end = result[upper].words.lastIndex(where: { column($0) == amount }),
                      let start = result[i].words.firstIndex(where: { column($0) == amount }) else { continue }
                let above = result[upper].words[end].frame
                let digit = result[i].words[start]
                guard digit.frame.minY - above.maxY < above.height else { continue }
                // При узком пробеле PDFKit иногда возвращает «4BYN» одним словом.
                result[upper].words[end].text += String(digit.text.prefix(1))
                if digit.text.count == 1 {
                    result[i].words.remove(at: start)
                } else {
                    result[i].words[start].text = String(digit.text.dropFirst())
                }
            }
        }
        return result.filter { !$0.words.isEmpty }
    }

    /// В Альфе середина строки приходится на дату, в Беларусбанке — на «Приход/Расход».
    /// На первом листе перенос с предыдущего исключён. На остальных сохраняем над датой
    /// только строки, которым соответствует симметричный текст в тех же колонках ниже.
    private func firstRowStart(
        in lines: [TextLine], pageIndex: Int, first: Int,
        cells: (Int) -> [String], isAnchor: ([String]) -> Bool
    ) -> Int {
        guard first > 0, first < lines.endIndex else { return first }
        var start = first
        if centerColumn == nil, !amountColumns.isEmpty {
            // БНБ. При наличии шапки все фрагменты денежных колонок перед датой
            // относятся к первой операции. Сама сумма может оказаться под датой.
            start = (0..<first).first { index in
                let upper = cells(index)
                return amountColumns.contains { !upper[$0].isEmpty }
            } ?? first
            // Если предыдущая таблица закончилась раньше нижнего поля,
            // соседние строки над знаком или датой тоже относятся к новой покупке.
            if pageEndingAtBottom?.index != pageIndex - 1 {
                while start > 0 {
                    let above = lines[start - 1].frame
                    guard lines[start].frame.minY - above.maxY <= above.height else { break }
                    start -= 1
                }
            }
            return start
        }
        if !amountColumns.isEmpty {
            let upper = cells(first - 1)
            let amounts = cells(first)
            if amountColumns.contains(where: { ["-", "−", "+"].contains(upper[$0]) && !amounts[$0].isEmpty }) {
                return first - 1
            }
        }
        guard let centerColumn else { return first }
        guard pageIndex > 0 else { return 0 }
        let next = lines.indices.dropFirst(first + 1).first { isAnchor(cells($0)) } ?? lines.endIndex
        guard let center = (first..<next).first(where: { !cells($0)[centerColumn].isEmpty }) else { return first }

        while start > 0 {
            let above = lines[start - 1].frame
            guard lines[start].frame.minY - above.maxY < above.height else { break }
            let mirror = 2 * lines[center].frame.midY - above.midY
            let upper = cells(start - 1)
            // После заполненного листа одной симметрии недостаточно: верхняя строка
            // описания может быть хвостом предыдущей операции даже вплотную к дате.
            if start == 1, pageEndingAtBottom?.index == pageIndex - 1, onlyDescription(upper) { break }
            guard (center..<next).contains(where: { index in
                guard abs(lines[index].frame.midY - mirror) <= 1.5 else { return false }
                let lower = cells(index)
                return upper.indices.allSatisfy { upper[$0].isEmpty || !lower[$0].isEmpty }
            }) else { break }
            start -= 1
        }
        return start
    }
}
