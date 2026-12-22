import Domain
import Foundation
import GRDB

/// Один список допустимых типов для проверки сохранённых связей и записи по новому согласию.
/// В доменной модели неизвестный тип уже неотличим от текущего счёта.
private let hintRecipientKinds = Account.Kind.allCases.filter { $0 != .cash }.map(\.rawValue)

/// Маску и формат сверяем только для партии, создавшей счёт. Позднее пользователь
/// может явно привязать другую карту или договор к этому же счёту.
/// У Приорбанка проверяем пару кода и точности из разрешённых для ключа валют.
/// У других банков сохраняем прежний допуск в два знака.
private let checkedImportAccountHints: SQL = {
    let currencies = Currency.supported.map { currency -> SQL in
        "(\(currency.code), \(currency.minorUnitDigits))"
    }.joined(separator: ", ")
    return """
        SELECT h.*, b.accountID, b.bankName,
            (b.rolledBackAt IS NOT NULL OR a.deletedAt IS NOT NULL OR a.kind NOT IN \(hintRecipientKinds)
            OR a.bankID IS NOT h.bankID OR a.currencyCode COLLATE NOCASE != h.currencyCode
            OR CASE WHEN h.bankID = 'by.priorbank'
                THEN (h.currencyCode COLLATE NOCASE, a.currencyDigits) NOT IN (VALUES \(currencies))
                ELSE a.currencyDigits != 2 END
            OR (b.createdAccount = 1 AND (b.createdAccountSource IS NOT h.source
                OR a.maskedNumber IS NOT ('•• ' || h.digits)))) AS invalid
        FROM importAccountHints h LEFT JOIN importBatches b ON b.id = h.batchID
        LEFT JOIN accounts a ON a.id = b.accountID
        """
}()

/// Первичный ключ v20 различает byn и BYN, а при выборе счёта это одна подсказка.
private let ambiguousHintKeys: SQL = """
    SELECT bankID, currencyCode COLLATE NOCASE, source, digits FROM importAccountHints
    GROUP BY bankID, currencyCode COLLATE NOCASE, source, digits HAVING COUNT(*) > 1
    """

/// После миграции v20 проверяет все привязки в одном снимке без изменения данных.
/// Возвращает `false` при недопустимой или неоднозначной привязке, передаёт ошибки чтения.
func hasValidImportAccountHints(in db: Database) throws -> Bool {
    let invalid: SQLRequest<Int> = "SELECT 1 FROM (\(checkedImportAccountHints)) WHERE invalid LIMIT 1"
    let ambiguous: SQLRequest<Int> = "SELECT 1 FROM (\(ambiguousHintKeys)) LIMIT 1"
    return try invalid.fetchOne(db) == nil && ambiguous.fetchOne(db) == nil
}

/// В транзакции рабочей базы или нового снимка забываем только непригодные привязки.
/// Сначала исключаем повреждённые строки. Если осталось несколько владельцев одного
/// ключа, не выбираем за пользователя. Счета и исходные реквизиты партий не меняем.
/// К предоставленной пользователем копии эту процедуру не применяем.
func discardInvalidImportAccountHints(in db: Database) throws {
    try db.execute(literal: """
        DELETE FROM importAccountHints WHERE batchID IN (
            SELECT batchID FROM (\(checkedImportAccountHints)) WHERE invalid
        )
        """)
    try db.execute(literal: """
        DELETE FROM importAccountHints
        WHERE (bankID, currencyCode COLLATE NOCASE, source, digits) IN (\(ambiguousHintKeys))
        """)
}

/// Ключ для чтения и явной замены связи, в том числе при повреждении после запуска.
private func matchesHint(_ key: ImportAccountKey) -> SQL {
    """
    bankID = \(key.bankID) AND currencyCode COLLATE NOCASE = \(key.currency.code)
        AND source = \(key.source.rawValue) AND digits = \(key.digits)
    """
}

extension GRDBImportRepository {
    /// Читаем выбор вместе со всеми подходящими счетами из одной версии базы.
    /// Повреждённая после запуска подсказка не участвует в выборе. Чтение её не удаляет.
    public func accountSelection(for key: ImportAccountKey) async throws -> ImportAccountSelection {
        try await database.writer.read { db in
            let live = try AccountRecord.filter(Column("deletedAt") == nil).fetchAll(db).map(\.domain)
            return try Self.accountSelection(for: key, live: live, in: db)
        }
    }

    /// При чтении и записи сравниваем код ISO без учёта регистра. Ключ в схеме v20
    /// различает регистр. До ограничения выборки отбрасываем повреждённые строки,
    /// чтобы они не скрывали действующую связь и не создавали ложную неоднозначность.
    /// При неоднозначности или несовпадении названия банка отклоняем превью.
    /// При записи сверяем тот же набор полей, что и при первом показе.
    static func accountSelection(
        for key: ImportAccountKey, live: [Account], in db: Database
    ) throws -> ImportAccountSelection {
        let candidates = Set(live.filter(key.accepts))
        let originals = try UUID.fetchSet(db, sql: """
            SELECT accountID FROM importBatches WHERE createdAccount = 1 AND createdAccountSource = ?
                AND rolledBackAt IS NULL AND bankName = ?
            """, arguments: [key.source.rawValue, key.bankName])
        let request: SQLRequest<Row> = """
            SELECT batchID, accountID, bankName FROM (\(checkedImportAccountHints))
            WHERE NOT invalid AND \(matchesHint(key)) LIMIT 2
            """
        let rows = try request.fetchAll(db)
        guard rows.count <= 1 else { throw ImportCommitError.stalePreview }
        var hint: ImportAccountSelection.Hint?
        if let row = rows.first {
            let id = Account.ID(row["accountID"])
            guard row["bankName"] == key.bankName, candidates.contains(where: { $0.id == id })
            else { throw ImportCommitError.stalePreview }
            hint = .init(accountID: id, batchID: row["batchID"])
        }
        return ImportAccountSelection(
            key: key, candidates: candidates,
            originals: Set(candidates.filter { originals.contains($0.id.rawValue) }.map(\.id)), hint: hint
        )
    }

    /// Повторная проверка не позволяет заменить реквизиты существующего счёта входящей
    /// маской. Для нового счёта в партию попадает только формат его собственной маски.
    static func validateAccountSelection(
        _ selection: ImportAccountSelection, snapshot: ImportSnapshot, batch: ImportBatch,
        accounts: [Account], transactions: [FinanceTransaction], live: [Account], in db: Database
    ) throws {
        let key = selection.key
        let writes = accounts.filter { $0.id == batch.accountID }
        guard snapshot.acceptedOverlap != nil, key.bankName == batch.bankName, batch.rolledBackAt == nil,
              writes.count <= 1, let recipient = snapshot.account ?? writes.first,
              recipient.id == batch.accountID, recipient.currency == key.currency,
              recipient.kind != .cash, recipient.deletedAt == nil,
              transactions.allSatisfy({ $0.accountID != batch.accountID || $0.amount.currency == key.currency }),
              try accountSelection(for: key, live: live, in: db) == selection
        else { throw ImportCommitError.stalePreview }

        if snapshot.rememberAccount || batch.createdAccount {
            guard key.accepts(recipient) else { throw ImportCommitError.stalePreview }
        }
        if batch.createdAccount {
            guard recipient.maskedNumber == "•• \(key.digits)" else { throw ImportCommitError.stalePreview }
        } else if let updated = writes.first {
            // При изменении остатка commitImport обновляет только сумму и ссылку на партию.
            guard batch.previousOpeningBalanceMinor != nil, updated.bankID == recipient.bankID,
                  updated.maskedNumber == recipient.maskedNumber, updated.currency == recipient.currency
            else { throw ImportCommitError.stalePreview }
        }
    }

    /// После проверки снимка и вставки партии регистрируем формат исходной маски.
    /// Без отдельного согласия ни новую маску, ни новую связь со счётом не храним.
    /// Перед созданием или заменой связи сверяем исходный тип получателя в той же
    /// транзакции. При недопустимом типе откатываем всю партию и сохраняем прежний выбор.
    /// Для замены используем уникальный идентификатор партии из проверенного снимка.
    /// Перед вставкой освобождаем ключ от повреждённых после запуска строк.
    /// Иначе вставка могла бы завершиться ошибкой или оставить две подсказки в разных регистрах.
    static func saveAccountSelection(
        _ selection: ImportAccountSelection, remember: Bool, batch: ImportBatch, in db: Database
    ) throws {
        let key = selection.key
        if batch.createdAccount {
            try db.execute(sql: "UPDATE importBatches SET createdAccountSource = ? WHERE id = ?",
                           arguments: [key.source.rawValue, batch.id])
        }
        guard remember else { return }
        let recipient = AccountRecord.filter(key: batch.accountID.rawValue)
            .filter(hintRecipientKinds.contains(Column("kind")))
        guard try !recipient.isEmpty(db) else { throw ImportCommitError.stalePreview }
        if let previous = selection.hint {
            try db.execute(sql: "UPDATE importAccountHints SET batchID = ? WHERE batchID = ?",
                           arguments: [batch.id, previous.batchID])
            guard db.changesCount == 1 else { throw ImportCommitError.stalePreview }
            return
        }
        try db.execute(literal: """
            DELETE FROM importAccountHints WHERE batchID IN (
                SELECT batchID FROM (\(checkedImportAccountHints)) WHERE invalid AND \(matchesHint(key))
            )
            """)
        try db.execute(sql: """
            INSERT INTO importAccountHints (bankID, currencyCode, source, digits, batchID) VALUES (?, ?, ?, ?, ?)
            """, arguments: [key.bankID, key.currency.code, key.source.rawValue, key.digits, batch.id])
    }

    /// Отдельное подтверждение в превью убирает только показанную подсказку.
    /// Не создаём пустую партию и не меняем историю даже при повторе того же файла.
    /// Сеанс проверяем до входа в транзакцию. В восстановленной копии могут совпасть
    /// и маска, и получатель, и идентификатор партии из старого превью.
    public func forgetAccountHint(_ selection: ImportAccountSelection) async throws {
        try await database.write { db in
            let live = try AccountRecord.filter(Column("deletedAt") == nil).fetchAll(db).map(\.domain)
            guard let hint = selection.hint,
                  try Self.accountSelection(for: selection.key, live: live, in: db) == selection
            else { throw ImportCommitError.stalePreview }
            try db.execute(sql: "DELETE FROM importAccountHints WHERE batchID = ?", arguments: [hint.batchID])
            guard db.changesCount == 1 else { throw ImportCommitError.stalePreview }
        }
    }
}
