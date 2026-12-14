import Domain
import Foundation

private extension PDFFixture {
    mutating func line(_ y: CGFloat, _ cells: [(CGFloat, String)]) {
        for (x, value) in cells where !value.isEmpty { text(value, x: x, y: y) }
    }
}

private func amount(_ minor: Int64) -> String {
    let sign = minor < 0 ? "-" : ""
    return sign + String(format: "%lld.%02lld", abs(minor) / 100, abs(minor) % 100)
}

extension CategoryStatement {
    private var opening: Int64 { 50_000 }
    private var income: Int64 { rows.reduce(0) { $0 + max($1.minor, 0) } }
    private var expense: Int64 { rows.reduce(0) { $0 - min($1.minor, 0) + $1.fee } }
    private var closing: Int64 { opening + income - expense }
    private var period: String { "01.\(month).2026 - 31.\(month).2026" }
    private var entries: [(row: CategoryRow, balance: String)] {
        var balance = opening
        return rows.map {
            balance += $0.minor - $0.fee
            return ($0, amount(balance))
        }
    }

    func pdf() -> PDFFixture {
        switch format {
        case .belarusbank: belarusbank()
        case .bnb: bnb()
        case .belinvestbank: belinvestbank()
        case .priorCard: priorCard()
        case .priorAccount: priorAccount()
        case .alfa: alfa()
        case .bsb: bsb()
        case .oplati: oplati()
        }
    }

    private func belarusbank() -> PDFFixture {
        let lines = entries.map { row, balance in
            BelarusbankParserTests.Row(
                performed: (date(row), "11:24"), posted: ("10.\(month).2026", "12:45"),
                name: [row.minor < 0 ? "Оплата товаров и услуг" : "Возврат"], place: [row.name],
                direction: row.minor < 0 ? "Расход" : "Приход",
                amount: amount(abs(row.minor)), accountAmount: amount(abs(row.minor)),
                balance: balance, mcc: mcc(row).map(String.init) ?? ""
            )
        }
        return BelarusbankParserTests.statement(rows: lines, opening: amount(opening), closing: amount(closing), month: month)
    }

    private func bnb() -> PDFFixture {
        var pdf = PDFFixture(pageSize: CGSize(width: 595, height: 842), fontSize: 7)
        pdf.text("ОАО «БНБ-Банк»", x: 54, y: 48)
        pdf.text("Номер счёта BY00BLNB00000000000000000000", x: 54, y: 68)
        pdf.text("Период \(period)", x: 54, y: 88)
        pdf.text("Валюта счёта \(code)", x: 54, y: 108)
        pdf.text("Остаток на начало периода \(amount(opening)) \(code)", x: 54, y: 128)
        pdf.text("Остаток на конец периода \(amount(closing)) \(code)", x: 54, y: 148)
        pdf.newPage()
        pdf.line(50, [(62, "Дата и время"), (132, "Дата и"), (331, "Сумма в"), (376, "Сумма в"), (420, "Остаток")])
        pdf.line(61, [(56, "отображения по"), (133, "время"), (185, "Тип операции"), (269, "Описание"),
                      (333, "валюте"), (378, "валюте"), (424, "после"), (468, "Город"), (512, "МСС")])
        pdf.line(71, [(76, "счёту"), (122, "совершения"), (329, "операции"), (381, "счёта"),
                      (417, "операции"), (502, "категория")])
        for (i, entry) in entries.enumerated() {
            let y = CGFloat(96 + 32 * i)
            let row = entry.row
            let type = row.kind == .transfer ? row.name : (row.minor < 0 ? "Безналичная оплата" : "Возврат")
            pdf.line(y, [(55, "10.\(month).2026"), (124, date(row)), (173, type),
                         (263, row.kind == .transfer ? "-" : row.name), (325, "\(amount(row.minor)) \(code)"),
                         (379, amount(row.minor)), (416, "\(entry.balance) \(code)"), (467, "MINSK"),
                         (513, mcc(row).map(String.init) ?? "-")])
            pdf.line(y + 10, [(55, "12:52:16"), (129, "11:24:37"), (384, code)])
        }
        return pdf
    }

    private func belinvestbank() -> PDFFixture {
        var pdf = PDFFixture(pageSize: CGSize(width: 595, height: 842), fontSize: 6)
        pdf.text("ОАО Белинвестбанк", x: 31, y: 31)
        pdf.text("Мини-выписка по карточке **** **** **** 0042 за период с 01.\(month).2026 по 31.\(month).2026",
                 x: 31, y: 52)
        pdf.text("Валюта счета: \(code)", x: 31, y: 145)
        pdf.line(165, [(31, "Дата"), (70, "Дата"), (111, "№ Карточки"), (153, "Код"), (201, "Тип операции"),
                       (263, "MCC"), (286, "Место"), (343, "Сумма в"), (385, "Сумма и"), (449, "Остаток"),
                       (493, "Статус"), (536, "Номер")])
        pdf.line(179, [(31, "операции"), (70, "обработки"), (153, "авторизации"), (286, "проведения"),
                       (343, "валюте"), (385, "комиссия в"), (452, "после"), (529, "операции в")])
        pdf.line(193, [(343, "транзакции"), (385, "валюте счета на"), (446, "операции"), (537, "ЕРИП")])
        // Убывание даты и обратная цепочка остатков — особенности мини-выписки.
        for (i, entry) in entries.reversed().enumerated() {
            let y = CGFloat(236 + 42 * i)
            let row = entry.row
            pdf.line(y, [(31, "2026-\(month)-\(row.day)"), (70, "2026-\(month)-10"), (115, "**** 0042"),
                         (153, "\(100000 + i)"), (201, row.minor < 0 ? "Покупка" : "Возврат"),
                         (262, mcc(row).map(String.init) ?? ""), (286, row.name), (354, "\(amount(row.minor)) \(code)"),
                         (390, "\(amount(row.minor))/\(amount(row.fee)) \(code)"), (452, entry.balance), (487, "ПРОВЕДЕНО")])
            pdf.text("11:24:37", x: 31, y: y + 14)
        }
        pdf.text("Приход: \(amount(income)) \(code)", x: 31, y: 720)
        pdf.text("Расход: \(amount(expense)) \(code)", x: 31, y: 734)
        return pdf
    }

    private func priorCard() -> PDFFixture {
        var pdf = PDFFixture()
        pdf.text("Выписка по контракту Период выписки \(period)", x: 56, y: 76)
        pdf.text("Карта: ........0041", x: 56, y: 99)
        pdf.text("Валюта счета: \(code) Начальный баланс: \(amount(opening))", x: 56, y: 157)
        pdf.line(210, [(64, "Дата транзакции"), (276, "Операция"), (463, "Сумма"), (522, "Валюта"),
                       (588, "Дата"), (640, "Комиссия/"), (700, "Обороты")])
        for (i, row) in rows.enumerated() {
            let y = CGFloat(240 + i * 18)
            let title = row.family == nil ? row.name : "Retail BLR MINSK \(row.name)"
            pdf.line(y, [(56, "\(date(row)) 11:24:37"), (154, title), (515, code), (572, "10.\(month).2026")])
            pdf.text(amount(row.minor), x: 487, y: y, .right)
            pdf.text("0.00", x: 653, y: y, .right)
            pdf.text(amount(row.minor), x: 735, y: y, .right)
        }
        pdf.text("Всего в данной валюте Зачислено Списано Комиссия/Money-back Конечный баланс", x: 56, y: 490)
        pdf.text("\(amount(income)) \(amount(expense)) 0.00 \(amount(closing))", x: 56, y: 503)
        pdf.text("prior.by", x: 56, y: 525)
        return pdf
    }

    private func priorAccount() -> PDFFixture {
        var pdf = PDFFixture(pageSize: CGSize(width: 792, height: 612), fontSize: 6)
        pdf.text("Приорбанк ОАО", x: 47, y: 38)
        pdf.text("Номер счета в формате IBAN: BY00PJCB0000000000000042933", x: 47, y: 78)
        pdf.text("Код валюты - 933", x: 47, y: 86)
        pdf.text("Выписка по счету с 01.\(month).2026 по 31.\(month).2026", x: 47, y: 94)
        pdf.line(200, [(55, "Дата"), (94, "№"), (138, "Вид операции"), (228, "Детализация"),
                       (326, "Место"), (423, "Обороты"), (515, "Остаток"), (605, "Корреспондент")])
        pdf.line(218, [(390, "Списание"), (445, "Поступление"), (572, "Банк"), (644, "Счет")])
        pdf.text("Входящий остаток 0.00 \(amount(opening))", x: 47, y: 238)
        for (i, entry) in entries.enumerated() {
            let row = entry.row
            let line = PriorbankAccountStatementTests.Row(
                date: date(row), kind: [row.minor < 0 ? "Списание по реестру" : "Зачисление по реестру"],
                details: [row.name], place: ["BLR, MINSK"],
                debit: amount(max(-row.minor, 0)), credit: amount(max(row.minor, 0)), balance: entry.balance
            )
            PriorbankAccountStatementTests.draw(line, at: CGFloat(254 + i * 24), in: &pdf)
        }
        pdf.text("Итого оборотов \(amount(expense)) \(amount(income))", x: 47, y: 500)
        pdf.text("Исходящий остаток 0.00 \(amount(closing))", x: 47, y: 512)
        return pdf
    }

    private func alfa() -> PDFFixture {
        var pdf = PDFFixture(pageSize: CGSize(width: 612, height: 792), fontSize: 7)
        pdf.text("ОБЩЕСТВО \"АЛЬФА-БАНК\"", x: 455, y: 55)
        pdf.text("Выписка по операциям, совершенным по банковскому счету", x: 42, y: 148)
        pdf.text("Валюта счета \(code)", x: 52, y: 270)
        pdf.text("Период \(period)", x: 52, y: 354)
        pdf.text("Баланс на начало периода \(amount(opening)) \(code)", x: 52, y: 395)
        pdf.text("Баланс на конец периода \(amount(closing)) \(code)", x: 52, y: 415)
        pdf.line(460, [(425, "Сумма в"), (489, "Сумма в валюте")])
        pdf.line(468, [(54, "Дата"), (220, "Примечание")])
        pdf.line(476, [(415, "валюте счета"), (504, "операции")])
        for (i, row) in rows.enumerated() {
            let y = CGFloat(500 + i * 24)
            let original = original(row) ?? Money(minorUnits: row.minor, currency: currency)
            // Без явного признака карточной операции используем дату из колонки банка.
            pdf.line(y, [(45, date(row)), (90, row.name)])
            pdf.text("\(amount(row.minor)) \(code)", x: 461, y: y, .right)
            pdf.text("\(amount(original.minorUnits)) \(original.currency.code)", x: 542, y: y, .right)
        }
        return pdf
    }

    private func bsb() -> PDFFixture {
        var pdf = PDFFixture(pageSize: CGSize(width: 1191, height: 1684), fontSize: 11)
        pdf.text("ЗАО «БСБ-Банк»", x: 60, y: 126)
        pdf.text("ВЫПИСКА ПО СЧЕТУ КЛИЕНТА с 2026-\(month)-01 по 2026-\(month)-31", x: 60, y: 187)
        pdf.text("Валюта карт-счета: \(code)", x: 60, y: 248)
        pdf.line(307, [(282, "4 последние"), (947, "Сумма в")])
        pdf.line(315, [(726, "Валюта"), (836, "Сумма"), (1051, "Остаток карт-")])
        pdf.line(323, [(64, "Дата операции"), (172, "Дата транзакции"), (282, "цифры номера"),
                       (387, "Описание операции"), (531, "Место проведения"), (947, "валюте карт-")])
        pdf.line(331, [(726, "транзакции"), (836, "транзакции"), (1051, "счета")])
        pdf.line(339, [(282, "карточки"), (947, "счета")])
        for (i, entry) in entries.enumerated() {
            let y = CGFloat(390 + 50 * i)
            let row = entry.row
            let title = row.family == nil ? row.name : (row.minor < 0 ? "Оплата" : "Возврат")
            let value = amount(abs(row.minor))
            pdf.line(y, [(64, "10-\(month)-2026"), (172, "\(row.day)-\(month)-2026"), (282, "0043"),
                         (387, title), (531, row.family == nil ? "" : row.name), (726, code),
                         (836, value), (947, value), (1051, entry.balance)])
        }
        pdf.text("Обороты за период:", x: 1028, y: 1000)
        pdf.text("Поступило (+): \(amount(income))", x: 1026, y: 1030)
        pdf.text("Списано (-): \(amount(expense))", x: 1042, y: 1060)
        return pdf
    }

    private func oplati() -> PDFFixture {
        var pdf = PDFFixture(pageSize: CGSize(width: 595, height: 842), fontSize: 6)
        pdf.text("ОАО \"Белинвестбанк\"", x: 36, y: 51)
        pdf.text("Выписка по операциям электронного кошелька за период с 01.\(month).2026 по 31.\(month).2026",
                 x: 43, y: 72)
        pdf.text("Валюта кошелька: \(code)", x: 36, y: 104)
        pdf.text("Остаток на начало периода: \(amount(opening)) \(code)", x: 36, y: 125)
        pdf.line(154, [(38, "Дата и"), (83, "Id"), (126, "Тип"), (159, "Приход"), (190, "Расход"),
                       (220, "Остаток"), (256, "Валюта"), (293, "Детали операции (контрагент)")])
        pdf.line(161, [(38, "время"), (83, "операции"), (126, "платежа")])
        pdf.text("транзакции", x: 38, y: 168)
        for (i, entry) in entries.enumerated() {
            let y = CGFloat(190 + 25 * i)
            let row = entry.row
            let type = row.minor < 0 ? "Оплата" : "Возврат"
            pdf.line(y, [(38, date(row)), (83, "\(month)0000\(i)"), (126, type),
                         (row.minor < 0 ? 190 : 159, amount(abs(row.minor))), (220, entry.balance),
                         (256, code), (293, "\(type) \(row.name)")])
            pdf.text("11:24", x: 38, y: y + 7)
        }
        pdf.line(500, [(38, "Итого"), (159, amount(income)), (190, amount(expense)), (256, code)])
        return pdf
    }
}
