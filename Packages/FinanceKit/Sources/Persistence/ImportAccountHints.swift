import Domain
import Foundation
import GRDB

extension GRDBImportRepository {
    /// Читаем выбор вместе со всеми подходящими счетами из одной версии базы.
    public func accountSelection(for key: ImportAccountKey) async throws -> ImportAccountSelection {
        try await database.writer.read { db in
            let live = try AccountRecord.filter(Column("deletedAt") == nil).fetchAll(db).map(\.domain)
            return try Self.accountSelection(for: key, live: live, in: db)
        }
    }

    /// Повторяем поиск при записи. Учитываем только активную партию и действующий счёт.
    static func accountSelection(
        for key: ImportAccountKey, live: [Account], in db: Database
    ) throws -> ImportAccountSelection {
        let candidates = Set(live.filter(key.accepts))
        let originals = try UUID.fetchSet(db, sql: """
            SELECT accountID FROM importBatches WHERE createdAccount = 1 AND createdAccountSource = ?
                AND rolledBackAt IS NULL AND bankName = ?
            """, arguments: [key.source.rawValue, key.bankName])
        let row = try Row.fetchOne(db, sql: """
            SELECT h.batchID, b.accountID FROM importAccountHints h JOIN importBatches b ON b.id = h.batchID
            WHERE h.bankID = ? AND h.currencyCode = ? AND h.source = ? AND h.digits = ?
                AND b.rolledBackAt IS NULL AND b.bankName = ?
            """, arguments: [key.bankID, key.currency.code, key.source.rawValue, key.digits, key.bankName])
        var hint: ImportAccountSelection.Hint?
        if let row {
            let id = Account.ID(row["accountID"])
            guard candidates.contains(where: { $0.id == id }) else { throw ImportCommitError.stalePreview }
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
    static func saveAccountSelection(
        _ selection: ImportAccountSelection, remember: Bool, batch: ImportBatch, in db: Database
    ) throws {
        let key = selection.key
        if batch.createdAccount {
            try db.execute(sql: "UPDATE importBatches SET createdAccountSource = ? WHERE id = ?",
                           arguments: [key.source.rawValue, batch.id])
        }
        guard remember else { return }
        try db.execute(sql: """
            INSERT INTO importAccountHints (bankID, currencyCode, source, digits, batchID) VALUES (?, ?, ?, ?, ?)
            ON CONFLICT (bankID, currencyCode, source, digits) DO UPDATE SET batchID = excluded.batchID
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
