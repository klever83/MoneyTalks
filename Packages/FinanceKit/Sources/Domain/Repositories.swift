import Foundation

/// Фильтр для выборки операций.
public struct TransactionQuery: Hashable, Sendable {
    /// Полуоткрытый период по `bookedAt` в GRDB. Начало включено, конец
    /// исключён, поэтому смежные месяцы не делят одну операцию между собой.
    public var interval: DateInterval?
    public var accountID: Account.ID?
    /// Ограничивает число строк после отбора и сортировки от новых к старым.
    public var limit: Int?
    /// nil — без ограничения, пустое множество — ни одной партии.
    package var importBatchIDs: Set<UUID>?

    /// Только при сверке старой разметки листов. Возвращает также снятые
    /// импортом холды с deletedAt. Обычная история по-прежнему их не видит.
    package var includeSupersededHolds = false

    /// Узкая выборка для нумерации повторных оплат. Только для указанного
    /// счёта и указанных отпечатков, включая удалённые пользователем покупки.
    package var repeatedPostings: Set<String>?

    /// Подтверждение в другом файле не исключает платёж из сверки.
    /// Занятые в текущей выписке платежи определяет план по её отпечаткам.
    package static func postings(in batchIDs: Set<UUID>) -> Self {
        var query = Self()
        query.importBatchIDs = batchIDs
        return query
    }

    public init(interval: DateInterval? = nil, accountID: Account.ID? = nil, limit: Int? = nil) {
        self.interval = interval
        self.accountID = accountID
        self.limit = limit
    }
}

/// Данные перед показом подтверждения удаления. Сверяем и состав, и содержимое операций,
/// поскольку встречные платежи могут оставить итог прежним.
public struct AccountDeletionSnapshot: Equatable, Sendable {
    /// Счёт, для которого открыт диалог.
    public let account: Account
    /// Включает связанные стороны переводов, которые затронет удаление.
    package let transactions: Set<FinanceTransaction>

    /// Репозиторий читает строку счёта и операции в одном снимке базы.
    package init(account: Account, transactions: Set<FinanceTransaction>) {
        self.account = account
        self.transactions = transactions
    }
}

/// Доступ к счетам и остаткам. Для правки из открытой формы сверяйте
/// её исходное состояние, иначе новый импорт может изменить начальный остаток
/// между открытием формы и подтверждением.
public protocol AccountRepository: Sendable {
    /// Поток актуального списка счетов: новое значение после каждого изменения в базе.
    func observeAccounts() -> AsyncThrowingStream<[Account], any Error>
    /// Запись полного счёта. Для правок из открытой формы используйте `update(_:)`.
    /// Если код валюты тот же, сохраняет его исходный регистр. Изменение начального
    /// остатка, валюты или её точности снимает привязку остатка к партии импорта.
    /// Недопустимый начальный или итоговый остаток отклоняет запись с `MoneyError.outOfRange`.
    func save(_ account: Account) async throws
    /// Сверяет правку с текущими данными и записывает её одной транзакцией.
    /// При конфликте бросает `AccountEditError.changed` без частичного сохранения.
    /// Переименование, смена типа и повтор прежней суммы сохраняют возможность отката
    /// импортированного остатка, в том числе для строчного кода валюты из копии.
    /// При правке остатка проверяет текущую, целевую и вычисленную начальную суммы.
    /// Для суммы вне допустимого диапазона бросает `MoneyError.outOfRange`.
    func update(_ edit: AccountEdit) async throws
    /// Отдельно от списка готовит снимок для диалога удаления. Если строка счёта
    /// уже изменилась, бросает `AccountEditError.changed` до показа подтверждения.
    func deletionSnapshot(for account: Account) async throws -> AccountDeletionSnapshot
    /// Мягкое удаление. Сверяет переданный снимок счёта и затрагиваемых операций
    /// в транзакции удаления. При расхождении бросает `AccountEditError.changed` без записи.
    /// Если остаток связанного счёта нельзя сохранить точно, отменяет удаление с `MoneyError.outOfRange`.
    /// Из диалога передавайте исходный снимок, не запрашивая его повторно после подтверждения.
    func delete(_ id: Account.ID, matching snapshot: AccountDeletionSnapshot?) async throws
    /// Идентификаторы удалённых счетов: новый счёт не должен получить такой же и «воскресить» удалённый.
    func deletedAccountIDs() async throws -> Set<Account.ID>
    /// Обновляет остатки действующих счетов после каждого изменения счетов или операций.
    /// К начальному остатку прибавляет неудалённые операции с тем же кодом валюты без учёта
    /// регистра. Учитывает точность каждой суммы, в единицы счёта переводит только итог.
    /// Если точность некорректна, итог требует округления или выходит за пределы
    /// от `-Int64.max` до `Int64.max`, поток завершается с `MoneyError.outOfRange` без частичного результата.
    func observeBalances() -> AsyncThrowingStream<[Account.ID: Money], any Error>
}

public enum TransactionReviewError: Error {
    case changed
}

/// Отпечатки счёта в одном снимке базы. Только подтверждённая пользователем
/// связь указывает на пересечение форматов. Обычный точный дубль этого не доказывает.
public struct ImportFingerprints: Equatable, Sendable {
    /// Несколько выписок могут по-разному описывать один исходный платёж.
    /// Сохраняем ID партии для обнаружения отката и повторного подтверждения.
    public struct Confirmation: Equatable, Sendable {
        public let transactionID: FinanceTransaction.ID
        public let originalFingerprint: String?
        public let batchID: UUID

        public init(transactionID: FinanceTransaction.ID, originalFingerprint: String?, batchID: UUID) {
            self.transactionID = transactionID
            self.originalFingerprint = originalFingerprint
            self.batchID = batchID
        }
    }

    /// Собственные отпечатки операций, в том числе удалённых пользователем.
    public let exact: Set<String>
    /// Партии собственных отпечатков не зависят от правки даты и удаления
    /// платежа. Две строки, впервые показанные в одной выписке, независимы.
    package var batches: [String: UUID] = [:]
    /// Дополнительный отпечаток → платёж, с которым пользователь сверил строку.
    public let confirmed: [String: Confirmation]

    public init(exact: Set<String> = [], confirmed: [String: Confirmation] = [:]) {
        self.exact = exact
        self.confirmed = confirmed
    }

    package var all: Set<String> { exact.union(confirmed.keys) }
}

/// Чтение истории и запись пользовательских изменений.
///
/// Для ответа на вопрос анкеты передавайте операции, которые пользователь
/// видел при выборе. Повторное чтение перед сохранением скрывает конфликт
/// с изменением, которое произошло, пока вопрос был на экране.
public protocol TransactionRepository: Sendable {
    /// Возвращает текущую выборку и новые снимки при изменении данных.
    func observeTransactions(_ query: TransactionQuery) -> AsyncThrowingStream<[FinanceTransaction], any Error>
    /// Читает одну выборку. Последующие изменения не обновляют полученный массив.
    func transactions(_ query: TransactionQuery) async throws -> [FinanceTransaction]
    /// Записывает состояния операций без сверки с ранее показанными версиями.
    /// Изменение одной лишь точности суммы также требует проверки остатка после всей записи.
    /// Недопустимая сумма в любой из валют или итоговый остаток затронутого счёта
    /// отклоняет весь набор с `MoneyError.outOfRange`. При переносе проверяются оба счёта.
    /// Если хотя бы одна итоговая категория удалена или отсутствует, бросает `CategoryError.unavailable`.
    func save(_ transactions: [FinanceTransaction]) async throws
    /// Записывает одну операцию из формы в валюте выбранного счёта.
    /// В той же транзакции сверяет исходный счёт и, при правке, исходную операцию.
    /// Проверяет только итоговую категорию. Устаревшую ссылку в исходной строке
    /// можно заменить действующей категорией или снять, передав `nil`.
    /// Для добавления передайте `nil` вместо `original`. Идентификатор должен быть свободен.
    /// - Throws: `AccountEditError.changed` при смене или удалении счёта,
    ///   `TransactionReviewError.changed` при конфликте операций, `MoneyError.outOfRange`
    ///   при недопустимой сумме или остатке, `CategoryError.unavailable` при удалённой
    ///   или отсутствующей категории. Во время восстановления и после замены базы
    ///   прежний репозиторий отклоняет запись с `CancellationError`, даже при совпадении снимков.
    ///   При ошибке запись целиком отменяется.
    func saveFromForm(
        _ transaction: FinanceTransaction, replacing original: FinanceTransaction?, in account: Account
    ) async throws
    /// Применяет ответ по мерчанту и сохраняет правило одной транзакцией базы.
    /// При `CategoryError.unavailable` или `MoneyError.outOfRange` операция и правило остаются без изменений.
    func save(_ transactions: [FinanceTransaction], with rule: CategoryRule) async throws
    /// Атомарно сверяет исходные операции и сохраняет ответ вместе с правилом.
    ///
    /// - Parameters:
    ///   - originals: Показанные операции в том же порядке и с теми же ID, что у изменённых.
    ///   - dependencies: Строки, повлиявшие на выбор, например покупка для возврата.
    ///     Эти строки только проверяются.
    /// - Throws: ``TransactionReviewError/changed``, если состав или порядок ID различается
    ///   либо исходная операция или зависимость изменилась с момента показа.
    ///   При недопустимой сумме операции или остатке счёта бросает `MoneyError.outOfRange`.
    ///   Отсутствие или удаление категории ответа либо правила вызывает `CategoryError.unavailable`.
    ///   При ошибке не сохраняется ни одна часть ответа.
    func saveReview(
        _ transactions: [FinanceTransaction], replacing originals: [FinanceTransaction],
        rule: CategoryRule?, checking dependencies: [FinanceTransaction]
    ) async throws
    /// Скрывает операцию из активной истории. Её отпечаток продолжает
    /// защищать от повторного импорта до отката соответствующей партии.
    /// Если остаток затронутого счёта или второй стороны перевода нельзя сохранить точно,
    /// бросает `MoneyError.outOfRange` и сохраняет исходные операции.
    func delete(_ id: FinanceTransaction.ID) async throws
    /// Отпечатки операций счёта для дедупликации при импорте, включая удалённые:
    /// удалённая пользователем операция не возвращается при импорте пересекающейся выписки.
    func fingerprints(accountID: Account.ID) async throws -> Set<String>
    /// Разделяет отпечатки операций и решения о повторах для планирования импорта.
    func importFingerprints(accountID: Account.ID) async throws -> ImportFingerprints
    /// Самая ранняя дата операции без учёта проведения. Удалённые строки исключены.
    func earliestBookedAt(accountID: Account.ID) async throws -> Date?
    /// Начало всей действующей истории счёта для банка, который считает обороты по проведению.
    /// Учитываем только подтверждённое проведение из партии этого банка и счёта.
    /// Для ручных операций, холдов и строк неизвестного происхождения берём дату операции.
    /// При полном повторе `period` дополнительно запрашивает все строки закрытого периода
    /// по тому же правилу. Сам минимум периодом не ограничивается.
    func postingHistory(
        accountID: Account.ID, bankName: String, period: DateInterval?
    ) async throws -> (earliest: Date?, rows: [FinanceTransaction])
    /// Ставит категории только тем операциям, которые всё ещё её ждут: без категории, не закреплённым,
    /// не переводам и не удалённым. Передайте считанный снимок, дополненный
    /// только категорией и основанием. В транзакции записи пропускаем изменённые
    /// строки и назначения в уже удалённые категории. Правка одной заметки допустима и сохраняется.
    /// - Returns: сколько операций получили категорию.
    func fillCategories(_ transactions: [FinanceTransaction]) async throws -> Int
    /// Отмечает операции переводом без пары (`OwnTransfers`) с теми же условиями, что `fillCategories`:
    /// только тех, кто всё ещё ждёт категорию и не связан переводом.
    /// - Returns: сколько операций стали переводом.
    func markTransfers(_ ids: [FinanceTransaction.ID]) async throws -> Int
}

public extension TransactionRepository {
    /// Без сведений об исходных партиях нельзя сдвигать начало истории по дате
    /// проведения или подтверждать полный повтор для отдельной замены остатка.
    func postingHistory(
        accountID: Account.ID, bankName: String, period: DateInterval?
    ) async throws -> (earliest: Date?, rows: [FinanceTransaction]) {
        (try await earliestBookedAt(accountID: accountID), [])
    }

    /// У хранилищ без истории сверок все сохранённые отпечатки принадлежат операциям.
    func importFingerprints(accountID: Account.ID) async throws -> ImportFingerprints {
        ImportFingerprints(exact: try await fingerprints(accountID: accountID))
    }

    func saveReview(_ transactions: [FinanceTransaction], replacing originals: [FinanceTransaction], rule: CategoryRule?) async throws {
        try await saveReview(transactions, replacing: originals, rule: rule, checking: [])
    }
}

/// Хранит дерево категорий. Скрытие сохраняет связи с прошлыми операциями,
/// удаление пользовательской категории снимает эти связи.
public protocol CategoryRepository: Sendable {
    /// Все неудалённые категории, включая скрытые: скрытые нужны, чтобы показать категорию старых операций.
    func observeCategories() -> AsyncThrowingStream<[FinanceCategory], any Error>
    func categories() async throws -> [FinanceCategory]
    func save(_ category: FinanceCategory) async throws
    /// Удаляет пользовательскую категорию вместе с подкатегориями одной транзакцией базы:
    /// их операции остаются без категории (и без закрепления), правила для них удаляются.
    /// Системную категорию удалить нельзя — только скрыть.
    func delete(_ id: FinanceCategory.ID) async throws
}

public enum CategoryError: Error, Equatable, Sendable {
    /// Выбранной категории нет в базе или она удалена. Скрытая категория остаётся действующей.
    case unavailable
    case systemCategoryCannotBeDeleted
    /// Подкатегорий только два уровня: родитель должен быть верхнего уровня и того же типа.
    case invalidParent
}

/// Правила категоризации пользователя. Встроенные правила живут в коде (`BuiltInRules`) и сюда не пишутся.
public protocol CategoryRuleRepository: Sendable {
    func rules() async throws -> [CategoryRule]
    /// Направления уже назначенных категорий, включая скрытые. Позволяют
    /// распознать возвраты в готовом снимке без повторного чтения операций.
    func categoryKinds() async throws -> [FinanceCategory.ID: FinanceCategory.Kind]
    /// Категории и MCC по текущим ключам, признаки расхождения по прежним.
    /// Исключаем только холды, которые этот план заменит или отменит.
    /// Их актуальные решения войдут в историю вместе со строками проведения.
    func merchantHistory(
        for keys: Set<String>, excludingHolds: Set<FinanceTransaction.ID>
    ) async throws -> MerchantHistory
    /// Проверяет доступность категории при записи. Скрытая категория остаётся доступной.
    func save(_ rule: CategoryRule) async throws
    func delete(_ id: CategoryRule.ID) async throws
}

public extension CategoryRuleRepository {
    /// Без каталога остаются доступны только признаки самой операции и её выписки.
    func categoryKinds() async throws -> [FinanceCategory.ID: FinanceCategory.Kind] { [:] }

    func merchantHistory(for keys: Set<String>) async throws -> MerchantHistory {
        try await merchantHistory(for: keys, excludingHolds: [])
    }

    /// Хранилище одних правил без истории операций, например в превью.
    func merchantHistory(
        for keys: Set<String>, excludingHolds: Set<FinanceTransaction.ID>
    ) async throws -> MerchantHistory { MerchantHistory() }
}

/// Проставляет категории операциям по правилам.
public protocol TransactionCategorizer: Sendable {
    /// Возвращает те же операции, у которых без категории появилась подсказанная.
    /// Переводы, операции с закреплённой или уже выбранной категорией не меняются.
    func categorize(_ transactions: [FinanceTransaction]) async throws -> [FinanceTransaction]
    /// При наличии изменяемых правил вместе с результатом сохраняем в снимке
    /// способ проверить автоматические назначения перед записью этой партии.
    func categorizeForImport(
        _ transactions: [FinanceTransaction], snapshot: inout ImportSnapshot
    ) async throws -> [FinanceTransaction]
    /// Раскладка полного снимка. Назначенные операции уже переданы как контекст,
    /// поэтому повторно запрашивать их из хранилища не нужно.
    func categorizeHistory(_ transactions: [FinanceTransaction]) async throws -> [FinanceTransaction]
}

public extension TransactionCategorizer {
    /// Категоризатор без зависимостей от содержимого базы не требует повторного чтения.
    func categorizeForImport(
        _ transactions: [FinanceTransaction], snapshot: inout ImportSnapshot
    ) async throws -> [FinanceTransaction] {
        try await categorize(transactions)
    }

    /// Категоризаторам без собственного источника истории достаточно обычного вызова.
    func categorizeHistory(_ transactions: [FinanceTransaction]) async throws -> [FinanceTransaction] {
        try await categorize(transactions)
    }
}

/// Уже сохранённая операция, которая при импорте стала стороной перевода.
public struct TransferLink: Hashable, Sendable {
    public var transactionID: FinanceTransaction.ID
    public var pairID: UUID

    public init(transactionID: FinanceTransaction.ID, pairID: UUID) {
        self.transactionID = transactionID
        self.pairID = pairID
    }

    /// Обновление сохранённой стороны по принятой в превью связи.
    package init?(_ transaction: FinanceTransaction) {
        guard let pairID = transaction.transferPairID else { return nil }
        self.init(transactionID: transaction.id, pairID: pairID)
    }
}

/// При записи проверяем показанное решение целиком. При пересчёте учитываем,
/// какие строки пользователь только что вывел из поиска, включая вторую
/// сторону связи, временно скрытой из-за зачёта повтора.
package enum ImportTransferCheck: Sendable {
    case commit
    case replan(reserved: Set<FinanceTransaction.ID>)
    /// Возврат ранее скрытых пар. Сначала повторяем их подбор на исходном
    /// составе строк выписки, чтобы отделить правки превью от изменений истории.
    case resume(pairIDs: Set<UUID>)
}

/// Поиск переводов принадлежит модулю импорта. Хранилище повторяет его выборку
/// в транзакции записи и передаёт её для проверки по тем же правилам.
package protocol ImportTransferSnapshot: Sendable {
    /// Полуоткрытый период по всем счетам, покрывающий окна обеих сторон пары.
    /// Соседние операции влияют на запись, только если меняют результат подбора.
    var interval: DateInterval { get }
    /// Обе новые стороны или одна новая сторона каждой принятой автоматической пары.
    var inserted: Set<FinanceTransaction> { get }
    /// Точечные изменения ранее сохранённых сторон этих же пар.
    var links: Set<TransferLink> { get }
    /// При пересчёте и записи обе стороны снятой связи выведены из подбора пар.
    /// Новую ручную категорию, включая «Без категории», учитываем и после расчёта.
    /// При пересчёте сверяем также данные снятых связей для повторного показа.
    /// При записи изменённая сохранённая сторона снова может оказаться конкурентом.
    /// При возврате скрытых пар используем строки из их исходного снимка.
    /// Текущий состав выписки участвует уже в следующем подборе.
    func validateHistory(
        _ recent: [FinanceTransaction], newTransactions: [FinanceTransaction], check: ImportTransferCheck
    ) throws
}

/// Состояние, по которому построено превью. Проверяется в транзакции до первой записи.
///
/// Снимок фиксирует исходные данные. Для переводов дополнительно сверяем состав
/// изменений, чтобы нельзя было передать другую сторону той же пары. При ошибке
/// `ImportCommitError.stalePreview` заново прочитайте историю и постройте план.
/// Подмена снимка при сохранении старого плана скрыла бы изменения пользователя.
public struct ImportSnapshot: Sendable {
    /// В транзакции записи проверяем показанные назначения на актуальных правилах
    /// и каталоге. Чтение истории синхронное и только по нужным ключам, чтобы
    /// между проверкой и записью не мог появиться новый конфликт.
    package typealias CategoryCheck = @Sendable (
        [FinanceTransaction], [CategoryRule], [FinanceCategory], (Set<String>) throws -> MerchantHistory
    ) throws -> Bool
    package var categoryCheck: CategoryCheck?

    /// Только выборы, применённые в текущем превью. При записи они должны
    /// оставаться видимыми с учётом родителя. Ранее закреплённая категория
    /// холда может быть скрытой и по-прежнему принадлежать проведению.
    package var previewSelections: [FinanceTransaction.ID: FinanceCategory.ID] = [:]

    /// Пересчитывает подсказки после правки в превью по тому же снимку правил и истории.
    /// Принимает банковские строки в исходном порядке, без проводок кошелька.
    /// Проверка при записи дополнительно учитывает изменения за пределами превью.
    package var refreshCategories: (@Sendable ([FinanceTransaction]) throws -> [FinanceTransaction])?

    /// Счёт до пересчёта начального остатка. Для нового счёта значение равно `nil`.
    public let account: Account?
    /// Собственные отпечатки всего счёта, включая удалённые строки и даты вне выписки.
    /// Другие подтверждённые описания того же платежа проверяются отдельно.
    public let fingerprints: Set<String>
    /// При изменении связи состав отпечатков может остаться прежним.
    package let confirmedPostings: [String: ImportFingerprints.Confirmation]
    /// Исходные операции, уже зачтённые по подтверждённому отпечатку в этой загрузке.
    package let usedPostingIDs: Set<FinanceTransaction.ID>
    /// Начало действующей истории по правилу банка. Удалённые строки не ограничивают период.
    public let earliest: Date?
    /// При записи повторяем то же правило для минимума и состава периода полного повтора.
    package let usesPostingDatesForBalance: Bool
    public let relatedAccounts: Set<Account>
    public let supersededHolds: [FinanceTransaction]
    package var supersededHoldIDs: Set<FinanceTransaction.ID> { Set(supersededHolds.map(\.id)) }
    /// До применения связей сохраняем основания автоматического выбора.
    /// Снятые связи сохраняют состав исключений и при проверке конкурентов в базе.
    package var transfers: (any ImportTransferSnapshot)?

    /// Перепроверяем также невыбранные холды. Даже незначительное изменение
    /// другого кандидата может изменить выбор между проведением и новой покупкой.
    package struct HoldWindow: Sendable, Equatable {
        package let interval: DateInterval
        package let pending: Set<FinanceTransaction>
        package let postings: Set<FinanceTransaction.ID>
        package let ready: Bool

        package init(interval: DateInterval, pending: Set<FinanceTransaction>,
                     postings: Set<FinanceTransaction.ID>, ready: Bool) {
            self.interval = interval
            self.pending = pending
            self.postings = postings
            self.ready = ready
        }
    }

    package var holdWindow: HoldWindow?
    /// При проверке конкурента важно, видел ли банк холд и покупку вместе.
    /// Откат и повторная загрузка могут сохранить ключ, но поменять партию.
    package var holdBatches: [String: UUID]?

    /// Исходная история точного файла. Для партии с хешем обязателен даже пустой снимок.
    /// Повторный выбор счёта и пересчёт превью не обновляют его перед записью.
    public var file: ImportFileSnapshot?
    /// Снимок подсказки не даёт разрешения изменить её или пропустить платёж.
    package var accountSelection: ImportAccountSelection?
    /// Отдельное согласие привязано к получателю этой партии. По умолчанию ничего не меняем.
    package var rememberAccount = false
    /// Только для отдельного исправления остатка. Все действующие операции счёта
    /// за закрытый период выписки сверяются повторно в транзакции записи.
    package let openingBalanceRows: Set<FinanceTransaction>?
    /// nil — форматы банка не пересекаются. Пустое множество — пересечений в превью не было.
    package var acceptedOverlap: Set<UUID>?
    /// Исходные операции всех показанных партий. Сверяем и невыбранные строки:
    /// новая покупка той же суммы может превратить однозначную пару в спорную.
    package var reviewedPostings: Set<FinanceTransaction>?
    /// ID сохранённого платежа → пропущенная строка второй выписки, до построения связей.
    package var excludedPostings: [FinanceTransaction.ID: FinanceTransaction] = [:]

    /// Для полного повтора передайте проверенные операции периода в `openingBalanceRows`.
    /// У обычного импорта и решений по пересечению этот снимок отсутствует.
    /// При `usesPostingDatesForBalance` обе выборки берите из `postingHistory` одного банка.
    public init(
        account: Account?, fingerprints: Set<String>, earliest: Date?,
        relatedAccounts: Set<Account>, supersededHolds: [FinanceTransaction],
        confirmedPostings: [String: ImportFingerprints.Confirmation] = [:],
        usedPostingIDs: Set<FinanceTransaction.ID> = [],
        openingBalanceRows: Set<FinanceTransaction>? = nil,
        usesPostingDatesForBalance: Bool = false
    ) {
        self.account = account
        self.fingerprints = fingerprints
        self.confirmedPostings = confirmedPostings
        self.usedPostingIDs = usedPostingIDs
        self.earliest = earliest
        self.usesPostingDatesForBalance = usesPostingDatesForBalance
        self.relatedAccounts = relatedAccounts
        self.supersededHolds = supersededHolds
        self.openingBalanceRows = openingBalanceRows
    }
}

/// Причины отказа при атомарной записи импорта, не зависящие от движка хранилища.
public enum ImportCommitError: Error, Equatable, Sendable {
    /// Хранилище исчерпало доступное место. Партию можно повторить целиком после освобождения места.
    case outOfSpace
    /// Изменился счёт, кошелёк, история или основание пары переводов из превью.
    case stalePreview
    /// Не удалось применить точечную связь, снять холд или заменить остаток.
    /// При передаче связи без основания в снимке запись также отклоняется.
    case transactionChanged
    /// Категория операции удалена после подготовки превью. Перед повтором нужен пересчёт.
    case categoryDeleted
    /// Ручное назначение изменило подбор пар. Сохраняем правку в обновлённом
    /// превью и ждём согласия на новый состав переводов.
    case transferReviewRequired
    /// Изменился результат автоматической раскладки. Нужен новый показ и явное подтверждение.
    case categoriesChanged
}

/// Единица записи и отката импорта — партия. При подтверждении превью
/// передавайте исходный снимок вместе с планом, чтобы обнаружить изменения
/// счетов, операций и решений о повторах до записи.
public protocol ImportRepository: Sendable {
    /// Допуск к той же базе, которую меняет служба восстановления.
    var session: DatabaseSession { get }

    /// Сохраняет результат импорта одной транзакцией базы: партию, новые счета и операции, а у уже
    /// сохранённых операций точечно отмечает перевод (только тип, пару и категорию, остальное
    /// не трогается). При прямой записи без снимка, если операция уже удалена, связана
    /// или пользователь закрепил категорию, подтвердил её в анкете либо отказался от перевода, бросает
    /// `ImportCommitError.transactionChanged`, и не сохраняется ничего.
    /// При записи по снимку проверяет, что ID всех новых строк свободны, а строки
    /// принадлежат текущей партии. Повторно использовать ID можно после отката.
    /// Для автоматических пар из превью до записи сверяет обе стороны, включая
    /// переданные новые строки и конкурентов в окне поиска. При изменении стороны
    /// или потере однозначности возвращает `ImportCommitError.stalePreview`.
    /// Если прежнюю пару изменило только ручное решение в этом превью, возвращает
    /// `ImportCommitError.transferReviewRequired` без записи партии.
    /// Изменение автоназначений по актуальным правилам и истории продавца
    /// возвращает категории на повторное подтверждение через `ImportCommitError.categoriesChanged`.
    /// Если с момента открытия изменились партии файла или их получатели, возвращает
    /// `ImportCommitError.stalePreview` до записи, в том числе при ручном выборе другого счёта.
    /// Подсказка создаётся или заменяется только при явном согласии в снимке и вместе с партией.
    /// При запоминании неизвестный тип получателя в базе отменяет весь импорт
    /// с ошибкой `ImportCommitError.stalePreview`. Прежняя связь сохраняется.
    /// При замене сверяет владельца показанной подсказки, даже если изменился только регистр кода валюты.
    /// Повторно проверяет начало истории по тому же правилу дат, что и в превью.
    /// При отдельном исправлении остатка по этому правилу сверяет весь период с `openingBalanceRows`.
    /// Для счёта без банка и пересекающихся форматов повторно проверяет
    /// единственную исходную партию файла с операциями.
    /// Изменение даже одной операции отменяет запись вместе с партией.
    /// Подтверждённые в снимке повторы сохраняются как дополнительные отпечатки,
    /// без второй операции. Откат любой из двух партий освобождает такую пару.
    /// Холды из `supersededHolds` (проведённые или отменённые банком) удаляются; если какой-то
    /// из них уже удалён или проведён, тоже `ImportCommitError.transactionChanged`.
    /// Суммы, несовместимые с восстановлением копии, включая оба остатка партии,
    /// отклоняются с `MoneyError.outOfRange` даже при прямой записи без снимка.
    /// Перед фиксацией проверяет остатки затронутых счетов за всю историю, включая
    /// операции после выписки. При переполнении или потере точности отменяет запись вместе с партией.
    /// Если в хранилище не хватает места, вся запись отменяется с `ImportCommitError.outOfSpace`.
    func commitImport(
        batch: ImportBatch?,
        accounts: [Account],
        transactions: [FinanceTransaction],
        links: [TransferLink],
        supersededHolds: [FinanceTransaction.ID],
        snapshot: ImportSnapshot?
    ) async throws
    /// Счета подходящего банка и валюты, происхождение их масок и добровольный выбор для выписки.
    /// Регистр кода ISO не влияет на поиск. Валюта и её точность должны совпасть со счётом.
    /// Повреждённые подсказки пропускаем до проверки однозначности. Несколько действующих
    /// связей или несовпадение названия банка с партией приводят к `ImportCommitError.stalePreview`.
    func accountSelection(for key: ImportAccountKey) async throws -> ImportAccountSelection
    /// Удаляет только показанную связь, даже когда в выписке нет новых операций.
    /// Изменение выбора из другого превью требует обновить снимок. Во время восстановления
    /// и после замены базы прежний сеанс отклоняет удаление с ошибкой отмены.
    func forgetAccountHint(_ selection: ImportAccountSelection) async throws
    /// Неоткаченные партии, новые сверху.
    func observeBatches() -> AsyncThrowingStream<[ImportBatch], any Error>
    /// Читает все партии точного файла и их получателей из одной версии базы.
    /// Даже отсутствие истории фиксируется для проверки при подтверждении.
    func fileSnapshot(fileHash: String) async throws -> ImportFileSnapshot
    /// Откатывает партию одной транзакцией базы. Её операции удаляются и перестают учитываться
    /// при дедупликации, поэтому выписку можно загрузить заново. Это касается и операций партии,
    /// удалённых пользователем вручную до отката: после повторной загрузки они вернутся.
    /// Операции других выписок, связанные с ней переводом, снова становятся расходом или доходом.
    /// Возвращает прежний начальный остаток, пока отменяемая партия задаёт текущую сумму.
    /// Смена имени или типа счёта сохраняет эту связь. Ручная правка суммы разрывает её,
    /// даже если позже вручную вернуть прежнее значение.
    /// Холды, которые удалил импорт, возвращаются. Решения о повторах,
    /// связанные с платежами партии или принятые при её импорте, снимаются.
    /// Подсказка этой партии удаляется. Более новый выбор не меняется, забытый не восстанавливается.
    /// Если после всех изменений остаток нельзя сохранить в точности счёта без округления
    /// или он выходит за диапазон, бросает `MoneyError.outOfRange`.
    /// В этом случае партия, операции и подсказка сохраняются в прежнем состоянии.
    /// - Returns: операции других выписок, с которых снят перевод. Категорию при связи они потеряли,
    ///   и её стоит проставить заново по правилам.
    @discardableResult
    func rollback(_ batchID: UUID) async throws -> [FinanceTransaction]
}

public extension ImportRepository {
    /// Действующие партии файла на неудалённых счетах, от новой к старой.
    /// Для проверки источника используем тот же снимок, что и для выбора получателя.
    func batches(fileHash: String) async throws -> [ImportBatch] {
        try await fileSnapshot(fileHash: fileHash).activeBatches
    }

    /// Последняя действующая партия для предупреждения о повторе. Для подтверждения
    /// превью нужен полный снимок, включая откаты и партии удалённых счетов.
    func batch(fileHash: String) async throws -> ImportBatch? {
        try await fileSnapshot(fileHash: fileHash).latest
    }

    func commitImport(accounts: [Account], transactions: [FinanceTransaction], links: [TransferLink]) async throws {
        try await commitImport(batch: nil, accounts: accounts, transactions: transactions, links: links, supersededHolds: [])
    }

    func commitImport(
        batch: ImportBatch?, accounts: [Account], transactions: [FinanceTransaction], links: [TransferLink],
        supersededHolds: [FinanceTransaction.ID] = []
    ) async throws {
        try await commitImport(batch: batch, accounts: accounts, transactions: transactions, links: links,
                               supersededHolds: supersededHolds, snapshot: nil)
    }
}

public extension AccountRepository {
    /// Удаление по идентификатору без снимка, например при откате импорта.
    func delete(_ id: Account.ID) async throws { try await delete(id, matching: nil) }

    /// Реализация по умолчанию для хранилищ без мягкого удаления (превью, тестовые заглушки).
    func deletedAccountIDs() async throws -> Set<Account.ID> { [] }
}

public enum BackupError: Error, Equatable, Sendable {
    /// Файл не содержит пригодную для восстановления базу MoneyTalks.
    case notBackup
    /// Копия сделана более новой версией приложения: её схему эта версия не знает.
    case newerVersion
}

/// Резервная копия всей базы в файл и восстановление из неё (#69).
public protocol BackupService: Sendable {
    /// Общий с репозиториями допуск. В настройках занимаем его до проверки копии.
    var session: DatabaseSession { get }

    /// Записывает согласованный снимок базы в файл `url`.
    /// Исключает повреждённые и неоднозначные подсказки без изменения рабочей базы.
    /// Отказ от подсказки не исправляет неизвестный тип счёта. В этом случае
    /// экспорт прерывается до открытия файла назначения.
    func exportBackup(to url: URL) async throws
    /// Заменяет содержимое базы копией из `url`. Копия проверяется и доводится миграциями до
    /// текущей схемы во временном файле. До и после исправления пар переводов остатки
    /// действующих счетов должны укладываться в диапазон и точность своего счёта.
    /// Тип каждого счёта должен быть известен. У подсказки должен быть один владелец
    /// при сравнении кодов валют без учёта регистра. Для действующей подсказки Приорбанка
    /// код и точность должны соответствовать одной валюте из `Currency.supported`.
    /// Это ограничение не распространяется на счёт без подсказки или исходную валюту покупки.
    /// Иначе восстановление завершается ошибкой `BackupError.notBackup`.
    /// При отказе текущие данные не меняются.
    /// Отмена допустима до замены. После фиксации возвращаем успех даже при поздней отмене.
    func restoreBackup(from url: URL) async throws
}
