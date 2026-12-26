import Foundation
import StatementImport

extension BelarusbankParser {
    private static func columnBoundaries(
        _ pages: [[TextLine]], headerBoundaries: [CGFloat], preservePlace: Bool
    ) -> [CGFloat] {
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
        if sameColumns { return fromData }

        // Лишний просвет внутри «Места» исчезает при добавлении другой покупки.
        // Шапка не должна из-за этого разрезать цельную строку «MINSK XL».
        // На любом уровне переносим только цельный сегмент, начавшийся
        // в «Месте». Код валюты на уровне суммы должен остаться отдельно.
        let place = Column.place.rawValue
        guard preservePlace, let gap = fromData.first(where: { $0 > headerBoundaries[place] }),
              gap < headerBoundaries[Column.currency.rawValue] else { return headerBoundaries }
        let moved = headerBoundaries[place]..<gap
        let inside = headerBoundaries[place - 1]..<headerBoundaries[place]
        var result = headerBoundaries
        result[place] = gap
        for line in pages.joined() {
            let cells = TableExtractor.cells(of: line, boundaries: result)
            if ["Расход", "Приход"].contains(cells[Column.direction.rawValue]),
               cells[Column.currency.rawValue].wholeMatch(of: /[A-Z]{3}/) == nil { return headerBoundaries }
            guard line.words.contains(where: { moved.contains($0.frame.midX) }) else { continue }
            for segment in line.segmentWords(minGap: 3) where segment.contains(where: { moved.contains($0.frame.midX) }) {
                guard let first = segment.first, inside.contains(first.frame.midX),
                      segment.allSatisfy({ $0.frame.maxX < gap }) else { return headerBoundaries }
            }
        }
        return result
    }

    /// Если на следующем листе вообще нет верхнего текста, две нижние строки
    /// на уровне суммы и под временем дают повод только проверить полную версию.
    static func readPages(
        _ pages: [[TextLine]], layout: TextLayout, headerBoundaries: [CGFloat], into table: inout PagedStatementTable,
        priorDescriptions: inout [Int: String]
    ) -> [Int: (printed: String, full: String)] {
        let boundaries = columnBoundaries(
            pages, headerBoundaries: headerBoundaries, preservePlace: layout.uncertainWords == 0
        )
        var missing: [Int: (printed: String, full: String)] = [:]
        var previous: TableExtractor.Row?
        var originalPages = pages
        var needsComparison = false
        var prior = table
        for (index, page) in layout.pages.enumerated() {
            let lines = pages[index]
            let leading = leadingPlace(
                at: index, pages: pages, layout: layout, boundaries: boundaries, previous: previous
            )
            let start = table.rows.count
            let printed = table.append(
                lines, pageIndex: index, page: page, boundaries: boundaries,
                leadingText: leading, isAnchor: isAnchor
            )
            if leading == .unassigned { needsComparison = true }
            if let footer = page.lines.last, lines.last != footer, PagedStatementTable.PrintedNumber(page) != nil {
                originalPages[index].append(footer)
                needsComparison = true
            }
            if let place = printed.first?.columns[Column.place.rawValue], place.count == 2,
               let previous = previous?.columns[Column.place.rawValue], lines.count >= 4,
               isAnchor(TableExtractor.cells(of: lines[0], boundaries: boundaries)) {
                let center = TableExtractor.cells(of: lines[1], boundaries: boundaries)
                let lower = TableExtractor.cells(of: lines[3], boundaries: boundaries)
                if !center[Column.direction.rawValue].isEmpty,
                   center[Column.place.rawValue] == place[0], lower[Column.place.rawValue] == place[1] {
                    missing[start] = (place.joined(separator: " "), previous.joined(separator: " "))
                }
            }
            previous = printed.last
        }
        // При снятом номере или пропуске листа старая таблица могла иначе
        // распределить продолжение между двумя операциями. Воспроизводим
        // прежнюю группировку только как подсказку для проверки отпечатка.
        // Короткая выписка могла читаться по шапке независимо от положения
        // номера. Проверяем только слова, которые действительно попали за её край.
        let place = Column.place.rawValue
        let clipped = boundaries[place] > headerBoundaries[place] && pages.joined().contains { line in
            line.words.contains { (headerBoundaries[place]..<boundaries[place]).contains($0.frame.midX) }
        }
        guard needsComparison || clipped else { return missing }
        var originalBoundaries = needsComparison
            ? columnBoundaries(originalPages, headerBoundaries: headerBoundaries, preservePlace: false)
            : boundaries
        if clipped { originalBoundaries[place] = min(originalBoundaries[place], headerBoundaries[place]) }
        for (index, page) in layout.pages.enumerated() {
            prior.append(
                originalPages[index], pageIndex: index, page: page, boundaries: originalBoundaries, isAnchor: isAnchor
            )
        }
        guard prior.rows.count == table.rows.count else { return missing }
        for (index, cells) in prior.rows.enumerated() where cells != table.rows[index] {
            let text = [cells[Column.name.rawValue], cells[Column.place.rawValue]]
                .filter { !$0.isEmpty }.joined(separator: " ")
            if !text.isEmpty { priorDescriptions[index] = text }
        }
        return missing
    }

    private static func isAnchor(_ cells: [String]) -> Bool {
        cells[Column.performedAt.rawValue].wholeMatch(of: /\d{2}\.\d{2}\.\d{4}.*/) != nil
    }

    /// После заполненного листа даже симметричный текст может оказаться
    /// окончанием предыдущей покупки. Исключение допускаем только для двух
    /// целых одинаково напечатанных ячеек у соседних операций Беларусбанка.
    private static func leadingPlace(
        at index: Int, pages: [[TextLine]], layout: TextLayout, boundaries: [CGFloat], previous: TableExtractor.Row?
    ) -> PagedStatementTable.LeadingText {
        let lines = pages[index]
        guard index > 0, lines.count >= 2 else { return .automatic }
        let top = TableExtractor.cells(of: lines[0], boundaries: boundaries)
        let date = TableExtractor.cells(of: lines[1], boundaries: boundaries)
        guard !top[Column.place.rawValue].isEmpty, !isAnchor(top), isAnchor(date) else { return .automatic }

        let before = layout.pages[index - 1]
        let page = layout.pages[index]
        let prior = pages[index - 1]
        typealias Number = PagedStatementTable.PrintedNumber
        guard let last = prior.last, before.uncertainWords == 0, page.uncertainWords == 0,
              Number.consecutive(Number(before), Number(page)) else { return .unassigned }
        // Отдельно стоящий фрагмент должен пройти обычную проверку продолжения
        // прошлого листа даже перед однострочным «Местом» на уровне суммы.
        let upper = lines[0].frame
        guard lines[1].frame.minY - upper.maxY < upper.height,
              last.frame.maxY >= before.size.height * 0.85, date[Column.place.rawValue].isEmpty,
              previous?.columns[Column.place.rawValue].count == 3 else { return .automatic }

        guard lines[0].frame.minY < page.size.height * 0.2,
              let left = CenteredPlace(prior.suffix(5), boundaries: boundaries),
              let right = CenteredPlace(lines.prefix(5), boundaries: boundaries),
              left.columns == previous?.columns, left.place == right.place, left.details == right.details,
              zip(left.offsets, right.offsets).allSatisfy({ abs($0 - $1) <= 1 })
        else { return .unassigned }

        // У обоих платежей проверяем ячейки целиком. Следующий якорь
        // ограничивает поиск, но верх его «Места» может быть выше даты.
        if lines.count > 5 {
            let next = lines.indices.dropFirst(5).first {
                isAnchor(TableExtractor.cells(of: lines[$0], boundaries: boundaries))
            }
            let head = Array(lines.prefix(next.map { $0 + 1 } ?? lines.count))
            let rows = TableExtractor.rows(in: [head], boundaries: boundaries, isAnchor: isAnchor)
            guard rows.first?.columns == right.columns else { return .unassigned }
        }
        return .firstRow
    }

    /// Пять уровней по вертикали: верх места, даты, центр с суммами, время, низ места.
    /// Сопоставляем координаты слов внутри своей строки, абсолютные Y листов различны.
    /// Величины покупок и остатки в признаки совпадения не входят.
    private struct CenteredPlace {
        let columns: [[String]]
        let place: [String]
        let details: [String]
        let offsets: [CGFloat]

        init?(_ slice: ArraySlice<TextLine>, boundaries: [CGFloat]) {
            guard slice.count == 5 else { return nil }
            let lines = Array(slice)
            let cells = lines.map { TableExtractor.cells(of: $0, boundaries: boundaries) }
            func middle(_ column: Column) -> String { cells[2][column.rawValue] }
            func only(_ columns: [Column], at index: Int) -> Bool {
                Column.allCases.filter { !cells[index][$0.rawValue].isEmpty } == columns
            }
            guard only([.place], at: 0), only([.place], at: 4),
                  only([.performedAt, .postedAt], at: 1), only([.performedAt, .postedAt], at: 3),
                  middle(.performedAt).isEmpty, middle(.postedAt).isEmpty,
                  !middle(.name).isEmpty, middle(.currency).wholeMatch(of: /[A-Z]{3}/) != nil,
                  ["Расход", "Приход"].contains(middle(.direction)),
                  middle(.mcc).wholeMatch(of: /[0-9]{4}/) != nil,
                  StatementAmount.wrappedDecimal(middle(.amount)) != nil,
                  StatementAmount.wrappedDecimal(middle(.accountAmount)) != nil else { return nil }
            for column in [Column.performedAt, .postedAt] {
                let stamp = cells[1][column.rawValue] + " " + cells[3][column.rawValue]
                guard BYDate.dateTime(stamp) != nil else { return nil }
            }

            columns = Column.allCases.map { column in
                cells.map { $0[column.rawValue] }.filter { !$0.isEmpty }
            }
            place = columns[Column.place.rawValue]
            // Отдельные цифры и маска карты не подтверждают название места.
            guard place.count == 3, place.allSatisfy({ $0.contains(where: \.isLetter) }) else { return nil }
            details = [middle(.name), middle(.currency), middle(.direction), middle(.mcc), middle(.card)]

            // Центр задаёт направление. Проверяем каждое слово отдельно:
            // PDFKit может объединить сдвинутую сумму с соседями в одну строку.
            let column = Column.direction.rawValue
            let range = boundaries[column - 1]..<boundaries[column]
            guard let direction = lines[2].words.first(where: { range.contains($0.frame.midX) }) else { return nil }
            let y = direction.frame.midY
            let height = direction.frame.height
            let step = (lines[4].frame.midY - lines[0].frame.midY) / 2
            // У шрифта в 6 пт шаг около 8 пт. Рамка PDFKit бывает высотой
            // со шрифт или со всю строку. Допуск в 1 пт меньше половины шага до даты.
            guard height > 0, step >= height * 0.8, step <= height * 1.5 else { return nil }
            offsets = lines.map { $0.frame.midY - y }
            for (i, line) in lines.enumerated() {
                let expected = y + CGFloat(i - 2) * step / 2
                guard line.words.allSatisfy({
                    abs($0.frame.midY - expected) <= 1 && abs($0.frame.height - height) <= 1
                }) else { return nil }
            }
        }
    }
}
