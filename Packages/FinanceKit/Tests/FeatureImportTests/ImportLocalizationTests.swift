import Domain
@testable import FeatureImport
import Foundation
import StatementImport
import Testing

extension ImportModelTests {
    @Test("Отмена выбора файла не показывает ошибку, а отказ в доступе объясняется без системного пути")
    func pickerErrors() async throws {
        let model = makeModel()
        for error in [CancellationError(), CocoaError(.userCancelled), URLError(.cancelled)] as [any Error] {
            model.filePickerFailed(error)
            #expect(model.errorMessage == nil)
        }
        let denied = CocoaError(.fileReadNoPermission, userInfo: [NSLocalizedDescriptionKey: "PRIVATE/test.csv"])
        model.filePickerFailed(denied)
        #expect(model.errorMessage == "Нет доступа к выписке. Проверьте разрешения и выберите файл ещё раз.")
        #expect(model.phase == .idle)
        await model.open(folder.appendingPathComponent("нет-файла.csv"))
        #expect(model.phase == .failed("Файл выписки не найден. Выберите его ещё раз."))
        await model.open(try file("broken.pdf", "not a PDF"))
        #expect(model.phase == .failed("Не удалось открыть PDF."))
    }

    @Test("Если не разобрана ни одна строка CSV, сохраняются причины, номера строк и данные")
    func emptyCSVWithWarnings() async throws {
        let warnings = [
            ParseWarning(line: 2, reason: .unreadableRow("30.02.2026;МАГАЗИН 50%;-10,15")),
            ParseWarning(line: 3, reason: .unreadableAmount),
        ]
        let model = makeModel(FakeParser(rows: [], warnings: warnings))
        await model.open(try file("test.csv", "Дата;Описание;Сумма\n30.02.2026;МАГАЗИН 50%;-10,15\n01.03.2026;SHOP;?\n"))
        #expect(model.phase == .failed("Нет операций для импорта.", warnings: warnings))
        #expect(warnings[0].localizedMessage() == "Строка 2: Не удалось разобрать операцию: 30.02.2026;МАГАЗИН 50%;-10,15")
        #expect(warnings[1].localizedMessage() == "Строка 3: Не удалось разобрать сумму операции")
        #expect(model.plan == nil)
    }

    @Test("Перевод между одноимёнными счетами разных банков показывает подписи в порядке движения денег",
          arguments: [false, true], [false, true])
    func accountTitlesTransfer(incoming: Bool, foreign: Bool) async throws {
        let card = Account(name: "Карта", kind: .card, currency: .byn, bankID: "test.bank",
                           maskedNumber: "1234", createdAt: Self.day)
        let other = Account(name: card.name, kind: .card, currency: foreign ? .usd : .byn, bankID: "other.bank",
                            maskedNumber: "1234", createdAt: Self.day)
        let unrelated = Account(name: card.name, kind: .card, currency: .eur, createdAt: Self.day.addingTimeInterval(-1))
        for item in [card, other, unrelated] { try await accounts.save(item) }
        let amount = Money(minorUnits: incoming ? 300 : -300, currency: .byn)
        let original = Money(minorUnits: incoming ? 100 : -100, currency: .usd)
        try await transactions.save([FinanceTransaction(
            accountID: other.id, bookedAt: Self.day, amount: (foreign ? original : amount).negated,
            merchantRaw: "Перевод", source: .imported
        )])
        let row = ParsedRow(bookedAt: Self.day, amount: amount, originalAmount: foreign ? original : nil,
                            description: "Перевод")
        let model = makeModel(FakeParser(rows: [row]))
        await model.open(try file())
        let plan = try #require(model.plan)
        let link = try #require(plan.links.first)
        let titles = PreviewAccountTitles(model.targetAccounts, proposed: model.proposedAccount,
                                          allAccounts: model.accounts, plan: plan)
        let (from, to) = incoming ? (other, card) : (card, other)
        #expect(titles[card] != titles[other])
        let picker = PreviewAccountTitles(model.targetAccounts, proposed: model.proposedAccount)
        #expect(titles[card] == picker[card])
        if foreign {
            #expect(titles[card] == card.name)
        } else {
            #expect(titles[other] == picker[other])
        }
        #expect(titles.title(for: link) == "\(titles[from]) → \(titles[to])")
        #expect(Set(titles.accounts.map(\.id)) == Set(model.targetAccounts.map(\.id)))
        #expect(titles.accounts.count == (foreign ? 1 : 2))
        #expect(model.target == .existing(card.id))
    }

    /// До выбора счёта переводы скрыты. После выбора к двум одноимённым получателям
    /// добавляются более старые карты других валют, в том числе с именем из самого списка.
    @Test("Смена получателя и появление переводов в USD и EUR не меняют подписи карт BYN",
          arguments: [false, true])
    func accountTitlesSwitch(collidingName: Bool) async throws {
        func card(_ currency: Currency, _ seconds: TimeInterval, name: String = "Карта", mask: String = "1234") -> Account {
            Account(name: name, kind: .card, currency: currency, bankID: currency == .byn ? "test.bank" : "other.bank",
                    maskedNumber: mask, createdAt: Self.day.addingTimeInterval(seconds))
        }
        let first = card(.byn, 0), second = card(.byn, 1)
        let usd = card(.usd, -1)
        let expected = PreviewAccountTitles([first, second], proposed: nil)
        let eur = card(.eur, -2, name: collidingName ? expected[second] : first.name, mask: "5678")
        for item in [usd, second, eur, first] { try await accounts.save(item) }

        func credit(_ account: Account) -> FinanceTransaction {
            FinanceTransaction(accountID: account.id, bookedAt: Self.day,
                               amount: Money(minorUnits: 100, currency: account.currency),
                               merchantRaw: "Перевод", source: .imported)
        }
        let usdCredit = credit(usd), eurCredit = credit(eur)
        try await transactions.save([usdCredit])
        let rows = [usdCredit, eurCredit].map { payment in
            ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: -300, currency: .byn),
                      originalAmount: payment.amount.negated, description: "Перевод")
        }
        let model = makeModel(FakeParser(rows: rows))
        await model.open(try file())
        try #require(model.target == .choose)
        let proposed = try #require(model.proposedAccount)
        let initial = PreviewAccountTitles(model.targetAccounts, proposed: proposed)
        let choices = [first, second, proposed]
        #expect(initial[second] == expected[second] && initial[first] != initial[second])

        for (step, target) in [second, first, second].enumerated() {
            if step == 1 { try await transactions.save([eurCredit]) }
            await model.setTarget(.existing(target.id))
            let plan = try #require(model.plan)
            let others = step == 0 ? [usd] : [usd, eur]
            try #require(Set(plan.links.map(\.incoming.accountID)) == Set(others.map(\.id)))
            let titles = PreviewAccountTitles(model.targetAccounts.reversed(), proposed: proposed,
                                              allAccounts: model.accounts.reversed(), plan: plan)
            #expect(titles.accounts.map(\.id) == [first.id, second.id])
            #expect(choices.map { titles[$0] } == choices.map { initial[$0] })
            #expect(titles[usd] != first.name)
            let accounts: [Account] = choices + others
            let names: [String] = accounts.map { titles[$0] }
            let uniqueCount = Set(names).count
            #expect(uniqueCount == accounts.count)
            #expect(model.target == .existing(target.id) && plan.account.id == target.id)
            for link in plan.links {
                let other = try #require(others.first { $0.id == link.incoming.accountID })
                #expect(titles.title(for: link) == "\(initial[target]) → \(titles[other])")
            }
        }
    }

    @Test("Новый кошелёк различим в переводе и не попадает в выбор получателя", arguments: [false, true])
    func accountTitlesWallet(sameName: Bool) async throws {
        let reserved = Account(name: "№1 · Наличные", kind: .card, currency: .byn)
        if sameName {
            try await accounts.save(reserved)
            try await accounts.save(Account(name: "Наличные", kind: .card, currency: .byn,
                                            bankID: "test.bank", maskedNumber: "1234"))
        }
        let cash = ParsedRow(bookedAt: Self.day, amount: Money(minorUnits: -500, currency: .byn),
                             description: "ATM BLR MINSK 1")
        let model = makeModel(FakeParser(rows: [cash]))
        await model.open(try file())
        let plan = try #require(model.plan)
        let wallet = try #require(plan.newWallets.first)
        let link = try #require(plan.links.first)
        let titles = PreviewAccountTitles(model.targetAccounts, proposed: model.proposedAccount,
                                          allAccounts: model.accounts, plan: plan)
        #expect(!titles.accounts.contains { $0.id == wallet.id })
        #expect(titles[plan.account] != titles[wallet])
        #expect(titles.title(for: link) == "\(titles[plan.account]) → \(titles[wallet])")
        if !sameName {
            #expect(titles[plan.account] == "Новый: \(plan.account.name)" && model.target == .new)
            return
        }

        #expect(titles[plan.account] == "Наличные" && titles[reserved] == reserved.name)
        await model.setIncluded(false, link: link)
        let updated = try #require(model.plan)
        let excluded = try #require(updated.links.first)
        try #require(excluded.isExcluded && updated.newWallets.isEmpty)
        let after = PreviewAccountTitles(model.targetAccounts, proposed: model.proposedAccount,
                                         allAccounts: model.accounts, plan: updated)
        #expect(after[plan.account] == titles[plan.account] && after[reserved] == reserved.name)
        #expect(after[wallet] == titles[wallet] && after[wallet] != after[reserved])
        #expect(after[plan.account] != after[wallet])
        #expect(after.title(for: excluded) == "\(after[plan.account]) → \(after[wallet])")
        #expect(model.target == .existing(plan.account.id))
    }

    #if os(macOS)
    /// SwiftPM запускает тесты без ресурсов приложения. Компилируем тот же каталог,
    /// выбираем язык явно и не меняем AppleLanguages процесса или системы.
    private func importBundles() throws -> (ru: Bundle, en: Bundle) {
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let catalog = directory.appendingPathComponent("../../../../MoneyTalks/Localizable.xcstrings").standardizedFileURL
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        tool.arguments = ["xcstringstool", "compile", catalog.path, "--output-directory", folder.path]
        try tool.run()
        tool.waitUntilExit()
        try #require(tool.terminationStatus == 0)
        let ru = try #require(Bundle(url: folder.appendingPathComponent("ru.lproj")))
        let en = try #require(Bundle(url: folder.appendingPathComponent("en.lproj")))
        return (ru, en)
    }

    @Test("Подписи одноимённых счетов за одну минуту различимы и сохраняют порядок при перестановке")
    func accountTitlesOrder() throws {
        let (ru, en) = try importBundles()
        let first = Account(id: .init(UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
                            name: "Main", kind: .card, currency: .byn, maskedNumber: "•• 0042", createdAt: Self.day)
        var second = first
        second.id = .init(UUID(uuidString: "00000000-0000-0000-0000-000000000002")!)
        var later = first
        later.id = .init(UUID(uuidString: "00000000-0000-0000-0000-000000000000")!)
        later.createdAt.addTimeInterval(1)
        let unique = Account(name: "Обзор", kind: .current, currency: .byn, createdAt: Self.day.addingTimeInterval(-1))
        let proposed = Account(name: first.name, kind: .card, currency: .byn)
        let ordered = [unique, first, second, later]
        let locale = Locale(identifier: "ru_BY")
        let date = first.createdAt.formatted(.dateTime.day().month().year().hour().minute().locale(locale))
        for input in [ordered, ordered.reversed(), [later, first, unique, second]] {
            let russian = PreviewAccountTitles(input, proposed: proposed, bundle: ru, locale: locale)
            let english = PreviewAccountTitles(input, proposed: proposed, bundle: en, locale: locale)
            #expect(russian.accounts.map(\.id) == ordered.map(\.id))
            #expect(english.accounts.map(\.id) == ordered.map(\.id))
            for (index, account) in [first, second, later].enumerated() {
                #expect(russian[account] == "№\(index + 1) · Main · создан \(date)")
                #expect(english[account] == "#\(index + 1) · Main · created \(date)")
            }
            #expect(english[unique] == unique.name && russian[unique] == unique.name)
            #expect(russian[proposed] == "Новый: Main" && english[proposed] == "New: Main")
        }
    }

    @Test("Превью использует только сокращённые маски и не повторяет цифры, уже видимые в имени")
    func accountTitlesMasks() throws {
        let first = Account(name: "Карта", kind: .card, currency: .byn, maskedNumber: "0042")
        let second = Account(name: "Карта", kind: .card, currency: .byn, maskedNumber: "•• 5678")
        let invalid = Account(name: "Карта", kind: .card, currency: .byn, maskedNumber: "1234567890123456")
        let named = Account(name: "Банк •• 1234", kind: .card, currency: .byn, maskedNumber: "•• 1234")
        let other = Account(name: named.name, kind: .card, currency: .byn)
        let titles = PreviewAccountTitles([first, second, invalid, named, other], proposed: nil)
        #expect(titles[first].contains("Карта •• 0042"))
        #expect(titles[second].contains("Карта •• 5678"))
        #expect(!titles[invalid].contains("••") && !titles[invalid].contains("12345678"))
        #expect(titles[named].components(separatedBy: "•• 1234").count == 2)
        #expect(PreviewAccountTitles([first], proposed: second)[first] == "Карта")
    }

    @Test("После добавления масок, дат и номеров подписи остаются разными, включая имена пользователя и новый счёт")
    func accountTitlesCollisions() throws {
        let (ru, en) = try importBundles()
        let locale = Locale(identifier: "ru_BY")
        let date = Self.day.formatted(.dateTime.day().month().year().hour().minute().locale(locale))
        func card(_ name: String, _ seconds: TimeInterval, _ digits: String? = nil) -> Account {
            Account(name: name, kind: .card, currency: .byn, maskedNumber: digits,
                    createdAt: Self.day.addingTimeInterval(seconds))
        }
        let cards = [card("Карта", 0, "0042"), card("Карта", 1, "5678"),
                     card("Карта •• 0042", 2, "0042"), card("Карта •• 0042", 3, "0042")]
        let proposed = card("Карта", 4)
        for (bundle, number, created, new) in [(ru, "№", "создан", "Новый"), (en, "#", "created", "New")] {
            let base = "Карта •• 0042 · \(created) \(date)"
            let manual = [card("\(number)1 · \(base)", 5), card("\(number)2 · \(base)", 6)]
            let conflict = card("\(new): Карта", 7)
            for accounts in [cards, cards + manual + [conflict]] {
                let titles = PreviewAccountTitles(accounts, proposed: proposed, bundle: bundle, locale: locale)
                let reversed = PreviewAccountTitles(accounts.reversed(), proposed: proposed, bundle: bundle, locale: locale)
                let visible = accounts + [proposed]
                #expect(Set(visible.map { titles[$0] }).count == visible.count)
                #expect(visible.map { titles[$0] } == visible.map { reversed[$0] })
                #expect(titles[proposed] == "\(new): Карта")
                if accounts.contains(conflict) {
                    #expect(titles[conflict] != titles[proposed])
                    #expect(manual.map { titles[$0] } == manual.map(\.name))
                    #expect(titles[cards[0]] == "\(number)3 · \(base)")
                }
            }
        }
    }

    @Test("Сверка холдов различает выбор пары, отдельный платёж и отсрочку на обоих языках")
    func holdReviewLocalization() throws {
        let (ru, en) = try importBundles()
        let labels = [
            ("Это тот же платёж", "Same payment"),
            ("Отдельная операция", "Separate transaction"),
            ("Отложить", "Decide later"),
            ("Для этой строки нужен ответ", "Choose an option for this row"),
            ("Закрыть превью без импорта", "Close the preview without importing"),
        ]
        for (key, translation) in labels {
            #expect(ru.localizedString(forKey: key, value: nil, table: nil) == key)
            #expect(en.localizedString(forKey: key, value: nil, table: nil) == translation)
        }
        let row = 17, hold = 3
        let context: String.LocalizationValue = "Строка \(row), платёж в обработке №\(hold)"
        #expect(String(localized: context, bundle: ru) == "Строка 17, платёж в обработке №3")
        #expect(String(localized: context, bundle: en) == "Row 17, pending payment #3")
        let name = "Кафе 50% %@"
        let category: String.LocalizationValue = "Ваша категория · \(name) (скрыта)"
        #expect(String(localized: category, bundle: ru) == "Ваша категория · Кафе 50% %@ (скрыта)")
        #expect(String(localized: category, bundle: en) == "Your category · Кафе 50% %@ (hidden)")
    }

    @Test("Все причины предупреждений переводятся, а язык и регион выбираются независимо")
    func localizedWarnings() throws {
        let (ru, en) = try importBundles()
        // В UTC ещё 30 октября, в Минске уже 31 октября.
        let date = Date(timeIntervalSince1970: 1_793_394_000)
        let us = Locale(identifier: "en_US")
        let by = Locale(identifier: "ru_BY")
        let cases: [(ParseWarning.Reason, String)] = [
            (.unreadableTransaction(number: 7, details: "A | 12,00"), "transaction #7: A | 12,00"),
            (.unreadableRow("SHOP;12,00"), "transaction: SHOP;12,00"),
            (.invalidDate(number: 5, value: "30.02"), "transaction #5: 30.02"),
            (.invalidDates(number: 6, posted: "31.04", booked: "01.05"), "invalid date: 31.04 | 01.05"),
            (.unreadableAmount, "transaction amount"),
            (.unreadableOriginalAmount(number: 3), "original currency for transaction #3"),
            (.uncertainColumns(number: 2, currency: "CCY", mcc: "MCC"), "“CCY” and “MCC”"),
            (.uncertainText(words: 4), "word count: 4"),
            (.missingHeader(page: 2), "page 2"),
            (.noReconciliation, "no balances or totals"),
            (.balanceMismatch(expected: 12, actual: 10), "Expected 12, calculated 10"),
            (.closingMismatch(expected: 10, actual: 8), "Expected 10, calculated 8"),
            (.runningBalanceMismatch(previous: 10, change: -1, balance: 8), "Adding -1 to 10 does not give 8"),
            (.turnoverMismatch(income: 1, expense: 2, actualIncome: 3, actualExpense: 4),
             "income of 1 and expenses of 2. The calculated amounts are 3 and 4"),
            (.creditsMismatch(credited: 1, debited: 2, actualCredit: 3, actualDebit: 4),
             "credits of 1 and debits of 2. The calculated amounts are 3 and 4"),
            (.debitsMismatch(debited: 2, credited: 1, actualDebit: 4, actualCredit: 3),
             "debits of 2 and credits of 1. The calculated amounts are 4 and 3"),
            (.commissionMismatch(expected: 12, actual: 10), "The statement shows 12 and the transactions add up to 10"),
            (.principalRepayment, "Principal repayment"),
            (.overdraftRepayments(count: 2), "Skipped: 2"),
            (.settledOverdraft(count: 6), "Skipped: 6"),
            (.outstandingOverdraft(net: -12), "(-12)"),
            (.commission(amount: -2, description: "SHOP"), "cashback of -2"),
            (.otherCurrencies(selected: "BYN", skippedCount: 3, skipped: ["USD", "EUR"]),
             "The BYN section is selected for import. Skipped: 3 in USD, EUR"),
            (.blockedAmounts(count: 2, periodEnd: nil), "not imported (2)"),
            (.blockedAmounts(count: 3, periodEnd: date), "starting on 10/31/2026"),
            (.pendingTransactions(count: 4, earliest: date), "pending: 4"),
            (.deferredHolds(count: 5), "deferred (5)"),
            (.ambiguousHolds(count: 2), "uncertain matches were deferred (2)"),
            (.unassignedFragment(page: 4), "Page 4."),
            (.unassignedAmount(page: 2), "The adjacent rows were skipped."),
            (.deferredTransactions(count: 2), "deferred (2)"),
        ]
        for (reason, fragment) in cases {
            let warning = ParseWarning(reason: reason)
            let russian = warning.localizedMessage(bundle: ru, locale: by)
            let english = warning.localizedMessage(bundle: en, locale: us)
            #expect(russian == warning.message)
            #expect(english.contains(fragment))
            #expect(!english.contains(/[А-Яа-яЁё]/))
        }
        let pending = ParseWarning(reason: .pendingTransactions(count: 1, earliest: date), isInformational: true)
        #expect(pending.localizedMessage(bundle: en, locale: by).contains("starting on 31.10.2026"))
        #expect(pending.localizedMessage(bundle: ru, locale: us).contains("начиная с 10/31/2026"))
        #expect(pending.isInformational)
    }

    @Test("Сверка сохраняет копейки у предельных сумм при смене языка и региона")
    func largeAmounts() throws {
        let (ru, en) = try importBundles()
        let limit = Decimal(Int64.max) / 100
        let warning = ParseWarning(reason: .balanceMismatch(expected: limit, actual: limit - Decimal(1) / 100))
        for bundle in [ru, en] {
            for id in ["en_US", "ru_US", "en_BY", "ru_BY"] {
                let locale = Locale(identifier: id)
                let grouping = try #require(locale.groupingSeparator)
                let decimal = try #require(locale.decimalSeparator)
                let text = warning.localizedMessage(bundle: bundle, locale: locale)
                    .replacingOccurrences(of: grouping, with: "")
                #expect(text.contains("92233720368547758\(decimal)07"))
                #expect(text.contains("92233720368547758\(decimal)06"))
            }
        }
    }

    @Test("Оригинальные заголовки, значения, проценты и описания никогда не становятся ключами перевода")
    func verbatimFields() throws {
        let (ru, en) = try importBundles()
        let field = "Сумма"
        let value = "Кафе %@ 50% «Обзор»"
        let error = ParseError.invalidValue(line: 17, field: field, value: value)
        #expect(ImportModel.message(for: error, bundle: en) == "Could not read the statement: line 17, Сумма “\(value)”.")
        #expect(ImportModel.message(for: error, bundle: ru) == "Не удалось разобрать выписку: строка 17, Сумма «\(value)».")
        let header = ParseError.missingColumn("Шапка таблицы")
        #expect(ImportModel.message(for: header, bundle: en) == "Could not read the statement: “Шапка таблицы” not found.")
        #expect(ImportModel.message(for: ParseError.missingTableHeader, bundle: en).contains("table header is missing"))
        let warning = ParseWarning(line: 12, reason: .commission(amount: Decimal(-15) / 10, description: value))
        let english = warning.localizedMessage(bundle: en, locale: Locale(identifier: "ru_BY"))
        let russian = warning.localizedMessage(bundle: ru, locale: Locale(identifier: "en_US"))
        #expect(english == "Line 12: The fee or cashback of -1,5 was not recorded separately. Check the amount for “\(value)”.")
        #expect(russian == "Строка 12: Комиссия/Money-back -1.5 не выделена в отдельную операцию: проверьте сумму «\(value)»")
        let columns = ParseWarning(reason: .uncertainColumns(number: 1, currency: "Валюта", mcc: "МСС"))
        #expect(columns.localizedMessage(bundle: en).contains("“Валюта” and “МСС”"))
        let row = ParseWarning(line: 2, reason: .unreadableRow(value))
        #expect(row.localizedMessage(bundle: en) == "Line 2: Could not read the transaction: \(value)")
    }

    @Test("PDF, CSV, системные ошибки и сохранение получают свои причины на обоих языках")
    func localizedFailures() throws {
        let (ru, en) = try importBundles()
        let failures: [(any Error, String, String)] = [
            (PDFStatementReader.Failure.unreadable, "открыть PDF", "open the PDF"),
            (PDFStatementReader.Failure.locked, "защищён паролем", "password-protected"),
            (PDFStatementReader.Failure.noText, "это скан", "looks like a scan"),
            (PDFStatementReader.Failure.rotatedPage, "повёрнутые страницы", "rotated pages"),
            (ParseError.unsupportedFormat, "для этого банка", "match the bank"),
            (ParseError.missingTableHeader, "Шапка таблицы", "table header"),
            (ParseError.missingTableColumns, "Колонки таблицы", "table columns"),
            (ParseError.amountOutOfRange, "Сумма в выписке", "An amount in the statement"),
            (ImportFileError.unsupported, "не поддерживается", "not supported"),
            (ImportFileError.unreadable, "Сохраните CSV", "Save the CSV"),
            (CocoaError(.fileReadNoPermission), "Нет доступа", "denied"),
            (CocoaError(.fileReadNoSuchFile), "не найден", "could not be found"),
            (CocoaError(.fileReadCorruptFile), "повреждён", "damaged"),
            (MoneyError.outOfRange, "допустимые пределы", "out of range"),
            (ImportCommitError.categoryDeleted, "категорий удалили", "category was deleted"),
            (ImportCommitError.categoriesChanged, "превью изменились", "preview have changed"),
            (PreviewTransferDecisions.UnavailableLink(id: UUID()), "отметки повторов", "duplicate selections"),
            (ImportCommitError.transferReviewRequired, "пары переводов", "transfer matches"),
            (ImportCommitError.stalePreview, "Операции изменились", "Transactions changed"),
            (ImportCommitError.transactionChanged, "Операции изменились", "Transactions changed"),
        ]
        for (error, russian, english) in failures {
            #expect(ImportModel.message(for: error, bundle: ru).contains(russian))
            #expect(ImportModel.message(for: error, bundle: en).contains(english))
        }
        let technical = NSError(domain: "SQL", code: 1, userInfo: [NSLocalizedDescriptionKey: "PRIVATE/test.csv"])
        let actions: [ImportModel.Action] = [
            .readFile, .pickFile, .parse, .preview, .comparePostings, .commit, .history, .accounts, .categories,
            .rollback, .restoreCategories, .deleteAccount, .forgetHint,
        ]
        for bundle in [ru, en] {
            let messages = actions.map { ImportModel.message(for: technical, during: $0, bundle: bundle) }
            #expect(Set(messages).count == actions.count)
            for message in messages {
                #expect(!message.contains("PRIVATE"))
                #expect(message.contains(/[А-Яа-яЁё]/) == (bundle == ru))
            }
        }
        #expect(ImportModel.message(for: technical, during: .comparePostings, bundle: ru)
            == "Не удалось сверить платежи. Выберите файл ещё раз.")
        #expect(ImportModel.message(for: technical, during: .comparePostings, bundle: en)
            == "Could not compare payments. Select the file again.")
        for error in [ImportCommitError.outOfSpace, CocoaError(.fileWriteOutOfSpace)] as [any Error] {
            #expect(ImportModel.message(for: error, during: .commit, bundle: en).contains("enough space"))
            #expect(ImportModel.message(for: error, during: .commit, bundle: ru).contains("Не хватает места"))
        }
    }
    #endif
}
