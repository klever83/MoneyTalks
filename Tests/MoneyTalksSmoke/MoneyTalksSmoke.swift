import XCTest

/// Сквозной сценарий #93. Используем только отдельный симулятор, созданный
/// скриптом, и его пустую базу. До проверки идентификатора приложение не запускаем.
@MainActor
final class MoneyTalksSmoke: XCTestCase {
    private var app: XCUIApplication!

    func testImportAndReview() throws {
        continueAfterFailure = false
        let environment = ProcessInfo.processInfo.environment
        let identifier = Bundle(for: MoneyTalksSmoke.self).object(forInfoDictionaryKey: "MoneyTalksSmokeDevice") as? String
        let expected = try XCTUnwrap(identifier.flatMap(UUID.init(uuidString:)), "Запустите Scripts/run_ui_smoke.py")
        let current = try XCTUnwrap(environment["SIMULATOR_UDID"].flatMap(UUID.init(uuidString:)))
        guard expected == current else { return XCTFail("Для проверки нужен отдельный симулятор") }

        app = XCUIApplication(bundleIdentifier: "by.klever83.MoneyTalks")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("Smoke.pdf")
        let bytes = SmokeStatement.data()
        try bytes.write(to: file)
        app.launchArguments = ["-AppleLanguages", "(ru)", "-AppleLocale", "ru_BY"]
        app.launch()
        XCTAssertTrue(app.staticTexts["Добро пожаловать в MoneyTalks"].waitForExistence(timeout: 15))
        capture("Первый запуск")

        app.open(file)
        let confirm = app.buttons["Импортировать"].firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 25))
        let remember = app.switches.matching(NSPredicate(format: "label BEGINSWITH %@", "Запомнить счёт")).firstMatch
        XCTAssertTrue(remember.waitForExistence(timeout: 8))
        XCTAssertEqual(remember.value as? String, "0")
        capture("Предпросмотр")
        reveal(app.staticTexts["Новых операций, 6"])
        tap(confirm)
        tap(app.buttons["Разложить по категориям"].firstMatch)
        tap(app.buttons["Начать"].firstMatch)
        // Дата и сумма должны быть в одной строке VoiceOver, а итог — отдельно.
        checkReviewRow("26 октября", "-6,00 BYN")
        checkReviewRow("25 октября", "-5,00 BYN")
        checkReviewRow("Итого", "-11,00 BYN")
        XCTAssertTrue(app.buttons["Отложить на 30 дней"].exists)
        capture("Покупки магазина")
        tap(app.buttons["Другая категория"].firstMatch)
        tap(app.buttons["Отмена"].firstMatch)
        checkReviewRow("26 октября", "-6,00 BYN")
        tap(app.buttons["Продукты"].firstMatch)
        XCTAssertTrue(app.staticTexts["-8,00 BYN"].waitForExistence(timeout: 8))
        tap(app.buttons["Пропустить"].firstMatch)
        XCTAssertTrue(app.staticTexts["-7,00 BYN"].waitForExistence(timeout: 8))
        capture("Один платёж канала")
        tap(app.buttons["На свои счета"].firstMatch)
        tap(app.buttons["Сохранить"].firstMatch)
        // Свой перевод исключён из обоих периодов сравнения. Новый расход
        // без категории не должен получить ответ соседа из того же канала.
        XCTAssertTrue(app.staticTexts["С категорией 4 из 5 · 15,00 BYN из 23,00 BYN"].waitForExistence(timeout: 8))
        capture("Итог разбора")
        tap(app.buttons["Готово"].firstMatch)

        app.terminate()
        app.launch()
        tap(app.tabBars.buttons["Операции"])
        checkEntry("MOBILE BANK", "Без категории", "-8,00")
        checkEntry("MOBILE BANK", "Перевод", "-7,00")
        checkEntry("LUNA", "Продукты", "-6,00")
        checkEntry("LUNA", "Продукты", "-5,00")
        capture("Операции после перезапуска")
        tap(app.tabBars.buttons["Счета"])
        // Список счетов может появиться раньше независимого потока остатков.
        // Сначала ждём сумму, затем проверяем число целиком вместе с валютой.
        let balance = app.buttons.matching(NSPredicate(
            format: "label BEGINSWITH %@ AND label CONTAINS %@", "Приорбанк •• 0042", ", 70,00"
        )).firstMatch
        XCTAssertTrue(balance.waitForExistence(timeout: 8))
        let value = try XCTUnwrap(balance.label.components(separatedBy: ", ").last)
        let fields = value.split(whereSeparator: \.isWhitespace)
        XCTAssertEqual(fields.count, 2)
        XCTAssertEqual(fields.first, "70,00")
        XCTAssertTrue(fields.last == "Br" || fields.last == "BYN")
        capture("Остаток счёта")

        // Вторая загрузка должна использовать те же байты, включая метаданные PDF.
        try bytes.write(to: file, options: .atomic)
        app.open(file)
        XCTAssertTrue(confirm.waitForExistence(timeout: 25))
        XCTAssertFalse(confirm.isEnabled)
        checkRepeatedFile()
        capture("Повторная выписка")
    }

    private func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 10))
        XCTAssertTrue(element.isEnabled)
        element.tap()
    }

    private func checkReviewRow(_ title: String, _ amount: String) {
        let row = app.staticTexts.matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@", title, amount
        )).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8), "Не найдена строка \(title) с суммой \(amount)")
    }

    private func checkEntry(_ name: String, _ category: String, _ amount: String) {
        let payment = app.buttons.matching(NSPredicate(
            format: "label BEGINSWITH %@ AND label CONTAINS %@ AND label CONTAINS %@", name, category, amount
        )).firstMatch
        for _ in 0..<3 {
            if payment.waitForExistence(timeout: 2) { return }
            app.swipeUp()
        }
        XCTAssertTrue(payment.waitForExistence(timeout: 3), "Отсутствует операция \(name) \(category) \(amount)")
    }

    private func checkRepeatedFile() {
        let title = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Этот файл уже импортирован")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        reveal(app.staticTexts["Уже импортированы раньше, 6"])
        XCTAssertTrue(app.staticTexts["Новых операций, 0"].exists)
    }

    private func reveal(_ element: XCUIElement) {
        for _ in 0..<3 {
            if element.waitForExistence(timeout: 2), element.isHittable { return }
            app.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(element.isHittable)
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
