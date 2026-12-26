import Domain
import Foundation

public enum StatementFormat: String, Sendable, Hashable, CaseIterable {
    case csv, xlsx, pdf
}

/// Файл выписки, уже прочитанный в таблицу (CSV/XLSX) или в текст с координатами (PDF).
public struct StatementDocument: Sendable {
    public enum Content: Sendable {
        case table([[String]])
        /// PDF: строки и слова с координатами, из них парсер банка собирает таблицу (`TableExtractor`).
        case layout(TextLayout)
    }

    public var fileName: String
    public var format: StatementFormat
    public var content: Content

    public init(fileName: String, format: StatementFormat, content: Content) {
        self.fileName = fileName
        self.format = format
        self.content = content
    }
}

public struct ParserID: Hashable, Sendable, RawRepresentable, ExpressibleByStringLiteral {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { self.rawValue = value }
}

public struct BankInfo: Hashable, Sendable {
    /// Например `by.belarusbank`.
    public let id: String
    /// Постоянное имя в истории импорта. Смена языка не должна разрывать
    /// проверку пересечения периодов у уже сохранённых партий.
    public let name: String
    /// Название для интерфейса и первоначального предложения имени счёта.
    /// Пользовательские имена существующих счетов остаются без изменений.
    public var displayName: String {
        String(localized: String.LocalizationValue(stringLiteral: name))
    }
    /// ISO 3166-1 alpha-2, например `BY`.
    public let country: String

    /// У банка несколько представлений одного счёта с несовместимыми отпечатками.
    public let hasOverlappingFormats: Bool

    /// Банк определяет период и остатки по дате проведения. Само наличие нескольких
    /// форматов или заполненного поля `postedAt` этого не гарантирует.
    public let usesPostingDatesForBalance: Bool

    /// По умолчанию границы истории определяет дата операции. Дату проведения
    /// включаем только для банков с проверенным правилом формирования выписки.
    public init(
        id: String, name: String, country: String, hasOverlappingFormats: Bool = false,
        usesPostingDatesForBalance: Bool = false
    ) {
        self.id = id
        self.name = name
        self.country = country
        self.hasOverlappingFormats = hasOverlappingFormats
        self.usesPostingDatesForBalance = usesPostingDatesForBalance
    }
}

/// Что выписка говорит о счёте: по этому ищем счёт в приложении или предлагаем создать новый.
public struct AccountHint: Hashable, Sendable {
    public var maskedNumber: String?
    public var currency: Currency?

    /// Формат шапки сообщает сам парсер, в том числе когда надёжной маски в ней нет.
    public var source: ImportAccountKey.Source?

    /// Для банков с одним форматом сохраняется обычное сопоставление по маске.
    public init(maskedNumber: String? = nil, currency: Currency? = nil, source: ImportAccountKey.Source? = nil) {
        self.maskedNumber = maskedNumber
        self.currency = currency
        self.source = source
    }
}

/// Строка выписки: уже типизированная, но ещё не привязанная к счёту и категории.
public struct ParsedRow: Hashable, Sendable {
    public var bookedAt: Date
    /// Дата проведения по счёту, если она известна из выписки. В отпечаток не входит.
    public var postedAt: Date?
    /// Сумма в валюте счёта со знаком: расход отрицательный.
    public var amount: Money
    public var originalAmount: Money?
    /// Вариант сверки относится только к исходному описанию из PDF.
    /// При замене текста прежние границы печатных строк больше не действуют.
    public var description: String {
        didSet { if description != oldValue { printedPlace = nil } }
    }
    public var mcc: Int?
    /// Идентификатор операции в банке, если выписка его содержит.
    public var bankReference: String?
    /// Банк ещё не провёл операцию (холд): сумма при проведении может измениться.
    public var isPending: Bool

    /// Часть описания из переносимой колонки. Остальные колонки (например,
    /// «Оплата» у Беларусбанка) не могли переехать в соседнюю строку.
    /// При смене вёрстки проверяем прежний стык по обеим сохранённым операциям.
    /// nil у форматов без такого переноса. На сам отпечаток поле не влияет.
    package var pageDetail: String?
    /// Только Беларусбанк отмечает «Место» для сверки прежней печати.
    /// Сохраняем границу с наименованием операции. Если на листе видны
    /// только две нижние строки, предыдущая ячейка даёт вариант для проверки.
    package struct PrintedPlace: Hashable, Sendable {
        let name: String
        let detail: String
        let previous: String?
        /// Прежняя группировка строк того же PDF. Только для сверки старого отпечатка.
        let priorDescription: String?

        package init(name: String, detail: String, previous: String?, priorDescription: String? = nil) {
            self.name = name
            self.detail = detail
            self.previous = previous
            self.priorDescription = priorDescription
        }
    }

    package var printedPlace: PrintedPlace?
    /// Возможное продолжение на следующем листе. Оно не входит в описание
    /// и отпечаток. Совпадение с его участием может лишь отложить запись.
    package var unassignedPageTail: String?
    /// У БНБ строки над датой без шапки могут уже входить в следующую
    /// покупку. Помечаем оба конца стыка для проверки только этой пары.
    /// На листе с одной операцией возможны оба стыка.
    package var nextPagePrefix: String?
    package var leadingPagePrefix: String?
    /// Префикс старого описания, если колонка пуста или её значение скрыто при показе.
    /// Пустая строка означает, что при переносе оставалась только сама деталь.
    package var pageDetailPrefix: String?
    /// Тип, который прежний парсер мог скрыть при наличии описания.
    /// При переносе внутри слова распознавание типа зависело от пробелов.
    package var pageOptionalPrefix: String?
    /// В Альфе маркер карточной операции определяет, считать ли первые
    /// восемь цифр датой. На границе листа возможны оба варианта.
    package enum PageCard: Hashable, Sendable {
        /// До переноса дата могла оставаться частью текста.
        case original(text: String, postedAt: Date)
        /// Маркер удалось прочитать только с нераспределённым окончанием.
        case completed(note: String, bookedAt: Date)
    }
    package var pageCard: PageCard?

    /// Только для чтения старых отпечатков при переносе между соседними страницами.
    /// При новом импорте сохраняется исключительно актуальное описание.
    package var previousPageDescription: String?
    package var previousPageBreaks: [Int] = []
    package var previousPageDate: Date?
    /// Старая версия не принимала формат суммы в этой ячейке. Это позволяет
    /// объяснить отсутствие соседа при повторном импорте. Само по себе
    /// несовпадение описаний или отсутствие строки такого доказательства не даёт.
    package var previouslySkippedAmount = false

    public init(
        bookedAt: Date,
        postedAt: Date? = nil,
        amount: Money,
        originalAmount: Money? = nil,
        description: String,
        mcc: Int? = nil,
        bankReference: String? = nil,
        isPending: Bool = false
    ) {
        self.bookedAt = bookedAt
        self.postedAt = postedAt
        self.amount = amount
        self.originalAmount = originalAmount
        self.description = description
        self.mcc = mcc
        self.bankReference = bankReference
        self.isPending = isPending
    }
}

public struct ParsedStatement: Sendable {
    /// После проведения один из прежних отпечатков хранится только у архивного холда.
    /// При новом разбиении на страницы стык на том же месте уже не обязателен.
    package var needsHoldHistory: Bool {
        rows.contains { $0.previousPageDescription != nil || $0.pageDetail != nil }
    }

    /// Неоднозначный маркер карты может указывать на дату за пределами периода
    /// и окна холдов. Включаем в выборку и эту дату без дополнительного запаса.
    /// На сроки сопоставления холдов и переводов это не влияет.
    package func historyInterval(first: Date, last: Date) -> DateInterval {
        var start = min(first, period?.start ?? first).addingTimeInterval(-HoldMatcher.window)
        var end = max(last, period?.end ?? last).addingTimeInterval(HoldMatcher.window + 1)
        func include(_ date: Date) {
            start = min(start, date)
            // Правая граница выборки по счёту не включается.
            end = max(end, date.addingTimeInterval(1))
        }
        for row in rows {
            if let date = row.previousPageDate { include(date) }
            switch row.pageCard {
            case .original(_, let date), .completed(_, let date): include(date)
            case nil: break
            }
        }
        return DateInterval(start: start, end: end)
    }

    /// Учитываем только одну явно указанную валюту счёта. Валюта исходной покупки может отличаться.
    package func accountKey(for bank: BankInfo) -> ImportAccountKey? {
        guard bank.hasOverlappingFormats, let source = accountHint.source,
              let digits = accountHint.maskedNumber, let currency = accountHint.currency,
              !rows.isEmpty, rows.allSatisfy({ $0.amount.currency == currency }),
              [openingBalance, closingBalance].compactMap({ $0 }).allSatisfy({ $0.currency == currency })
        else { return nil }
        return ImportAccountKey(bankID: bank.id, bankName: bank.name, currency: currency, source: source, digits: digits)
    }

    public var accountHint: AccountHint
    public var period: DateInterval?
    public var openingBalance: Money?
    public var closingBalance: Money?
    public var rows: [ParsedRow]
    /// Строки, которые не удалось разобрать: показываем пользователю в превью импорта.
    public var warnings: [ParseWarning]

    public init(
        accountHint: AccountHint,
        period: DateInterval? = nil,
        openingBalance: Money? = nil,
        closingBalance: Money? = nil,
        rows: [ParsedRow],
        warnings: [ParseWarning] = []
    ) {
        self.accountHint = accountHint
        self.period = period
        self.openingBalance = openingBalance
        self.closingBalance = closingBalance
        self.rows = rows
        self.warnings = warnings
    }
}

/// Причины ошибки разбора. Служебные части таблицы переводятся отдельно от текста банка.
public enum ParseError: Error, Equatable, Sendable {
    /// Выбранный парсер не поддерживает содержимое документа.
    case unsupportedFormat
    /// Не удалось найти или восстановить шапку таблицы.
    case missingTableHeader
    /// Набор колонок в шапке не соответствует ожидаемому.
    case missingTableColumns
    /// Сумму из выписки нельзя сохранить без потери точности или смены знака.
    case amountOutOfRange
    /// Буквальный заголовок из формата банка, включая исходное написание.
    case missingColumn(String)
    /// Номер строки, название поля и его значение передаются без перевода.
    case invalidValue(line: Int, field: String, value: String)
}

/// Парсер выписки одного банка в одном формате. Только читает документ и не трогает базу.
public protocol StatementParser: Sendable {
    var id: ParserID { get }
    var bank: BankInfo { get }
    var formats: Set<StatementFormat> { get }

    /// Насколько документ похож на выписку этого банка: от 0 до 1. Должно быть быстрым.
    func confidence(for document: StatementDocument) -> Double

    func parse(_ document: StatementDocument) throws(ParseError) -> ParsedStatement
}
