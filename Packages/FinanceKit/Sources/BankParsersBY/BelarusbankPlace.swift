import Foundation
import StatementImport

extension BelarusbankParser {
    /// Запоминаем границу именно напечатанной строки, которая может состоять
    /// из нескольких слов. После склейки ячеек отличить её от пробела уже нельзя.
    /// Если на следующем листе вообще нет верхнего текста, две нижние строки
    /// на уровне суммы и под временем дают повод только проверить полную версию.
    static func readPages(
        _ pages: [[TextLine]], layout: TextLayout, boundaries: [CGFloat], into table: inout PagedStatementTable
    ) -> [Int: (printed: String, other: String)] {
        var variants: [Int: (printed: String, other: String)] = [:]
        var previous: TableExtractor.Row?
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
            for (offset, row) in printed.enumerated() {
                let place = row.columns[Column.place.rawValue]
                if place.count == 3 {
                    variants[start + offset] = (place.joined(separator: " "), place.dropFirst().joined(separator: " "))
                } else if offset == 0, let previous = previous?.columns[Column.place.rawValue],
                          previous.count == 3, place.elementsEqual(previous.dropFirst()),
                          lines.count >= 4, isAnchor(TableExtractor.cells(of: lines[0], boundaries: boundaries)) {
                    let center = TableExtractor.cells(of: lines[1], boundaries: boundaries)
                    let lower = TableExtractor.cells(of: lines[3], boundaries: boundaries)
                    if !center[Column.direction.rawValue].isEmpty,
                       center[Column.place.rawValue] == place[0], lower[Column.place.rawValue] == place[1] {
                        variants[start] = (place.joined(separator: " "), previous.joined(separator: " "))
                    }
                }
            }
            previous = printed.last
        }
        return variants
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
        // Если у даты уже напечатана своя строка «Места», отдельно стоящий
        // текст над ней по-прежнему проверяем как продолжение прошлого листа.
        guard last.frame.maxY >= before.size.height * 0.85, date[Column.place.rawValue].isEmpty,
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
