import Domain
import Foundation
import GRDB

private let deletedAt = Column("deletedAt")

private extension AccountRecord {
    /// При полной записи сохраняем исходный регистр того же кода валюты.
    /// Триггер истории сравнивает строки буквально и считает замену byn на BYN сменой валюты.
    /// Изменения суммы, кода или точности по-прежнему снимают привязку к партии.
    func savePreservingCurrencyCode(_ db: Database) throws {
        var record = self
        record.currencyCode = try String.fetchOne(db, sql: """
            SELECT currencyCode FROM accounts WHERE id = ? AND currencyCode COLLATE NOCASE = ?
            """, arguments: [id, currencyCode]) ?? currencyCode
        try record.save(db)
    }
}

public struct GRDBAccountRepository: AccountRepository {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func observeAccounts() -> AsyncThrowingStream<[Account], any Error> {
        database.stream(ValueObservation.tracking { db in
            try AccountRecord
                .filter(deletedAt == nil)
                .order(Column("createdAt"))
                .fetchAll(db)
                .map(\.domain)
        })
    }

    /// Проверяем начальный остаток и итог с учётом уже сохранённых операций счёта.
    public func save(_ account: Account) async throws {
        var account = account
        account.updatedAt = .now
        let record = AccountRecord(account)
        guard record.hasValidAmounts else { throw MoneyError.outOfRange }
        try await database.write { db in
            try record.savePreservingCurrencyCode(db)
            if record.deletedAt == nil { _ = try record.currentBalance(in: db) }
        }
    }

    public func deletedAccountIDs() async throws -> Set<Account.ID> {
        try await database.writer.read { db in
            Set(try AccountRecord
                .filter(deletedAt != nil)
                .select(Column("id"), as: UUID.self)
                .fetchAll(db)
                .map(Account.ID.init))
        }
    }

    /// Читаем счёт, проверяем остаток и записываем изменённые столбцы в одной транзакции.
    /// Сравниваем обе версии после одинакового преобразования в доменную модель.
    /// Тогда при переименовании нормализация кода валюты не попадёт в список изменений.
    /// Удалённую или исчезнувшую строку нельзя создать повторно через старую форму.
    public func update(_ edit: AccountEdit) async throws {
        try await database.write { db in
            let id = edit.original.id
            guard let record = try AccountRecord.fetchOne(db, key: id.rawValue), record.deletedAt == nil else {
                throw AccountEditError.changed
            }
            let balance = edit.balance == nil ? nil : try record.currentBalance(in: db)
            let current = record.domain
            var updated = try edit.applying(to: current, balance: balance)
            guard updated != current else { return }
            updated.updatedAt = .now
            try AccountRecord(updated).updateChanges(db, from: AccountRecord(current))
        }
    }

    /// Та же проверка, что при записи и восстановлении. Если старые данные несовместимы,
    /// завершаем поток ошибкой, чтобы экран не показывал частичные или округлённые суммы.
    public func observeBalances() -> AsyncThrowingStream<[Account.ID: Money], any Error> {
        database.stream(ValueObservation.tracking { db in
            var balances: [Account.ID: Money] = [:]
            let accounts = try AccountRecord.filter(deletedAt == nil).fetchCursor(db)
            while let account = try accounts.next() {
                balances[Account.ID(account.id)] = try account.currentBalance(in: db)
            }
            return balances
        })
    }

    /// Читает затрагиваемые операции только при запросе удаления конкретного счёта.
    public func deletionSnapshot(for account: Account) async throws -> AccountDeletionSnapshot {
        try await database.writer.read { db in
            let records = try transactionsForAccountDeletion(account, in: db)
            return AccountDeletionSnapshot(account: account, transactions: try Set(records.map(\.domain)))
        }
    }

    /// Первичный ключ гарантирует уникальность строк. Проверяем каждую по исходному снимку,
    /// а по числу строк замечаем исчезнувшие операции без второй копии истории в памяти.
    private static func validateDeletion(_ snapshot: AccountDeletionSnapshot, in db: Database) throws {
        let records = try transactionsForAccountDeletion(snapshot.account, in: db)
        var count = 0
        try records.forEach { record in
            guard snapshot.transactions.contains(record.domain) else { throw AccountEditError.changed }
            count += 1
        }
        guard count == snapshot.transactions.count else { throw AccountEditError.changed }
    }

    /// До первой записи сверяет исходное подтверждение, включая новые и изменённые операции.
    public func delete(_ id: Account.ID, matching snapshot: AccountDeletionSnapshot?) async throws {
        let now = Date.now
        try await database.write { db in
            if let snapshot {
                guard snapshot.account.id == id else { throw AccountEditError.changed }
                try Self.validateDeletion(snapshot, in: db)
            }
            _ = try AccountRecord
                .filter(key: id.rawValue)
                .filter(deletedAt == nil)
                .updateAll(db, deletedAt.set(to: now), Column("updatedAt").set(to: now))
            // Операции удалённого счёта не должны оставаться в ленте и в итогах.
            let transactions = TransactionRecord.filter(Column("accountID") == id.rawValue)
            let deletion = try deleteTransactions(transactions, at: now, in: db)
            try AccountRecord.validateBalances(deletion.accountIDs, in: db)
        }
    }
}

/// Собираем счета, на остаток которых могла повлиять запись. При переносе нужны оба
/// счёта, а при смене категории или заметки полный пересчёт в транзакции не нужен.
/// Смена точности меняет сумму даже при прежнем amountMinor и требует проверки остатка.
/// Один подготовленный запрос не ограничивает размер выписки числом параметров SQLite.
/// При повторе импорта тот же ID допустим после отката, освободившего
/// отпечаток. Активную или удалённую вручную строку нельзя заменить превью.
/// Вызывающая сторона проверяет итоговые остатки в той же транзакции после
/// всех замен холдов, когда в сумме уже нет двух версий одной покупки.
private func saveTransactions(
    _ records: [TransactionRecord], importing: Bool = false, in db: Database
) throws -> Set<UUID> {
    struct Previous: Decodable, FetchableRecord {
        let accountID: UUID
        let amountMinor: Int64
        let currencyCode: String
        let currencyDigits: Int
        let active: Bool
        let hasFingerprint: Bool
    }
    let previous = try db.cachedStatement(sql: """
        SELECT accountID, amountMinor, currencyCode, currencyDigits,
               deletedAt IS NULL AS active, fingerprint IS NOT NULL AS hasFingerprint
        FROM transactions WHERE id = ?
        """)
    var affected = Set<UUID>()
    for record in records {
        let old = try Previous.fetchOne(previous, arguments: [record.id])
        if importing, let old, old.active || old.hasFingerprint { throw ImportCommitError.transactionChanged }
        try record.saveDecision(in: db)
        if let old {
            if old.accountID == record.accountID, old.amountMinor == record.amountMinor,
               old.currencyCode == record.currencyCode, old.currencyDigits == record.currencyDigits,
               old.active == (record.deletedAt == nil) { continue }
            affected.insert(old.accountID)
        }
        affected.insert(record.accountID)
    }
    return affected
}

public struct GRDBTransactionRepository: TransactionRepository {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func observeTransactions(_ query: TransactionQuery) -> AsyncThrowingStream<[FinanceTransaction], any Error> {
        database.stream(ValueObservation.tracking { db in
            try Self.request(for: query).fetchAll(db).map(\.domain)
        })
    }

    public func transactions(_ query: TransactionQuery) async throws -> [FinanceTransaction] {
        try await database.writer.read { db in
            try Self.request(for: query).fetchAll(db).map(\.domain)
        }
    }

    /// Первая покупка без привязки к банковскому периоду.
    public func earliestBookedAt(accountID: Account.ID) async throws -> Date? {
        try await database.writer.read { db in
            try Self.balanceHistory(accountID: accountID, postingBank: nil, period: nil, in: db).earliest
        }
    }

    /// Минимум по всему счёту и, при повторе файла, состав периода из одного снимка базы.
    public func postingHistory(
        accountID: Account.ID, bankName: String, period: DateInterval?
    ) async throws -> (earliest: Date?, rows: [FinanceTransaction]) {
        try await database.writer.read { db in
            try Self.balanceHistory(accountID: accountID, postingBank: bankName, period: period, in: db)
        }
    }

    /// В превью и при записи выбираем дату каждой строки до поиска минимума.
    /// Первую покупку могли провести позже второй. Учитываем и другие партии
    /// за пределами выписки, даже если покупка не попадает в окно поиска холдов.
    /// Неизвестный источник, холд или проведение вне периода исходной партии
    /// не дают права отодвинуть начало истории с даты операции.
    fileprivate static func balanceHistory(
        accountID: Account.ID, postingBank: String?, period: DateInterval?, in db: Database
    ) throws -> (earliest: Date?, rows: [FinanceTransaction]) {
        let history: String
        let arguments: StatementArguments
        if let postingBank {
            history = """
                SELECT t.*, CASE WHEN t.source = ? AND t.isPending = 0
                    AND b.bankName = ? AND b.accountID = t.accountID AND b.rolledBackAt IS NULL
                    AND b.transactionCount > 0 AND t.postedAt BETWEEN b.periodStart AND b.periodEnd
                    THEN t.postedAt ELSE t.bookedAt END AS balanceDate
                FROM transactions t LEFT JOIN importBatches b ON b.id = t.importBatchID
                WHERE t.accountID = ? AND t.deletedAt IS NULL
                """
            arguments = [FinanceTransaction.Source.imported.rawValue, postingBank, accountID.rawValue]
        } else {
            history = "SELECT *, bookedAt AS balanceDate FROM transactions WHERE accountID = ? AND deletedAt IS NULL"
            arguments = [accountID.rawValue]
        }
        let earliest = try Date.fetchOne(db, sql: "SELECT MIN(balanceDate) FROM (\(history))", arguments: arguments)
        guard let period else { return (earliest, []) }
        let rows = try TransactionRecord.fetchAll(
            db, sql: "SELECT * FROM (\(history)) WHERE balanceDate BETWEEN ? AND ?",
            arguments: arguments + [period.start, period.end]
        )
        return (earliest, rows.map(\.domain))
    }

    public func save(_ transactions: [FinanceTransaction]) async throws {
        try await persist(transactions, rule: nil)
    }

    /// Для правки используем ту же сверку полных строк, что и при разборе операций.
    /// Счёт и выбранную категорию проверяем при записи. После отдельного чтения
    /// категорию могут удалить, а её строка по-прежнему удовлетворит внешнему ключу.
    public func saveFromForm(
        _ transaction: FinanceTransaction, replacing original: FinanceTransaction?, in account: Account
    ) async throws {
        guard transaction.accountID == account.id, transaction.amount.currency == account.currency,
              original == nil || original?.accountID == account.id else { throw AccountEditError.changed }
        try await persist([transaction], rule: nil, replacing: original.map { [$0] }, account: account)
    }

    public func save(_ transactions: [FinanceTransaction], with rule: CategoryRule) async throws {
        try await persist(transactions, rule: rule)
    }

    public func saveReview(
        _ transactions: [FinanceTransaction], replacing originals: [FinanceTransaction],
        rule: CategoryRule?, checking dependencies: [FinanceTransaction]
    ) async throws {
        try await persist(transactions, rule: rule, replacing: originals, checking: dependencies)
    }

    /// Обе суммы и итоговые остатки должны пройти ту же проверку, что и при восстановлении копии.
    /// Допуск проверяет `database.write` для всех путей, включая черновики из очереди.
    /// Снимки счёта и операции могут полностью совпасть с восстановленными строками.
    private func persist(
        _ transactions: [FinanceTransaction], rule: CategoryRule?,
        replacing originals: [FinanceTransaction]? = nil, checking dependencies: [FinanceTransaction] = [],
        account: Account? = nil
    ) async throws {
        let now = Date.now
        let records = transactions.map { transaction in
            var transaction = transaction
            transaction.updatedAt = now
            return TransactionRecord(transaction)
        }
        guard records.allSatisfy(\.hasValidAmounts) else { throw MoneyError.outOfRange }
        try await database.write { db in
            if let account {
                guard account.deletedAt == nil,
                      try AccountRecord.fetchOne(db, key: account.id.rawValue)?.domain == account
                else { throw AccountEditError.changed }
                if originals == nil, let record = records.first, try TransactionRecord.exists(db, key: record.id) {
                    throw TransactionReviewError.changed
                }
            }
            if let originals {
                guard originals.elementsEqual(transactions, by: { $0.id == $1.id }) else {
                    throw TransactionReviewError.changed
                }
                for before in originals + dependencies {
                    guard before.deletedAt == nil,
                          try TransactionRecord.fetchOne(db, key: before.id.rawValue)?.domain == before
                    else { throw TransactionReviewError.changed }
                }
            }
            // Проверяем итоговый выбор. Исходная ссылка уже могла устареть,
            // и это не должно мешать исправить операцию или снять категорию.
            var targets = Set(records.compactMap(\.categoryID))
            if let rule { targets.insert(rule.categoryID.rawValue) }
            guard try availableCategoryIDs(targets, in: db) == targets else {
                throw CategoryError.unavailable
            }
            if let rule { try saveCategoryRule(rule, at: now, in: db) }
            let affected = try saveTransactions(records, in: db)
            try AccountRecord.validateBalances(affected, in: db)
        }
    }

    public func fillCategories(_ transactions: [FinanceTransaction]) async throws -> Int {
        guard !transactions.isEmpty else { return 0 }
        let now = Date.now
        return try await database.write { db in
            let targets = Set(transactions.compactMap { $0.categoryID?.rawValue })
            let available = try availableCategoryIDs(targets, in: db)
            var count = 0
            for transaction in transactions {
                guard let categoryID = transaction.categoryID, available.contains(categoryID.rawValue),
                      !transaction.hasUserCategoryDecision,
                      transaction.kind != .transfer, transaction.transferPairID == nil, transaction.deletedAt == nil,
                      let current = try TransactionRecord.fetchOne(db, key: transaction.id.rawValue)?.domain
                else { continue }
                // Категоризатор дополняет исходную строку только категорией и
                // основанием. Сверяем её здесь же до UPDATE. Заметка и время её
                // правки не участвуют ни в подборе правила, ни в распознавании возврата.
                var original = transaction
                original.categoryID = nil
                original.note = current.note
                original.updatedAt = current.updatedAt
                guard current == original else { continue }
                let evidence = TransactionRecord(transaction).categoryEvidence
                count += try TransactionRecord
                    .filter(key: transaction.id.rawValue)
                    .updateAll(
                        db,
                        Column("categoryID").set(to: categoryID.rawValue),
                        Column("categoryEvidence").set(to: evidence),
                        Column("updatedAt").set(to: now)
                    )
            }
            return count
        }
    }

    public func markTransfers(_ ids: [FinanceTransaction.ID]) async throws -> Int {
        guard !ids.isEmpty else { return 0 }
        let now = Date.now
        // Условия по частям: одно длинное выражение компилятор не успевает вывести по типам.
        let uncategorized: SQLExpression = Column("categoryID") == nil && Column("categoryLocked") == false
        let notTransfer: SQLExpression = Column("kind") != FinanceTransaction.Kind.transfer.rawValue
            && Column("transferPairID") == nil
        let notDeclined: SQLExpression = Column("transferDeclined") == false && deletedAt == nil
        return try await database.write { db in
            try TransactionRecord
                .filter(keys: ids.map(\.rawValue))
                .filter(uncategorized)
                .filter(notTransfer)
                .filter(notDeclined)
                .clearingDecisions(
                    db,
                    Column("kind").set(to: FinanceTransaction.Kind.transfer.rawValue),
                    Column("updatedAt").set(to: now)
                )
        }
    }

    public func delete(_ id: FinanceTransaction.ID) async throws {
        let now = Date.now
        try await database.write { db in
            let deletion = try deleteTransactions(TransactionRecord.filter(key: id.rawValue), at: now, in: db)
            try AccountRecord.validateBalances(deletion.accountIDs, in: db)
        }
    }

    /// Удалённые пользователем операции и подтверждённые повторы одинаково
    /// защищены от повторной загрузки, пока соответствующий импорт не отменён.
    public func fingerprints(accountID: Account.ID) async throws -> Set<String> {
        try await importFingerprints(accountID: accountID).all
    }

    /// Отпечатки и их происхождение читаются в одной транзакции. Между
    /// выборками нельзя потерять причину пропуска из-за параллельного отката.
    public func importFingerprints(accountID: Account.ID) async throws -> ImportFingerprints {
        try await database.writer.read { db in
            try Self.importFingerprints(accountID: accountID, in: db)
        }
    }

    /// История привязана к счёту. Дата покупки может лежать за пределами
    /// окна поиска переводов, поэтому исходный отпечаток читаем здесь же.
    fileprivate static func importFingerprints(accountID: Account.ID, in db: Database) throws -> ImportFingerprints {
        let original = try Row.fetchCursor(db, sql: """
            SELECT fingerprint, importBatchID FROM transactions
            WHERE accountID = ? AND fingerprint IS NOT NULL
            """, arguments: [accountID.rawValue])
        var exact = Set<String>()
        var batches: [String: UUID] = [:]
        while let row = try original.next() {
            let key: String = row["fingerprint"]
            exact.insert(key)
            if let batch: UUID = row["importBatchID"] { batches[key] = batch }
        }
        let rows = try Row.fetchCursor(db, sql: """
            SELECT e.fingerprint, e.transactionID, e.batchID, t.fingerprint AS original
            FROM importPostingExclusions e JOIN transactions t ON t.id = e.transactionID
            WHERE e.accountID = ?
            """, arguments: [accountID.rawValue])
        var confirmed: [String: ImportFingerprints.Confirmation] = [:]
        while let row = try rows.next() {
            confirmed[row["fingerprint"]] = ImportFingerprints.Confirmation(
                transactionID: FinanceTransaction.ID(row["transactionID"]),
                originalFingerprint: row["original"], batchID: row["batchID"]
            )
        }
        var result = ImportFingerprints(exact: exact, confirmed: confirmed)
        result.batches = batches
        return result
    }

    fileprivate static func request(for query: TransactionQuery) -> QueryInterfaceRequest<TransactionRecord> {
        var visible: SQLExpression = deletedAt == nil
        if query.includeSupersededHolds {
            visible = visible || (Column("supersededByBatchID") != nil && Column("isPending") == true)
        }
        if let keys = query.repeatedPostings {
            guard query.accountID != nil else { return TransactionRecord.none() }
            visible = keys.contains(Column("fingerprint")) && Column("isPending") == false
                && Column("source") == FinanceTransaction.Source.imported.rawValue
        }
        var request = TransactionRecord.filter(visible)
        if let accountID = query.accountID {
            request = request.filter(Column("accountID") == accountID.rawValue)
        }
        if let ids = query.importBatchIDs {
            request = request.filter(ids.contains(Column("importBatchID")))
        }
        if let interval = query.interval {
            request = request.filter(Column("bookedAt") >= interval.start && Column("bookedAt") < interval.end)
        }
        request = request.order(Column("bookedAt").desc)
        if let limit = query.limit {
            request = request.limit(limit)
        }
        return request
    }
}

public struct GRDBCategoryRepository: CategoryRepository {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func observeCategories() -> AsyncThrowingStream<[FinanceCategory], any Error> {
        database.stream(ValueObservation.tracking { db in
            try Self.request.fetchAll(db).map(\.domain)
        })
    }

    public func categories() async throws -> [FinanceCategory] {
        try await database.writer.read { db in
            try Self.request.fetchAll(db).map(\.domain)
        }
    }

    /// Сохраняет категорию. Подкатегорий два уровня: родитель — неудалённая категория верхнего уровня
    /// того же типа, а у самой категории с родителем не может быть своих подкатегорий.
    public func save(_ category: FinanceCategory) async throws {
        var updated = category
        updated.updatedAt = .now
        let record = CategoryRecord(updated)
        let category = updated
        try await database.write { db in
            if let parentID = category.parentID {
                guard parentID != category.id,
                      let parent = try CategoryRecord.filter(key: parentID.rawValue).filter(deletedAt == nil).fetchOne(db),
                      parent.parentID == nil,
                      parent.kind == category.kind.rawValue,
                      try CategoryRecord.filter(Column("parentID") == category.id.rawValue && deletedAt == nil).fetchCount(db) == 0
                else { throw CategoryError.invalidParent }
            }
            try record.save(db)
        }
    }

    public func delete(_ id: FinanceCategory.ID) async throws {
        let now = Date.now
        try await database.write { db in
            guard let category = try CategoryRecord.fetchOne(db, key: id.rawValue), category.deletedAt == nil else { return }
            guard category.systemKey == nil else { throw CategoryError.systemCategoryCannotBeDeleted }
            let ids = [id.rawValue] + (try CategoryRecord
                .filter(Column("parentID") == id.rawValue && deletedAt == nil)
                .select(Column("id"), as: UUID.self)
                .fetchAll(db))
            _ = try CategoryRecord
                .filter(keys: ids)
                .updateAll(db, deletedAt.set(to: now), Column("updatedAt").set(to: now))
            // Операции остаются без категории и без закрепления: правила смогут подобрать новую.
            _ = try TransactionRecord
                .filter(ids.contains(Column("categoryID")))
                .clearingDecisions(
                    db,
                    Column("categoryID").set(to: nil),
                    Column("categoryLocked").set(to: false),
                    Column("updatedAt").set(to: now)
                )
            _ = try CategoryRuleRecord
                .filter(ids.contains(Column("categoryID")) && deletedAt == nil)
                .updateAll(db, deletedAt.set(to: now), Column("updatedAt").set(to: now))
        }
    }

    fileprivate static var request: QueryInterfaceRequest<CategoryRecord> {
        CategoryRecord
            .filter(deletedAt == nil)
            .order(Column("kind"), Column("sortOrder"))
    }
}

/// Проверяет выбранные категории в той же транзакции, где записывается решение.
/// Скрытие оставляет ссылку действующей. Внешний ключ сам по себе не обнаружит мягкое удаление.
private func availableCategoryIDs(_ ids: Set<UUID>, in db: Database) throws -> Set<UUID> {
    guard !ids.isEmpty else { return [] }
    let rows = try CategoryRecord.filter(keys: ids).filter(deletedAt == nil)
        .select(Column("id"), as: UUID.self).fetchAll(db)
    return Set(rows)
}

/// Повтор того же ответа не меняет дату решения и не вызывает лишний UPDATE.
private func saveCategoryRule(_ rule: CategoryRule, at now: Date, in db: Database) throws {
    let previous = try CategoryRuleRecord.fetchOne(db, key: rule.id.rawValue)
    if let previous, previous.deletedAt == nil, previous.domain == rule { return }
    try CategoryRuleRecord(rule, createdAt: previous?.createdAt ?? now, updatedAt: now).save(db)
}

public struct GRDBCategoryRuleRepository: CategoryRuleRepository {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func rules() async throws -> [CategoryRule] {
        try await database.writer.read { db in try Self.rules(in: db) }
    }

    fileprivate static func rules(in db: Database) throws -> [CategoryRule] {
        try CategoryRuleRecord
            .filter(deletedAt == nil)
            .order(Column("createdAt"))
            .fetchAll(db)
            .compactMap(\.domain)
    }

    /// Для готового снимка операций достаточно двух полей каталога.
    /// Скрытие категории не меняет сторону прежнего назначения.
    public func categoryKinds() async throws -> [FinanceCategory.ID: FinanceCategory.Kind] {
        try await database.writer.read { db in
            let rows = try Row.fetchCursor(db, sql: "SELECT id, kind FROM categories WHERE deletedAt IS NULL")
            var kinds: [FinanceCategory.ID: FinanceCategory.Kind] = [:]
            while let row = try rows.next() {
                kinds[FinanceCategory.ID(row["id"])] = FinanceCategory.Kind(rawValue: row["kind"]) ?? .expense
            }
            return kinds
        }
    }

    /// При свёртке одинаковых строк разделяем холды, проведения и основания
    /// назначения. Иначе автоматическая строка может скрыть личный ответ.
    /// Проверку снимка категории и прежних ключей оставляем общей проекции истории.
    public func merchantHistory(
        for keys: Set<String>, excludingHolds: Set<FinanceTransaction.ID>
    ) async throws -> MerchantHistory {
        guard !keys.isEmpty else { return MerchantHistory() }
        return try await database.writer.read { db in
            try Self.merchantHistory(for: keys, excludingHolds: excludingHolds, in: db)
        }
    }

    /// Холды различаем по ID до исключения. Идентичный ответ на другом счёте
    /// должен по-прежнему ограничивать перенос. Проведения сворачиваем как раньше.
    fileprivate static func merchantHistory(
        for keys: Set<String>, excludingHolds: Set<FinanceTransaction.ID>, in db: Database
    ) throws -> MerchantHistory {
        let rows = try Row.fetchCursor(db, sql: """
            SELECT t.*, c.kind AS categoryKind FROM transactions t
            JOIN categories c ON c.id = t.categoryID
            WHERE t.deletedAt IS NULL
              AND (t.isPending = 0 OR t.categoryLocked = 1 OR t.categoryEvidence IS NOT NULL)
              AND t.kind != 'transfer' AND t.transferPairID IS NULL AND t.amountMinor != 0
            GROUP BY t.merchantRaw, t.amountMinor < 0, t.mcc, t.categoryID,
                     t.isPending, t.categoryLocked, t.categoryEvidence, CASE WHEN t.isPending THEN t.id END
            """)
        var history = MerchantHistory()
        while let row = try rows.next() {
            let item = try TransactionRecord(row: row).domain
            if item.isPending, excludingHolds.contains(item.id) { continue }
            let kind = FinanceCategory.Kind(rawValue: row["categoryKind"]) ?? .expense
            let side = MerchantHistory.side(of: item, categoryKind: kind)
            history.record(item, key: RuleMerchantKey(item), side: side, matching: keys)
        }
        return history
    }

    public func save(_ rule: CategoryRule) async throws {
        let now = Date.now
        try await database.write { db in
            guard try !availableCategoryIDs([rule.categoryID.rawValue], in: db).isEmpty else {
                throw CategoryError.unavailable
            }
            try saveCategoryRule(rule, at: now, in: db)
        }
    }

    public func delete(_ id: CategoryRule.ID) async throws {
        let now = Date.now
        try await database.write { db in
            _ = try CategoryRuleRecord
                .filter(key: id.rawValue)
                .updateAll(db, deletedAt.set(to: now), Column("updatedAt").set(to: now))
        }
    }
}

public struct GRDBImportRepository: ImportRepository {
    /// Превью и транзакция импорта привязаны к одному сеансу.
    public var session: DatabaseSession { database.session }

    let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    /// Сохраняет решения о повторах и добровольную подсказку в той же транзакции, что и партию.
    /// Перед первой записью проверяет принятые пары, включая обе стороны из одной выписки.
    /// Ошибка записи любого платежа или перевода отменяет и новые отпечатки.
    /// Даже без снимка до записи проверяет суммы счёта, операций и истории отката.
    /// Текущий остаток проверяет после последнего изменения, до фиксации транзакции.
    /// При заполнении базы сообщает об этом через ImportCommitError.outOfSpace.
    public func commitImport(
        batch: ImportBatch?,
        accounts: [Account],
        transactions: [FinanceTransaction],
        links: [TransferLink],
        supersededHolds: [FinanceTransaction.ID],
        snapshot: ImportSnapshot?
    ) async throws {
        let now = Date.now
        let batchRecord = batch.map(ImportBatchRecord.init)
        let accountRecords = accounts.map { account in
            var account = account
            account.updatedAt = now
            return AccountRecord(account)
        }
        let transactionRecords = transactions.map { transaction in
            var transaction = transaction
            transaction.updatedAt = now
            return TransactionRecord(transaction)
        }
        guard batchRecord?.hasValidAmounts != false, accountRecords.allSatisfy(\.hasValidAmounts),
              transactionRecords.allSatisfy(\.hasValidAmounts) else { throw MoneyError.outOfRange }
        let categoryIDs = Set(transactionRecords.compactMap(\.categoryID))
        try await writeImport { db in
            if let snapshot {
                guard let batch, snapshot.supersededHoldIDs == Set(supersededHolds) else {
                    throw ImportCommitError.stalePreview
                }
                // Сначала проверяем всю историю. Обновить превью из-за одной
                // ручной правки можно, только если внешние данные всё ещё актуальны.
                let live = try AccountRecord.filter(deletedAt == nil).fetchAll(db).map(\.domain)
                try Self.validate(snapshot, batch: batch, accounts: accounts, transactions: transactions, live: live, in: db)
                if let transfers = snapshot.transfers, !transfers.inserted.isEmpty {
                    try Self.validateTransfers(transfers, transactions: transactions, links: links, live: live, in: db)
                } else if !links.isEmpty {
                    throw ImportCommitError.transactionChanged
                }
                if let window = snapshot.holdWindow {
                    guard window.ready, !batch.createdAccount,
                          supersededHolds.count == snapshot.supersededHoldIDs.count,
                          supersededHolds.count == snapshot.supersededHolds.count else {
                        throw ImportCommitError.stalePreview
                    }
                    let posted = transactions.lazy.filter {
                        $0.accountID == batch.accountID && $0.importBatchID == batch.id && !$0.isPending
                    }.map(\.id)
                    let pending = try TransactionRecord.filter(Column("accountID") == batch.accountID.rawValue)
                        .filter(deletedAt == nil && Column("isPending") == true)
                        .filter(Column("bookedAt") >= window.interval.start && Column("bookedAt") < window.interval.end)
                        .fetchAll(db).map(\.domain)
                    guard Set(pending) == window.pending, window.postings.isSubset(of: Set(posted)) else {
                        throw ImportCommitError.stalePreview
                    }
                }
            }
            // Внешний ключ не защищает от мягкого удаления после показа превью.
            if !categoryIDs.isEmpty {
                let activeCount = try CategoryRecord.filter(keys: categoryIDs).filter(deletedAt == nil).fetchCount(db)
                guard activeCount == categoryIDs.count else { throw ImportCommitError.categoryDeleted }
            }
            // Наблюдение за справочником не видит решения на другом счёте.
            // Проверяем правила и историю в той же транзакции до первой записи.
            if let snapshot, snapshot.categoryCheck != nil || !snapshot.previewSelections.isEmpty {
                let catalog = try GRDBCategoryRepository.request.fetchAll(db).map(\.domain)
                // Уведомление о скрытии может запоздать, даже когда все строки
                // закреплены вручную и автоматический подбор не запускался.
                if !snapshot.previewSelections.isEmpty {
                    let visible = Set(FinanceCategory.visible(catalog).map(\.id))
                    guard snapshot.previewSelections.values.allSatisfy(visible.contains) else {
                        throw ImportCommitError.categoriesChanged
                    }
                }
                if let check = snapshot.categoryCheck {
                    let rules = try GRDBCategoryRuleRepository.rules(in: db)
                    let valid = try check(transactions, rules, catalog) { keys in
                        try GRDBCategoryRuleRepository.merchantHistory(
                            for: keys, excludingHolds: snapshot.supersededHoldIDs, in: db
                        )
                    }
                    guard valid else { throw ImportCommitError.categoriesChanged }
                }
            }
            // Существующий счёт, которому выписка меняет остаток, обновляем точечно
            // после вставки партии: владелец остатка ссылается на неё внешним ключом.
            let balanceBatch = batchRecord?.previousOpeningBalanceMinor == nil ? nil : batchRecord
            for record in accountRecords where record.id != balanceBatch?.accountID {
                try record.savePreservingCurrencyCode(db)
            }
            // После счетов: у партии внешний ключ на счёт, а счёт может быть новым.
            try batchRecord?.insert(db)
            if let batch, let snapshot {
                if let selection = snapshot.accountSelection {
                    try Self.saveAccountSelection(selection, remember: snapshot.rememberAccount, batch: batch, in: db)
                }
                for (id, row) in snapshot.excludedPostings {
                    try db.execute(sql: """
                        INSERT INTO importPostingExclusions (batchID, accountID, fingerprint, transactionID)
                        VALUES (?, ?, ?, ?)
                        """, arguments: [batch.id, batch.accountID.rawValue, row.fingerprint, id.rawValue])
                }
            }
            if let balanceBatch {
                try balanceBatch.applyOpeningBalance(from: accountRecords, in: db)
            }
            var affected = try saveTransactions(transactionRecords, importing: true, in: db)
            affected.formUnion(accountRecords.map(\.id))
            for link in links {
                // Проверяем актуальную строку внутри той же транзакции. Признак
                // прямого ответа может лежать и во вложенном снимке холда.
                guard let current = try TransactionRecord.fetchOne(db, key: link.transactionID.rawValue),
                      current.domain.canLinkAutomatically else { throw ImportCommitError.transactionChanged }
                if let batch {
                    // Если это уже был отдельный перевод, откат должен вернуть именно этот тип.
                    try db.execute(sql: """
                        INSERT INTO importPriorTransfers (batchID, transactionID, pairID)
                        SELECT ?, id, ? FROM transactions WHERE id = ? AND kind = ?
                        """, arguments: [batch.id, link.pairID, link.transactionID.rawValue, FinanceTransaction.Kind.transfer.rawValue])
                }
                let changed = try TransactionRecord
                    .filter(key: link.transactionID.rawValue)
                    .updateAll(
                        db,
                        Column("kind").set(to: FinanceTransaction.Kind.transfer.rawValue),
                        Column("transferPairID").set(to: link.pairID),
                        Column("categoryID").set(to: nil),
                        Column("updatedAt").set(to: now)
                    )
                guard changed == 1 else { throw ImportCommitError.transactionChanged }
                try current.restoreChannel(in: db)
            }
            for id in supersededHolds {
                let hold = TransactionRecord.filter(key: id.rawValue)
                    .filter(deletedAt == nil && Column("isPending") == true)
                guard let owner = try hold.select(Column("accountID"), as: UUID.self).fetchOne(db) else {
                    throw ImportCommitError.transactionChanged
                }
                affected.insert(owner)
                let changed = try hold.updateAll(
                    db,
                    deletedAt.set(to: now),
                    Column("supersededByBatchID").set(to: batch?.id),
                    Column("updatedAt").set(to: now)
                )
                guard changed == 1 else { throw ImportCommitError.transactionChanged }
            }
            if let batch { affected.insert(batch.accountID.rawValue) }
            try AccountRecord.validateBalances(affected, in: db)
        }
    }

    /// Перехватываем SQLITE_FULL снаружи транзакции: место может закончиться
    /// как при вставке строк, так и при фиксации. Остальные ошибки передаём без изменений.
    private func writeImport(_ updates: @Sendable (Database) throws -> Void) async throws {
        do {
            try await database.write(updates)
        } catch DatabaseError.SQLITE_FULL {
            throw ImportCommitError.outOfSpace
        }
    }

    /// Любая новая строка, включая снятый перевод и операцию кошелька, должна
    /// принадлежать этой партии. Проверяем ID вне зависимости от даты и отпечатка
    /// до первой записи. Только откат партии того же счёта освобождает постоянный ID.
    /// Строка выписки и сторона кошелька сохраняют свои роли, сам удалённый
    /// кошелёк при повторном импорте может быть создан с новым ID.
    private static func validateNewTransactions(
        _ transactions: [FinanceTransaction], batch: ImportBatch, in db: Database
    ) throws {
        let target = batch.accountID.rawValue
        var onStatementAccount: [UUID: Bool] = [:]
        for row in transactions {
            guard row.importBatchID == batch.id,
                  onStatementAccount.updateValue(row.accountID == batch.accountID, forKey: row.id.rawValue) == nil
            else { throw ImportCommitError.stalePreview }
        }
        // Ограничиваем число параметров SQLite при больших выписках.
        let limit = 500
        var rolledBack = Set<UUID>()
        for start in stride(from: 0, to: transactions.count, by: limit) {
            let ids = transactions[start..<min(start + limit, transactions.count)].map(\.id.rawValue)
            for old in try TransactionRecord.filter(keys: ids).fetchAll(db) {
                guard onStatementAccount[old.id] == (old.accountID == target),
                      old.deletedAt != nil, old.fingerprint == nil, let batchID = old.importBatchID
                else { throw ImportCommitError.stalePreview }
                if rolledBack.insert(batchID).inserted {
                    guard let prior = try ImportBatchRecord.fetchOne(db, key: batchID),
                          prior.accountID == target, prior.rolledBackAt != nil
                    else { throw ImportCommitError.stalePreview }
                }
            }
        }
    }

    /// Конкурентов проверяем в очереди GRDB до любых изменений, в том числе для нового счёта.
    /// Передаём строки после ручных правок, чтобы занятый платёж не отвёл конкурента от пары.
    private static func validateTransfers(
        _ transfers: any ImportTransferSnapshot, transactions: [FinanceTransaction],
        links: [TransferLink], live: [Account], in db: Database
    ) throws {
        let insertedIDs = Set(transfers.inserted.map(\.id))
        let linkedIDs = Set(links.map(\.transactionID))
        let pairIDs = Set(transfers.inserted.compactMap(\.transferPairID))
        let sides = transactions.filter {
            insertedIDs.contains($0.id) || linkedIDs.contains($0.id) || $0.transferPairID.map(pairIDs.contains) == true
        }
        guard links.count == transfers.links.count, Set(links) == transfers.links,
              sides.count == transfers.inserted.count, Set(sides) == transfers.inserted else {
            throw ImportCommitError.stalePreview
        }
        let query = TransactionQuery(interval: transfers.interval)
        let recent = try GRDBTransactionRepository.request(for: query).fetchAll(db).map(\.domain)
        let currencies = Dictionary(uniqueKeysWithValues: live.map { ($0.id, $0.currency) })
        for row in recent where linkedIDs.contains(row.id) {
            guard currencies[row.accountID] == row.amount.currency else { throw ImportCommitError.stalePreview }
        }
        try transfers.validateHistory(recent, newTransactions: transactions, check: .commit)
    }

    /// В транзакции до записи счёта сверяем всю историю файла с исходным снимком.
    /// Повторяем правило выбора даты из превью на всей истории. При отдельном
    /// исправлении остатка дополнительно проверяем обе границы периода включительно.
    /// Мягкое удаление или правка суммы могут не менять отпечатки и первую дату.
    private static func validate(
        _ snapshot: ImportSnapshot, batch: ImportBatch, accounts: [Account],
        transactions: [FinanceTransaction], live: [Account], in db: Database
    ) throws {
        let walletIDs = Set(transactions.map(\.accountID)).subtracting([batch.accountID])
        let target = accounts.first { $0.id == batch.accountID }
        let related = live.filter {
            walletIDs.contains($0.id) || (batch.createdAccount && $0.bankID == target?.bankID && $0.currency == target?.currency)
        }
        guard Set(related) == snapshot.relatedAccounts else { throw ImportCommitError.stalePreview }
        try validateNewTransactions(transactions, batch: batch, in: db)
        if let selection = snapshot.accountSelection {
            try validateAccountSelection(selection, snapshot: snapshot, batch: batch,
                                         accounts: accounts, transactions: transactions, live: live, in: db)
        } else if snapshot.rememberAccount {
            throw ImportCommitError.stalePreview
        }
        // Сначала проверяем сам факт изменения истории, независимо от доступности счёта.
        // Только неизменное предупреждение о недоступном счёте допускает ручной выбор.
        guard snapshot.file?.fileHash == batch.fileHash else { throw ImportCommitError.stalePreview }
        if let file = snapshot.file {
            guard try fileSnapshot(fileHash: file.fileHash, in: db) == file else { throw ImportCommitError.stalePreview }
            if let previous = file.latest, previous.bankName == batch.bankName, previous.accountID != batch.accountID,
               live.contains(where: {
                   $0.id == previous.accountID && $0.kind != .cash && $0.currency == (snapshot.account ?? target)?.currency
               }) {
                throw ImportCommitError.stalePreview
            }
        }
        if let accepted = snapshot.acceptedOverlap {
            guard let period = batch.period, let currency = (snapshot.account ?? target)?.currency else {
                throw ImportCommitError.stalePreview
            }
            let batches = try ImportBatchRecord
                .filter(Column("rolledBackAt") == nil && Column("bankName") == batch.bankName)
                .fetchAll(db).map(\.domain)
            let current = ImportBatch.overlaps(in: batches, accounts: live, bankName: batch.bankName,
                                               currency: currency, period: period)
            guard Set(current.map(\.id)) == accepted else { throw ImportCommitError.stalePreview }
            try validatePostings(snapshot, batch: batch, overlapping: current, transactions: transactions, in: db)
        } else if !snapshot.excludedPostings.isEmpty {
            throw ImportCommitError.stalePreview
        }
        for account in accounts where account.id != snapshot.account?.id {
            guard try !AccountRecord.exists(db, key: account.id.rawValue) else { throw ImportCommitError.stalePreview }
        }
        if batch.createdAccount {
            guard snapshot.account == nil, target != nil else { throw ImportCommitError.stalePreview }
            return
        }
        guard let original = snapshot.account,
              live.first(where: { $0.id == batch.accountID }) == original else { throw ImportCommitError.stalePreview }
        let history = try GRDBTransactionRepository.balanceHistory(
            accountID: batch.accountID, postingBank: snapshot.usesPostingDatesForBalance ? batch.bankName : nil,
            period: snapshot.openingBalanceRows == nil ? nil : batch.period, in: db
        )
        guard history.earliest == snapshot.earliest else { throw ImportCommitError.stalePreview }
        if let rows = snapshot.openingBalanceRows {
            guard batch.isOpeningBalanceCorrection, batch.period != nil, !rows.isEmpty,
                  transactions.isEmpty, batch.duplicateCount == rows.count,
                  Set(history.rows) == rows else { throw ImportCommitError.stalePreview }
            // Для пересекающихся форматов acceptedOverlap задан даже при пустом списке.
            // Снимок файла уже сверен в этой транзакции, включая скрытые изменения истории.
            if original.bankID == nil || snapshot.acceptedOverlap != nil {
                guard let file = snapshot.file, ImportBatch.confirmsSource(
                    in: file.activeBatches, bankName: batch.bankName, accountID: batch.accountID, rows: rows
                ) else { throw ImportCommitError.stalePreview }
            }
        }
        for hold in snapshot.supersededHolds {
            guard try TransactionRecord.fetchOne(db, key: hold.id.rawValue)?.domain == hold else {
                throw ImportCommitError.stalePreview
            }
        }
        let fingerprints = try GRDBTransactionRepository.importFingerprints(accountID: batch.accountID, in: db)
        guard fingerprints.exact == snapshot.fingerprints, fingerprints.confirmed == snapshot.confirmedPostings,
              snapshot.holdBatches.map({ $0 == fingerprints.batches }) ?? true else {
            throw ImportCommitError.stalePreview
        }
    }

    /// Повторяем запрос превью до вставки партии. Одних отпечатков недостаточно:
    /// при правке описания, даты, суммы или мягком удалении они не меняются.
    private static func validatePostings(
        _ snapshot: ImportSnapshot, batch: ImportBatch, overlapping: [ImportBatch],
        transactions: [FinanceTransaction], in db: Database
    ) throws {
        guard let reviewed = snapshot.reviewedPostings else {
            guard snapshot.excludedPostings.isEmpty else { throw ImportCommitError.stalePreview }
            return
        }
        let query = TransactionQuery.postings(in: Set(overlapping.map(\.id)))
        let current = try GRDBTransactionRepository.request(for: query).fetchAll(db).map(\.domain)
        guard Set(current) == reviewed else { throw ImportCommitError.stalePreview }
        guard !snapshot.excludedPostings.isEmpty else { return }
        guard !batch.createdAccount, let account = snapshot.account else { throw ImportCommitError.stalePreview }
        let targetBatches = Set(overlapping.filter { $0.accountID == account.id }.map(\.id))
        let byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        var used = snapshot.fingerprints.union(transactions.compactMap(\.fingerprint))
        for (id, incoming) in snapshot.excludedPostings {
            guard !snapshot.usedPostingIDs.contains(id), let saved = byID[id],
                  let savedBatch = saved.importBatchID, targetBatches.contains(savedBatch),
                  saved.accountID == account.id, incoming.accountID == account.id,
                  incoming.amount.currency == account.currency, incoming.importBatchID == batch.id,
                  let key = PostingKey(saved), PostingKey(incoming) == key,
                  let fingerprint = incoming.fingerprint, snapshot.confirmedPostings[fingerprint] == nil,
                  used.insert(fingerprint).inserted
            else { throw ImportCommitError.stalePreview }
        }
    }

    public func observeBatches() -> AsyncThrowingStream<[ImportBatch], any Error> {
        database.stream(ValueObservation.tracking { db in
            try ImportBatchRecord
                .filter(Column("rolledBackAt") == nil)
                .filter(sql: Self.liveAccountsFilter)
                .order(Column("importedAt").desc)
                .fetchAll(db)
                .map(\.domain)
        })
    }

    /// Читаем историю точного файла и состояние его получателей до показа превью.
    public func fileSnapshot(fileHash: String) async throws -> ImportFileSnapshot {
        try await database.writer.read { db in try Self.fileSnapshot(fileHash: fileHash, in: db) }
    }

    /// Повторяем это же чтение внутри транзакции записи. Не отбрасываем партии по типу,
    /// валюте или удалению счёта. Даже отменённая партия отличает старое превью от нового.
    private static func fileSnapshot(fileHash: String, in db: Database) throws -> ImportFileSnapshot {
        let batches = try ImportBatchRecord.filter(Column("fileHash") == fileHash).fetchAll(db)
        let recipients = Set(batches.lazy.filter { $0.rolledBackAt == nil }.map(\.accountID))
        let accounts = try AccountRecord.filter(keys: recipients).fetchAll(db)
        return ImportFileSnapshot(fileHash: fileHash, batches: batches.map(\.domain), accounts: accounts.map(\.domain))
    }

    /// Партии удалённых счетов не показываются и не считаются повтором: их операции удалены вместе со счётом.
    private static let liveAccountsFilter = "accountID IN (SELECT id FROM accounts WHERE deletedAt IS NULL)"

    /// Убирает связи с партией до снятия отпечатков операций. Подсказка, которую
    /// пользователь позднее переназначил в другом импорте, остаётся у новой партии.
    /// Удаление платежа пользователем отдельно от отката сохраняет защиту от повторов.
    /// Проверка полного остатка выполняется только после возврата холдов и начальной суммы.
    @discardableResult
    public func rollback(_ batchID: UUID) async throws -> [FinanceTransaction] {
        let now = Date.now
        return try await database.write { db -> [FinanceTransaction] in
            guard let batch = try ImportBatchRecord.fetchOne(db, key: batchID), batch.rolledBackAt == nil else { return [] }
            try db.execute(sql: "DELETE FROM importAccountHints WHERE batchID = ?", arguments: [batchID])
            // Освобождаем и отпечатки этой выписки, и ссылки на её платежи из других выписок.
            try db.execute(sql: """
                DELETE FROM importPostingExclusions WHERE batchID = ?
                    OR transactionID IN (SELECT id FROM transactions WHERE importBatchID = ?)
                """, arguments: [batchID, batchID])
            let batchTransactions = TransactionRecord.filter(Column("importBatchID") == batchID)
            let deletion = try deleteTransactions(batchTransactions, at: now, in: db)
            // Без отпечатка удалённая операция не считается дублем: выписку можно загрузить заново.
            // Холды партии, которые заменил более поздний импорт, к нему больше не привязаны:
            // его откат не должен вернуть холд откаченной выписки.
            _ = try batchTransactions
                .updateAll(db, Column("fingerprint").set(to: nil), Column("supersededByBatchID").set(to: nil))
            // Возвращаем заменённые или снятые холды только на действующие счета.
            let holds = TransactionRecord.filter(Column("supersededByBatchID") == batchID)
                .filter(sql: Self.liveAccountsFilter)
            var affected = deletion.accountIDs
            affected.insert(batch.accountID)
            affected.formUnion(try holds.select(Column("accountID"), as: UUID.self).fetchSet(db))
            _ = try holds.updateAll(
                db,
                deletedAt.set(to: nil),
                Column("supersededByBatchID").set(to: nil),
                Column("updatedAt").set(to: now)
            )
            try db.execute(sql: "DELETE FROM importPriorTransfers WHERE batchID = ?", arguments: [batchID])
            // Сначала освобождаем место в уникальном индексе активных преемников.
            var rolledBack = batch
            rolledBack.rolledBackAt = now
            try rolledBack.update(db)
            try batch.rollbackOpeningBalance(at: now, in: db)
            try AccountRecord.validateBalances(affected, in: db)
            return deletion.released
        }
    }
}

private extension ImportBatchRecord {
    /// При повторе выписки регистр кода в копии может отличаться от доменного.
    /// Точность счёта и прежний остаток должны совпадать с подтверждёнными в превью.
    func applyOpeningBalance(from accounts: [AccountRecord], in db: Database) throws {
        guard let account = accounts.first(where: { $0.id == accountID }),
              appliedOpeningBalanceMinor == nil || appliedOpeningBalanceMinor == account.openingBalanceMinor
        else { throw ImportCommitError.transactionChanged }

        try db.execute(sql: """
            UPDATE importBatches
            SET previousOpeningBalanceBatchID = (SELECT openingBalanceBatchID FROM accounts WHERE id = ?),
                appliedOpeningBalanceMinor = ?
            WHERE id = ?
            """, arguments: [accountID, account.openingBalanceMinor, id])

        // Если после превью остаток изменился, отменяем весь импорт, включая запись истории.
        try db.execute(sql: """
            UPDATE accounts SET openingBalanceMinor = ?, openingBalanceBatchID = ?, updatedAt = ?
            WHERE id = ? AND openingBalanceMinor = ? AND currencyCode COLLATE NOCASE = ?
                AND currencyDigits = ? AND deletedAt IS NULL
            """, arguments: [
                account.openingBalanceMinor, id, account.updatedAt, accountID,
                previousOpeningBalanceMinor, account.currencyCode, account.currencyDigits,
            ])
        guard db.changesCount == 1 else { throw ImportCommitError.transactionChanged }
    }

    func rollbackOpeningBalance(at now: Date, in db: Database) throws {
        guard let previous = previousOpeningBalanceMinor else { return }
        let previousID = try UUID.fetchOne(db, sql: """
            SELECT previousOpeningBalanceBatchID FROM importBatches WHERE id = ?
            """, arguments: [id])

        // Только владелец текущей версии может вернуть прежний остаток на счёт.
        try db.execute(sql: """
            UPDATE accounts SET openingBalanceMinor = ?, openingBalanceBatchID = ?, updatedAt = ?
            WHERE id = ? AND openingBalanceBatchID = ?
            """, arguments: [previous, previousID, now, accountID, id])

        // При откате из середины цепочки пропускаем эту партию у её прямого преемника.
        try db.execute(sql: """
            UPDATE importBatches SET previousOpeningBalanceMinor = ?, previousOpeningBalanceBatchID = ?
            WHERE accountID = ? AND previousOpeningBalanceBatchID = ? AND rolledBackAt IS NULL
            """, arguments: [previous, previousID, accountID, id])
    }
}
