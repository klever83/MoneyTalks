import Domain
import Foundation
import GRDB

// Заменённый холд временно скрыт. Если не разорвать и его связь, откат вернёт устаревшую пару.
private let activeOrSuperseded: SQLExpression = Column("deletedAt") == nil || Column("supersededByBatchID") != nil

/// До #17 на удалённых строках оставался ID пары. Проверяем и одиночные строки без второй стороны.
/// Заменённый холд остаётся стороной пары до отката заменившей его выписки.
/// При запуске и проверке копии вызывается в транзакции. После обработки всех пар
/// проверяем остатки счетов, с которых исчезли операции. Ошибка отменяет всё исправление.
func repairBrokenTransferPairs(in db: Database) throws {
    let suspectIDs = TransactionRecord
        .filter(Column("transferPairID") != nil)
        .group(Column("transferPairID"))
        .having(count(Column("id")) == 1 || max(!activeOrSuperseded))
        .select(Column("transferPairID"), as: UUID.self)
    // На исправной базе не делаем второй проход по операциям.
    guard try suspectIDs.fetchOne(db) != nil else { return }
    let affected = TransactionRecord.filter(suspectIDs.contains(Column("transferPairID")))
    let repair = try releasePartners(affected, removing: [], at: .now, in: db)
    try AccountRecord.validateBalances(repair.affectedAccountIDs, in: db)
}

/// Проверяет исходную строку счёта и выбирает все операции, которые может затронуть удаление,
/// включая другие валюты, заменённые холды и обе стороны переводов. Без пар достаточно индекса по счёту.
/// Используется внутри транзакции при подготовке диалога и при подтверждении.
func transactionsForAccountDeletion(_ account: Account, in db: Database) throws -> RecordCursor<TransactionRecord> {
    guard account.deletedAt == nil,
          try AccountRecord.fetchOne(db, key: account.id.rawValue)?.domain == account
    else { throw AccountEditError.changed }
    let own = Column("accountID") == account.id.rawValue
    let pairIDs = TransactionRecord.filter(own && Column("transferPairID") != nil).select(Column("transferPairID"))
    var affected = own && activeOrSuperseded
    if try !pairIDs.isEmpty(db) {
        affected = affected || pairIDs.contains(Column("transferPairID"))
    }
    return try TransactionRecord.filter(affected).fetchCursor(db)
}

/// Возвращает оставшиеся операции для повторной категоризации и счета обеих сторон
/// для проверки итоговых остатков в конце транзакции, после возможного возврата холдов.
func deleteTransactions(
    _ request: QueryInterfaceRequest<TransactionRecord>, at now: Date, in db: Database
) throws -> (released: [FinanceTransaction], accountIDs: Set<UUID>) {
    var accountIDs = try request.select(Column("accountID"), as: UUID.self).distinct().fetchSet(db)
    // При откате учитываем и строки, удалённые старой версией до отката партии.
    let paired = request.filter(Column("transferPairID") != nil)
    let removing = try paired.select(Column("id"), as: UUID.self).fetchSet(db)
    var released: [FinanceTransaction] = []
    if !removing.isEmpty {
        // Подзапрос не ограничивает размер счёта числом параметров SQLite.
        let pairIDs = paired.select(Column("transferPairID"))
        let affected = TransactionRecord.filter(pairIDs.contains(Column("transferPairID")))
        accountIDs.formUnion(try affected.select(Column("accountID"), as: UUID.self).fetchSet(db))
        released = try releasePartners(affected, removing: removing, at: now, in: db).released
    }
    try markDeleted(request.filter(activeOrSuperseded), at: now, in: db)
    return (released, accountIDs)
}

private func markDeleted(
    _ targets: QueryInterfaceRequest<TransactionRecord>, at now: Date, in db: Database
) throws {
    _ = try targets.updateAll(
        db, Column("deletedAt").set(to: now), Column("updatedAt").set(to: now),
        Column("transferPairID").set(to: nil), Column("supersededByBatchID").set(to: nil)
    )
}

/// Возвращает самостоятельные операции и счета, где каскадно удалена действующая
/// сторона перевода. Разрыв связи и удаление уже скрытого холда не меняют остаток.
private func releasePartners(
    _ affected: QueryInterfaceRequest<TransactionRecord>, removing: Set<UUID>, at now: Date, in db: Database
) throws -> (released: [FinanceTransaction], affectedAccountIDs: Set<UUID>) {
    let records = try affected.fetchAll(db)
    guard !records.isEmpty else { return ([], []) }
    let deleted = affected.filter(!activeOrSuperseded)
    let alreadyDeleted = try records.contains(where: { $0.deletedAt != nil })
        ? deleted.select(Column("id"), as: UUID.self).fetchSet(db) : []
    var released: [FinanceTransaction] = []
    var affectedAccountIDs = Set<UUID>()
    for (pairID, group) in Dictionary(grouping: records, by: \.transferPairID) {
        let active = group.filter { !alreadyDeleted.contains($0.id) }
        // Старый ID на удалённой строке не должен разорвать новую пару или стереть её историю.
        if active.count >= 2 && !active.contains(where: { removing.contains($0.id) }) { continue }
        for var partner in active where !removing.contains(partner.id) {
            // Тип уже изменён независимо от связи. Убираем лишь старый ID:
            // даже запись прежнего kind очищает снимок закреплённого холда в v16.
            if partner.kind != FinanceTransaction.Kind.transfer.rawValue {
                partner.transferPairID = nil
                partner.updatedAt = now
                try partner.update(db, columns: ["transferPairID", "updatedAt"])
                continue
            }
            // Каскад допустим только при однозначно известной второй стороне.
            let removed = group.count == 2 ? group.first { $0.id != partner.id } : nil
            if let removed, partner.isDependentSide(of: removed) {
                try markDeleted(TransactionRecord.filter(key: partner.id), at: now, in: db)
                if partner.deletedAt == nil { affectedAccountIDs.insert(partner.accountID) }
                continue
            }
            partner.kind = try partner.kindBeforePairing(with: removed, in: db).rawValue
            partner.transferPairID = nil
            partner.updatedAt = now
            try partner.update(db, columns: ["kind", "transferPairID", "updatedAt"])
            try partner.restoreChannel(in: db)
            if partner.deletedAt == nil { released.append(partner.domain) }
        }
        // Прежний тип нужен только до разрыва связи.
        _ = try Table("importPriorTransfers").filter(Column("pairID") == pairID).deleteAll(db)
    }
    if !alreadyDeleted.isEmpty {
        // Не меняем дату удаления и отпечаток, который защищает от повторного импорта.
        _ = try deleted.updateAll(db, Column("transferPairID").set(to: nil), Column("updatedAt").set(to: now))
    }
    return (released, affectedAccountIDs)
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

    func kindBeforePairing(with removed: TransactionRecord?, in db: Database) throws -> FinanceTransaction.Kind {
        // Если вторая строка утрачена, прежний тип можно найти по самой операции и ID пары.
        var prior = Table("importPriorTransfers")
            .filter(Column("transactionID") == id && Column("pairID") == transferPairID)
        if let removed { prior = prior.filter(Column("batchID") == removed.importBatchID) }
        if try prior.fetchCount(db) > 0 { return .transfer }

        // Если эта строка импортирована второй, прежнего типа в истории нет.
        var standalone = domain
        standalone.transferPairID = nil
        standalone.kind = amountMinor < 0 ? .expense : .income
        return OwnTransfers.marked(standalone).kind
    }
}
