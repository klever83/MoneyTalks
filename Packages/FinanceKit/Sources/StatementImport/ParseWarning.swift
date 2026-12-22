import Domain
import Foundation

/// Предупреждение хранит причину и данные отдельно от языка интерфейса.
/// Локализация не меняет ни равенство предупреждений, ни полноту выписки.
public struct ParseWarning: Hashable, Sendable {
    /// Номер строки в документе, начиная с единицы, если он известен.
    public var line: Int?
    /// Причина с исходными значениями из выписки или результатами сверки.
    public var reason: Reason
    /// Только явно информационное сообщение разрешает судить об отсутствии старого холда.
    public var isInformational: Bool

    /// Без явной пометки предупреждение означает, что выписка может быть неполной.
    public init(line: Int? = nil, reason: Reason, isInformational: Bool = false) {
        self.line = line
        self.reason = reason
        self.isInformational = isInformational
    }

    /// Номер операции в таблице и номер текстовой строки документа могут различаться.
    /// Заголовки, фрагменты строк и неверные даты сохраняем дословно.
    public enum Reason: Hashable, Sendable {
        /// Номер операции и исходные ячейки, включая нераспознанные значения.
        case unreadableTransaction(number: Int, details: String)
        /// Текст строки, для которой известна позиция в документе, но нет номера операции.
        case unreadableRow(String)
        /// Неверная дата из описания операции.
        case invalidDate(number: Int, value: String)
        /// Возможна ошибка в любой из двух дат. Показываем обе в порядке выписки.
        case invalidDates(number: Int, posted: String, booked: String)
        /// Не распознана сумма операции в строке документа.
        case unreadableAmount
        /// Не распознана сумма в исходной валюте операции.
        case unreadableOriginalAmount(number: Int)
        /// Дословные названия двух колонок, границы которых могут быть неточны.
        case uncertainColumns(number: Int, currency: String, mcc: String)
        /// Число слов PDF, для которых не удалось точно восстановить координаты.
        case uncertainText(words: Int)
        /// Номер страницы с ненадёжно распознанным продолжением таблицы.
        case missingHeader(page: Int)
        /// В выписке нет итогов для сверки.
        case noReconciliation
        /// Баланс в выписке и расчёт по операциям.
        case balanceMismatch(expected: Decimal, actual: Decimal)
        /// Остаток на конец периода и расчёт по операциям.
        case closingMismatch(expected: Decimal, actual: Decimal)
        /// Остатки до и после операции и изменение с учётом комиссии.
        case runningBalanceMismatch(previous: Decimal, change: Decimal, balance: Decimal)
        /// Итоги по приходу и расходу, затем расчётные суммы в том же порядке.
        case turnoverMismatch(income: Decimal, expense: Decimal, actualIncome: Decimal, actualExpense: Decimal)
        /// Выписка показывает сначала зачисления, затем списания.
        case creditsMismatch(credited: Decimal, debited: Decimal, actualCredit: Decimal, actualDebit: Decimal)
        /// Выписка показывает сначала списания, затем зачисления.
        case debitsMismatch(debited: Decimal, credited: Decimal, actualDebit: Decimal, actualCredit: Decimal)
        /// Итог общей колонки комиссий и возвратов в выписке и по операциям.
        /// Оба значения приведены по модулю после взаимозачёта.
        case commissionMismatch(expected: Decimal, actual: Decimal)
        /// Платёж по основному долгу пропущен.
        case principalRepayment
        /// Количество пропущенных погашений технического овердрафта.
        case overdraftRepayments(count: Int)
        /// Количество пропущенных взаимно погашающихся проводок.
        case settledOverdraft(count: Int)
        /// Итог по незакрытому овердрафту, проводки которого попали в операции.
        case outstandingOverdraft(net: Decimal)
        /// Сумма со знаком и исходное описание операции с комиссией или возвратом.
        case commission(amount: Decimal, description: String)
        /// Валюта выбранного блока, число пропущенных строк и коды остальных валют.
        /// В выбранном блоке может не оказаться ни одной операции для импорта.
        case otherCurrencies(selected: String, skippedCount: Int, skipped: [String])
        /// Неимпортированные блокировки. При известном периоде следующий импорт нужно начать с его последнего дня.
        case blockedAmounts(count: Int, periodEnd: Date?)
        /// Импортированные холды и дата самого раннего из них для следующей выписки.
        case pendingTransactions(count: Int, earliest: Date)
        /// В неполной выписке нельзя надёжно отличить новые платежи от проведения холдов.
        case deferredHolds(count: Int)
        /// Полная выписка всё ещё не позволяет безопасно связать строку с холдом.
        case ambiguousHolds(count: Int)
        /// До первой даты страницы остался текст, связь которого с предыдущей строкой не доказана.
        case unassignedFragment(page: Int)
        /// Сумма разделилась между листами. Соседние строки исключены из импорта.
        case unassignedAmount(page: Int)
        /// Сколько строк откладываем, включая возможные дубли на стыке страниц и холды.
        case deferredTransactions(count: Int)
    }

    /// Исходная русская диагностика парсера без префикса строки и региональных разделителей сумм.
    /// В интерфейсе используйте localizedMessage, чтобы учесть язык приложения и регион.
    public var message: String {
        String(localized: LocalizedStringResource(text(locale: nil), locale: Locale(identifier: "ru")))
    }

    /// Выбирает язык из ресурсов приложения, регион задаёт формат сумм и дат.
    /// Содержимое выписки подставляется как данные и не участвует в поиске ключа.
    public func localizedMessage(bundle: Bundle = .main, locale: Locale = .current) -> String {
        let description = String(localized: text(locale: locale), bundle: bundle, locale: locale)
        guard let line else { return description }
        return String(localized: "Строка \(line): \(description)", bundle: bundle, locale: locale)
    }

    /// Без региона воспроизводим исходную диагностику. Дата следующей выписки
    /// всегда относится к банковскому дню в Минске, даже если устройство в другом часовом поясе.
    private func text(locale: Locale?) -> String.LocalizationValue {
        func day(_ date: Date) -> String {
            date.formatted(Date.FormatStyle(
                locale: locale ?? Locale(identifier: "ru_BY"),
                calendar: Calendar(identifier: .gregorian),
                timeZone: ExchangeRateKey.minsk
            ).day(.twoDigits).month(.twoDigits).year())
        }

        func amount(_ value: Decimal) -> String {
            guard let locale else { return value.description }
            return value.formatted(.number.precision(.fractionLength(0...38)).locale(locale))
        }

        return switch reason {
        case let .unreadableTransaction(number, details):
            "Не удалось разобрать операцию №\(number): \(details)"
        case let .unreadableRow(text):
            "Не удалось разобрать операцию: \(text)"
        case let .invalidDate(number, value):
            "Неверная дата операции №\(number): \(value)"
        case let .invalidDates(number, posted, booked):
            "Не удалось разобрать операцию №\(number) из-за неверной даты \(posted) | \(booked)"
        case .unreadableAmount:
            "Не удалось разобрать сумму операции"
        case let .unreadableOriginalAmount(number):
            "Не удалось разобрать сумму в валюте операции №\(number)"
        case let .uncertainColumns(number, currency, mcc):
            "Операция №\(number): колонки «\(currency)»/«\(mcc)» прочитаны неточно, проверьте сумму в валюте операции"
        case let .uncertainText(words):
            "Положение части текста в PDF определено неточно (\(words)): проверьте описания операций"
        case let .missingHeader(page):
            "Импорт неполный. Проверьте операции на странице \(page) без шапки таблицы."
        case .noReconciliation:
            "Остатки или обороты в выписке не найдены, сверка не выполнена"
        case let .balanceMismatch(expected, actual):
            "Сумма операций не сходится с балансом выписки: ожидалось \(amount(expected)), получилось \(amount(actual))"
        case let .closingMismatch(expected, actual):
            "Сумма операций не сходится с остатком выписки: ожидалось \(amount(expected)), получилось \(amount(actual))"
        case let .runningBalanceMismatch(previous, change, balance):
            "Остаток после операции не сходится: \(amount(previous)) и \(amount(change)) дают не \(amount(balance))"
        case let .turnoverMismatch(income, expense, actualIncome, actualExpense):
            "Сумма операций не сходится с оборотами выписки: приход \(amount(income)) и расход \(amount(expense)), получилось \(amount(actualIncome)) и \(amount(actualExpense))"
        case let .creditsMismatch(credited, debited, actualCredit, actualDebit):
            "Сумма операций не сходится с оборотами выписки: поступило \(amount(credited)) и списано \(amount(debited)), получилось \(amount(actualCredit)) и \(amount(actualDebit))"
        case let .debitsMismatch(debited, credited, actualDebit, actualCredit):
            "Сумма операций не сходится с оборотами выписки: списано \(amount(debited)) и поступило \(amount(credited)), получилось \(amount(actualDebit)) и \(amount(actualCredit))"
        case let .commissionMismatch(expected, actual):
            "Итог по колонке «Комиссия/Money-back» не сходится. В выписке \(amount(expected)), по операциям \(amount(actual))"
        case .principalRepayment:
            "Гашение основного долга не влияет на баланс счёта, пропущено"
        case let .overdraftRepayments(count):
            "Погашение технического овердрафта — внутренняя проводка банка, пропущено (\(count))"
        case let .settledOverdraft(count):
            "Учёт и погашение технического овердрафта — внутренние проводки банка, пропущено (\(count))"
        case let .outstandingOverdraft(net):
            "Технический овердрафт за период не закрыт (\(amount(net))): его проводки импортированы как операции"
        case let .commission(value, description):
            "Комиссия/Money-back \(amount(value)) не выделена в отдельную операцию: проверьте сумму «\(description)»"
        case let .otherCurrencies(selected, count, skipped):
            "В контракте несколько валют счёта: для импорта выбран блок \(selected), пропущено \(count) в \(skipped.joined(separator: ", ")). Импортируйте их отдельной выпиской"
        case let .blockedAmounts(count, end?):
            "Заблокированные суммы не импортированы (\(count)): они появятся после проведения. Следующую выписку выгрузите начиная с \(day(end))"
        case let .blockedAmounts(count, nil):
            "Заблокированные суммы не импортированы (\(count)): они появятся после проведения"
        case let .pendingTransactions(count, earliest):
            "Операции в обработке (\(count)) импортированы с отметкой. Следующую выписку выгрузите начиная с \(day(earliest)), тогда они заменятся проведёнными"
        case let .unassignedAmount(page):
            "Страница \(page). Часть суммы оказалась между двумя операциями. Соседние строки пропущены. Проверьте выписку."
        case let .unassignedFragment(page):
            "Страница \(page). Непонятно, к какой операции относится фрагмент перед первой датой. Проверьте описания."
        case let .deferredTransactions(count):
            "Отложены операции (\(count)). На стыке страниц неясно, какие строки уже учтены или относятся к холдам. Эти строки не добавлены, чтобы не учесть сумму дважды."
        case let .ambiguousHolds(count):
            "Отложены операции (\(count)). Неясно, какие платежи соответствуют холдам. Эти строки не добавлены, чтобы не учесть сумму дважды."
        case let .deferredHolds(count):
            "Отложены операции (\(count)). В выписке есть пропуски. Эти строки могут относиться к холдам и не добавлены, чтобы не учесть сумму дважды."
        }
    }
}
