import Domain
import Foundation
import GRDB

// Записи GRDB живут только внутри Persistence; наружу отдаются доменные структуры.

struct AccountRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "accounts"

    var id: UUID
    var name: String
    var kind: String
    var currencyCode: String
    var currencyDigits: Int
    var bankID: String?
    var maskedNumber: String?
    var openingBalanceMinor: Int64
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?

    /// Один и тот же диапазон для записи счёта и проверки резервной копии.
    var hasValidAmounts: Bool {
        (0...4).contains(currencyDigits) && Money.canStore(openingBalanceMinor)
    }

    /// Текущий остаток по всей истории счёта. SQLite переводит переполненное сложение
    /// в REAL, а SUM может переполниться ещё до компенсирующей операции. Читаем только
    /// целые суммы и проверяем диапазон один раз после точного сложения в Int128.
    func currentBalance(in db: Database) throws -> Money {
        guard hasValidAmounts else { throw MoneyError.outOfRange }
        var total = Int128(openingBalanceMinor)
        let amounts = try DatabaseValue.fetchCursor(db, sql: """
            SELECT amountMinor FROM transactions
            WHERE accountID = ? AND deletedAt IS NULL AND currencyCode = ?
            """, arguments: [id, currencyCode])
        while let value = try amounts.next() {
            guard case let .int64(amount) = value.storage, Money.canStore(amount) else {
                throw MoneyError.outOfRange
            }
            total += Int128(amount)
        }
        guard let units = Int64(exactly: total), Money.canStore(units) else { throw MoneyError.outOfRange }
        return Money(minorUnits: units, currency: Currency(code: currencyCode, minorUnitDigits: currencyDigits))
    }

    /// Проверяем затронутые счета после всех изменений, пока запись ещё можно отменить.
    /// Некорректный остаток другого счёта не должен мешать исправлению данных.
    static func validateBalances(_ ids: Set<UUID>, in db: Database) throws {
        for id in ids {
            guard let account = try fetchOne(db, key: id), account.deletedAt == nil else { continue }
            _ = try account.currentBalance(in: db)
        }
    }

    init(_ account: Account) {
        id = account.id.rawValue
        name = account.name
        kind = account.kind.rawValue
        currencyCode = account.currency.code
        currencyDigits = account.currency.minorUnitDigits
        bankID = account.bankID
        maskedNumber = account.maskedNumber
        openingBalanceMinor = account.openingBalance.minorUnits
        createdAt = account.createdAt
        updatedAt = account.updatedAt
        deletedAt = account.deletedAt
    }

    var domain: Account {
        let currency = Currency(code: currencyCode, minorUnitDigits: currencyDigits)
        return Account(
            id: Account.ID(id),
            name: name,
            kind: Account.Kind(rawValue: kind) ?? .current,
            currency: currency,
            bankID: bankID,
            maskedNumber: maskedNumber,
            openingBalance: Money(minorUnits: openingBalanceMinor, currency: currency),
            createdAt: createdAt,
            updatedAt: updatedAt,
            deletedAt: deletedAt
        )
    }
}

struct CategoryRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "categories"

    var id: UUID
    var name: String
    var systemKey: String?
    var systemImage: String
    var colorHex: String
    var parentID: UUID?
    var kind: String
    var isHidden: Bool
    var sortOrder: Int
    var updatedAt: Date
    var deletedAt: Date?

    init(_ category: FinanceCategory) {
        id = category.id.rawValue
        name = category.name
        systemKey = category.systemKey
        systemImage = category.systemImage
        colorHex = category.colorHex
        parentID = category.parentID?.rawValue
        kind = category.kind.rawValue
        isHidden = category.isHidden
        sortOrder = category.sortOrder
        updatedAt = category.updatedAt
        deletedAt = category.deletedAt
    }

    var domain: FinanceCategory {
        FinanceCategory(
            id: FinanceCategory.ID(id),
            name: name,
            systemKey: systemKey,
            systemImage: systemImage,
            colorHex: colorHex,
            parentID: parentID.map { FinanceCategory.ID($0) },
            kind: FinanceCategory.Kind(rawValue: kind) ?? .expense,
            isHidden: isHidden,
            sortOrder: sortOrder,
            updatedAt: updatedAt,
            deletedAt: deletedAt
        )
    }
}

struct TransactionRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "transactions"

    var id: UUID
    var accountID: UUID
    var bookedAt: Date
    var postedAt: Date?
    var amountMinor: Int64
    var currencyCode: String
    var currencyDigits: Int
    var originalAmountMinor: Int64?
    var originalCurrencyCode: String?
    var originalCurrencyDigits: Int?
    var merchantRaw: String
    var merchantNormalized: String
    var mcc: Int?
    var categoryID: UUID?
    var categoryEvidence: String?
    var categoryLocked: Bool
    var kind: String
    var transferPairID: UUID?
    var transferDeclined: Bool
    var note: String
    var source: String
    var importBatchID: UUID?
    var supersededByBatchID: UUID?
    var fingerprint: String?
    var isPending: Bool
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?

    /// Проверяем обе валюты и суммы до записи или восстановления операции.
    var hasValidAmounts: Bool {
        (0...4).contains(currencyDigits) && (0...4).contains(originalCurrencyDigits ?? 2)
            && Money.canStore(amountMinor) && Money.canStore(originalAmountMinor)
    }

    init(_ transaction: FinanceTransaction) {
        id = transaction.id.rawValue
        accountID = transaction.accountID.rawValue
        bookedAt = transaction.bookedAt
        postedAt = transaction.postedAt
        amountMinor = transaction.amount.minorUnits
        currencyCode = transaction.amount.currency.code
        currencyDigits = transaction.amount.currency.minorUnitDigits
        originalAmountMinor = transaction.originalAmount?.minorUnits
        originalCurrencyCode = transaction.originalAmount?.currency.code
        originalCurrencyDigits = transaction.originalAmount?.currency.minorUnitDigits
        merchantRaw = transaction.merchantRaw
        merchantNormalized = transaction.merchantNormalized
        mcc = transaction.mcc
        categoryID = transaction.categoryID?.rawValue
        categoryEvidence = Self.encodeDecision(transaction)
        categoryLocked = transaction.categoryLocked
        kind = transaction.kind.rawValue
        transferPairID = transaction.transferPairID
        transferDeclined = transaction.transferDeclined
        note = transaction.note
        source = transaction.source.rawValue
        importBatchID = transaction.importBatchID
        supersededByBatchID = transaction.supersededByBatchID
        fingerprint = transaction.fingerprint
        isPending = transaction.isPending
        createdAt = transaction.createdAt
        updatedAt = transaction.updatedAt
        deletedAt = transaction.deletedAt
    }

    /// Контекст хранится вместе с ответом. Прежний снимок с одним MCC
    /// читаем с описанием проведения, не угадывая границы слов по отпечатку.
    /// У разового закрепления может не быть основания автоматического выбора.
    private struct HoldDecision: Codable {
        let categoryID: FinanceCategory.ID
        let holdMerchant: String?
        let holdMCC: Int?
        let evidence: CategoryEvidence?
    }

    private static func encodeDecision(_ item: FinanceTransaction) -> String? {
        func json<T: Encodable>(_ value: T) -> String? {
            let encoder = databaseJSONEncoder(for: "categoryEvidence")
            return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) }
        }
        if let source = item.holdDecisionSource, let category = item.categoryID {
            return json(HoldDecision(categoryID: category, holdMerchant: source.merchantRaw,
                                     holdMCC: source.mcc, evidence: item.categoryEvidence))
        }
        return item.categoryEvidence.flatMap(json)
    }

    /// Триггер v16 очищает снимок при UPDATE полей закрепления, даже если
    /// значения те же. При правке заметки и повторе после отката обновляем
    /// только изменённые поля. При новом закреплении записываем снимок после
    /// срабатывания триггера в той же транзакции.
    func saveDecision(in db: Database) throws {
        guard categoryLocked, let categoryEvidence, let old = try Self.fetchOne(db, key: id) else {
            try save(db)
            return
        }
        if old.categoryLocked, old.categoryID == categoryID, old.kind == kind {
            try updateChanges(db, from: old)
        } else {
            var changed = self
            changed.categoryEvidence = nil
            try changed.updateChanges(db, from: old)
            try Self.filter(key: id).updateAll(db, Column("categoryEvidence").set(to: categoryEvidence))
        }
    }

    var domain: FinanceTransaction {
        let currency = Currency(code: currencyCode, minorUnitDigits: currencyDigits)
        var original: Money?
        if let originalAmountMinor, let originalCurrencyCode {
            original = Money(
                minorUnits: originalAmountMinor,
                currency: Currency(code: originalCurrencyCode, minorUnitDigits: originalCurrencyDigits ?? 2)
            )
        }
        var transaction = FinanceTransaction(
            id: FinanceTransaction.ID(id),
            accountID: Account.ID(accountID),
            bookedAt: bookedAt,
            postedAt: postedAt,
            amount: Money(minorUnits: amountMinor, currency: currency),
            originalAmount: original,
            merchantRaw: merchantRaw,
            merchantNormalized: merchantNormalized,
            mcc: mcc,
            categoryID: categoryID.map { FinanceCategory.ID($0) },
            categoryLocked: categoryLocked,
            kind: FinanceTransaction.Kind(rawValue: kind),
            transferPairID: transferPairID,
            transferDeclined: transferDeclined,
            note: note,
            source: FinanceTransaction.Source(rawValue: source) ?? .manual,
            importBatchID: importBatchID,
            fingerprint: fingerprint,
            isPending: isPending,
            createdAt: createdAt,
            updatedAt: updatedAt,
            deletedAt: deletedAt
        )
        transaction.supersededByBatchID = supersededByBatchID
        // Дополнительные сведения из повреждённой или незнакомой копии не должны
        // мешать чтению самой операции и её категории.
        guard let categoryEvidence else { return transaction }
        let data = Data(categoryEvidence.utf8)
        let decoder = JSONDecoder()
        if let evidence = try? decoder.decode(CategoryEvidence.self, from: data),
           evidence.categoryID.rawValue == categoryID {
            return transaction.applying(evidence)
        }
        guard let decision = try? decoder.decode(HoldDecision.self, from: data),
              decision.categoryID.rawValue == categoryID else { return transaction }
        var posted = transaction
        if let evidence = decision.evidence, evidence.categoryID == decision.categoryID {
            posted = posted.applying(evidence)
        }
        posted.retainHoldMCC(decision.holdMCC, merchantRaw: decision.holdMerchant)
        return posted
    }
}

struct CategoryRuleRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "categoryRules"

    /// Расширяем JSON условий только при явном ответе, без перезаписи прежних
    /// правил и операций. Старые версии приложения пропустят незнакомый формат.
    private struct ConfirmedConditions: Codable {
        let conditions: [CategoryRule.Condition]
        let confirmation: CategoryRule.Confirmation
    }

    var id: UUID
    var conditions: String
    var categoryID: UUID
    var priority: Int
    var origin: String
    var createdAt: Date
    var updatedAt: Date
    var deletedAt: Date?

    init(_ rule: CategoryRule, createdAt: Date, updatedAt: Date) throws {
        id = rule.id.rawValue
        let data: Data
        if let confirmation = rule.confirmation {
            data = try JSONEncoder().encode(ConfirmedConditions(conditions: rule.conditions, confirmation: confirmation))
        } else {
            data = try JSONEncoder().encode(rule.conditions)
        }
        conditions = String(decoding: data, as: UTF8.self)
        categoryID = rule.categoryID.rawValue
        priority = rule.priority
        origin = rule.origin.rawValue
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        deletedAt = nil
    }

    /// `nil`, если условия не читаются (например, записаны более новой версией приложения):
    /// такое правило пропускается, а не роняет категоризацию.
    var domain: CategoryRule? {
        guard let origin = CategoryRule.Origin(rawValue: origin) else { return nil }
        let data = Data(conditions.utf8)
        let current = try? JSONDecoder().decode(ConfirmedConditions.self, from: data)
        guard let decoded = current?.conditions ?? (try? JSONDecoder().decode([CategoryRule.Condition].self, from: data))
        else { return nil }
        return CategoryRule(
            id: CategoryRule.ID(id),
            conditions: decoded,
            categoryID: FinanceCategory.ID(categoryID),
            priority: priority,
            origin: origin,
            confirmation: current?.confirmation
        )
    }
}

struct ImportBatchRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "importBatches"

    var id: UUID
    var accountID: UUID
    var bankName: String
    var fileName: String
    var fileHash: String?
    var periodStart: Date?
    var periodEnd: Date?
    var importedAt: Date
    var transactionCount: Int
    var duplicateCount: Int
    var previousOpeningBalanceMinor: Int64?
    var appliedOpeningBalanceMinor: Int64?
    var createdAccount: Bool
    var rolledBackAt: Date?

    /// Оба остатка остаются в копии даже после отката партии.
    var hasValidAmounts: Bool {
        Money.canStore(previousOpeningBalanceMinor) && Money.canStore(appliedOpeningBalanceMinor)
    }

    init(_ batch: ImportBatch) {
        id = batch.id
        accountID = batch.accountID.rawValue
        bankName = batch.bankName
        fileName = batch.fileName
        fileHash = batch.fileHash
        periodStart = batch.period?.start
        periodEnd = batch.period?.end
        importedAt = batch.importedAt
        transactionCount = batch.transactionCount
        duplicateCount = batch.duplicateCount
        previousOpeningBalanceMinor = batch.previousOpeningBalanceMinor
        appliedOpeningBalanceMinor = batch.appliedOpeningBalanceMinor
        createdAccount = batch.createdAccount
        rolledBackAt = batch.rolledBackAt
    }

    var domain: ImportBatch {
        ImportBatch(
            id: id,
            accountID: Account.ID(accountID),
            bankName: bankName,
            fileName: fileName,
            fileHash: fileHash,
            period: periodStart.flatMap { start in
                periodEnd.flatMap { end in end >= start ? DateInterval(start: start, end: end) : nil }
            },
            importedAt: importedAt,
            transactionCount: transactionCount,
            duplicateCount: duplicateCount,
            previousOpeningBalanceMinor: previousOpeningBalanceMinor,
            appliedOpeningBalanceMinor: appliedOpeningBalanceMinor,
            createdAccount: createdAccount,
            rolledBackAt: rolledBackAt
        )
    }
}
