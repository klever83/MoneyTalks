import Foundation
import StatementImport

/// Координаты сравниваем только внутри листа. До первой даты могут оказаться как
/// окончание предыдущего описания, так и верх центрированной ячейки новой операции.
struct PagedStatementTable {
    private let descriptionColumn: Int
    private let centerColumn: Int?
    private var pageEndingAtBottom: Int?
    private(set) var rows: [[String]] = []
    private(set) var warnings: [ParseWarning] = []

    init(descriptionColumn: Int, centerColumn: Int? = nil) {
        self.descriptionColumn = descriptionColumn
        self.centerColumn = centerColumn
    }

    mutating func append(
        _ lines: [TextLine], pageIndex: Int, page: TextPage, boundaries: [CGFloat],
        isAnchor: ([String]) -> Bool
    ) {
        func cells(_ index: Int) -> [String] {
            TableExtractor.cells(of: lines[index], boundaries: boundaries)
        }
        let first = lines.indices.first { isAnchor(cells($0)) } ?? lines.endIndex
        let start = firstRowStart(in: lines, pageIndex: pageIndex, first: first, cells: cells, isAnchor: isAnchor)
        let local = TableExtractor.rows(Array(lines[start...]), boundaries: boundaries, isAnchor: isAnchor)
        if start > 0 {
            let column = descriptionColumn
            let fragment = cells(0)
            let frame = lines[0].frame
            // Перенос должен отдельно стоять у верхнего поля сразу после заполненного листа.
            // Смешанные колонки и фрагменты вплотную к новой строке оставляем на проверку.
            if start == 1, pageEndingAtBottom == pageIndex - 1, page.uncertainWords == 0,
               frame.minY < page.size.height * 0.2,
               start == lines.endIndex || lines[start].frame.minY - frame.maxY >= frame.height,
               !fragment[column].isEmpty, fragment.indices.allSatisfy({ $0 == column || fragment[$0].isEmpty }),
               let last = rows.indices.last, !rows[last][column].isEmpty, rows[last][column] != "-",
               let next = local.first, !next[column].isEmpty, next[column] != "-" {
                rows[last][column] += " " + fragment[column]
            } else {
                warnings.append(ParseWarning(
                    line: nil,
                    message: "Страница \(pageIndex + 1): неясно, к какой операции относится фрагмент перед первой датой. Проверьте описания."
                ))
            }
        }

        rows += local
        if !local.isEmpty, page.uncertainWords == 0, let bottom = lines.last?.frame.maxY,
           bottom >= page.size.height * 0.85 {
            pageEndingAtBottom = pageIndex
        }
    }

    /// В Альфе середина строки приходится на дату, в Беларусбанке — на «Приход/Расход».
    /// На первом листе перенос с предыдущего исключён. На остальных сохраняем над датой
    /// только строки, которым соответствует симметричный текст в тех же колонках ниже.
    private func firstRowStart(
        in lines: [TextLine], pageIndex: Int, first: Int,
        cells: (Int) -> [String], isAnchor: ([String]) -> Bool
    ) -> Int {
        guard let centerColumn, first > 0, first < lines.endIndex else { return first }
        guard pageIndex > 0 else { return 0 }
        let next = lines.indices.dropFirst(first + 1).first { isAnchor(cells($0)) } ?? lines.endIndex
        guard let center = (first..<next).first(where: { !cells($0)[centerColumn].isEmpty }) else { return first }

        var start = first
        while start > 0 {
            let above = lines[start - 1].frame
            guard lines[start].frame.minY - above.maxY < above.height else { break }
            let mirror = 2 * lines[center].frame.midY - above.midY
            let upper = cells(start - 1)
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
