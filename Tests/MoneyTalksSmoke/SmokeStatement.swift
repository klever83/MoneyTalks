import CoreGraphics
import Foundation

/// Профиль из #93. Все данные придуманы. Два разных платежа в MOBILE BANK
/// должны остаться отдельными даже после запоминания категории магазина.
enum SmokeStatement {
    static func data() -> Data {
        var pdf = PDFFixture(pageSize: CGSize(width: 792, height: 612), fontSize: 6)
        func line(_ y: CGFloat, _ cells: [(CGFloat, String)]) {
            for (x, value) in cells { pdf.text(value, x: x, y: y) }
        }
        line(38, [(47, "Приорбанк ОАО")])
        line(78, [(47, "Номер счета в формате IBAN: BY00PJCB0000000000000042933")])
        line(86, [(47, "Код валюты - 933")])
        line(94, [(47, "Выписка по счету с 01.10.2026 по 31.10.2026")])
        line(130, [(47, "Учебная выписка MoneyTalks")])
        line(200, [(55, "Дата"), (94, "№"), (138, "Вид операции"), (228, "Детализация"),
                   (326, "Место"), (423, "Обороты"), (515, "Остаток"), (605, "Корреспондент")])
        line(218, [(390, "Списание"), (445, "Поступление"), (572, "Банк"), (644, "Счет")])
        line(238, [(47, "Входящий остаток 0.00 100.00")])
        let payments = [("LUNA", 5), ("LUNA", 6), ("MOBILE BANK", 7), ("MOBILE BANK", 8),
                        ("KAFE LUNA", 3), ("NAIL BAR", 1)]
        var balance = 100
        for (index, item) in payments.enumerated() {
            let y = CGFloat(254 + index * 24)
            balance -= item.1
            line(y, [(45, "\(25 + index).10.2026"), (94, "\(150 + index)"), (123, "Списание по реестру"),
                     (210, item.0), (304, "BLR, MINSK"), (572, "PJCB")])
            pdf.text("\(item.1).00", x: 431, y: y, .right)
            pdf.text("0.00", x: 495, y: y, .right)
            pdf.text("\(balance).00", x: 558, y: y, .right)
        }
        line(500, [(47, "Итого оборотов 30.00 0.00")])
        line(512, [(47, "Исходящий остаток 0.00 70.00")])
        return pdf.data()
    }
}
