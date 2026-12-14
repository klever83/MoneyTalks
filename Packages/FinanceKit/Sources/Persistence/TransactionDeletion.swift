import Domain
import Foundation
import GRDB

// Заменённый холд временно скрыт. Если не разорвать и его связь, откат вернёт устаревшую пару.
private let activeOrSuperseded: SQLExpression = Column("deletedAt") == nil || Column("supersededByBatchID") != nil

/// Вызывается внутри записи GRDB. Возвращает оставшиеся операции для повторной категоризации при откате.
func deleteTransactions(
    _ request: QueryInterfaceRequest<TransactionRecord>, at now: Date, in db: Database
) throws -> [FinanceTransaction] {
    let targets = request.filter(activeOrSuperseded)
    let released = try releasePartners(of: targets, at: now, in: db)
    try markDeleted(targets, at: now, in: db)
    return released
}

private func markDeleted(
    _ targets: QueryInterfaceRequest<TransactionRecord>, at now: Date, in db: Database
) throws {
    _ = try targets.updateAll(
        db, Column("deletedAt").set(to: now), Column("updatedAt").set(to: now),
        Column("transferPairID").set(to: nil), Column("supersededByBatchID").set(to: nil)
    )
}

private func releasePartners(
    of targets: QueryInterfaceRequest<TransactionRecord>, at now: Date, in db: Database
) throws -> [FinanceTransaction] {
    let paired = targets.filter(Column("transferPairID") != nil)
    let removing = try paired.select(Column("id"), as: UUID.self).fetchSet(db)
    guard !removing.isEmpty else { return [] }

    // Подзапрос не ограничивает размер счёта числом параметров SQLite.
    let pairIDs = paired.select(Column("transferPairID"))
    let affected = try TransactionRecord
        .filter(activeOrSuperseded)
        .filter(pairIDs.contains(Column("transferPairID")))
        .fetchAll(db)
    var released: [FinanceTransaction] = []
    for group in Dictionary(grouping: affected, by: \.transferPairID).values {
        guard let removed = group.first(where: { removing.contains($0.id) }) else { continue }
        // При удалении счёта или партии обе стороны могут входить в выборку.
        for var partner in group where !removing.contains(partner.id) {
            // При повреждённой связи с несколькими партнёрами ничего лишнего не удаляем.
            if group.count == 2 && partner.isDependentSide(of: removed) {
                try markDeleted(TransactionRecord.filter(key: partner.id), at: now, in: db)
                continue
            }
            partner.kind = try partner.kindBeforePairing(with: removed, in: db).rawValue
            partner.transferPairID = nil
            partner.updatedAt = now
            try partner.update(db, columns: ["kind", "transferPairID", "updatedAt"])
            if partner.deletedAt == nil { released.append(partner.domain) }
        }
    }
    // Прежний тип нужен только до разрыва связи. Убираем его и при удалении более ранней стороны.
    _ = try Table("importPriorTransfers").filter(pairIDs.contains(Column("pairID"))).deleteAll(db)
    return released
}

private extension TransactionRecord {
    var isManualSide: Bool {
        source == FinanceTransaction.Source.manual.rawValue && importBatchID == nil && fingerprint == nil
    }

    func isDependentSide(of removed: TransactionRecord) -> Bool {
        guard kind == FinanceTransaction.Kind.transfer.rawValue, removed.kind == kind else { return false }
        // Ручной перевод — одна операция. Ручная строка, которую связал импорт,
        // самостоятельна, как и банковская строка на другой стороне такой пары.
        if isManualSide && removed.isManualSide {
            return amountMinor.signum() * removed.amountMinor.signum() == -1
        }

        // CashWithdrawals создаёт запись кошелька с отпечатком конкретной банковской
        // строки. Обратного каскада нет: удаление наличных не удаляет выписку.
        guard source == FinanceTransaction.Source.imported.rawValue, removed.source == source,
              importBatchID == removed.importBatchID, let original = removed.fingerprint else { return false }
        return fingerprint == "cash:" + original
    }

    func kindBeforePairing(with removed: TransactionRecord, in db: Database) throws -> FinanceTransaction.Kind {
        // Сохранённая ранее операция могла быть переводом и без пары.
        if let batchID = removed.importBatchID, try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM importPriorTransfers
              WHERE batchID = ? AND transactionID = ? AND pairID = ?)
            """, arguments: [batchID, id, transferPairID]) == true {
            return .transfer
        }
        return amountMinor < 0 ? .expense : .income
    }
}
