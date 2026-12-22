import Domain
import Foundation
import GRDB

// Записи GRDB живут только внутри Persistence; наружу отдаются доменные структуры.

/// Число десятитысячных в одной минимальной единице для каждой допустимой точности от 0 до 4.
private let minorUnitScales: [Int128] = [10_000, 1_000, 100, 10, 1]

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
        minorUnitScales.indices.contains(currencyDigits) && Money.canStore(openingBalanceMinor)
    }

    /// Складываем начальный остаток и активные операции с тем же кодом без учёта регистра.
    /// В общей точности доли минимальной единицы могут взаимно погаситься. Только итог
    /// переводим в точность счёта. Неверный масштаб, остаток от деления или выход за
    /// допустимый диапазон приводят к MoneyError.outOfRange до фиксации записи или восстановления.
    func currentBalance(in db: Database) throws -> Money {
        guard hasValidAmounts else { throw MoneyError.outOfRange }
        let accountScale = minorUnitScales[currencyDigits]
        var total = Int128(openingBalanceMinor) * accountScale
        let rows = try Row.fetchCursor(db, sql: """
            SELECT amountMinor, currencyDigits FROM transactions
            WHERE accountID = ? AND deletedAt IS NULL AND currencyCode COLLATE NOCASE = ?
            """, arguments: [id, currencyCode])
        while let row = try rows.next() {
            let value: DatabaseValue = row[0]
            let precision: DatabaseValue = row[1]
            guard case let .int64(amount) = value.storage, Money.canStore(amount),
                  case let .int64(rawDigits) = precision.storage, let digits = Int(exactly: rawDigits),
                  minorUnitScales.indices.contains(digits) else { throw MoneyError.outOfRange }
            let sum = total.addingReportingOverflow(Int128(amount) * minorUnitScales[digits])
            guard !sum.overflow else { throw MoneyError.outOfRange }
            total = sum.partialValue
        }
        let (balance, remainder) = total.quotientAndRemainder(dividingBy: accountScale)
        guard remainder == 0, let units = Int64(exactly: balance), Money.canStore(units) else {
            throw MoneyError.outOfRange
        }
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
        minorUnitScales.indices.contains(currencyDigits) && minorUnitScales.indices.contains(originalCurrencyDigits ?? 2)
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
        categoryEvidence = transaction.categoryEvidence.flatMap { evidence in
            let encoder = Self.databaseJSONEncoder(for: "categoryEvidence")
            return (try? encoder.encode(evidence)).map { String(decoding: $0, as: UTF8.self) }
        }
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
        guard let categoryEvidence,
              let evidence = try? JSONDecoder().decode(CategoryEvidence.self, from: Data(categoryEvidence.utf8)),
              evidence.categoryID.rawValue == categoryID else { return transaction }
        return transaction.applying(evidence)
    }
}

struct CategoryRuleRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "categoryRules"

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
        conditions = String(decoding: try JSONEncoder().encode(rule.conditions), as: UTF8.self)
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
        guard let decoded = try? JSONDecoder().decode([CategoryRule.Condition].self, from: Data(conditions.utf8)) else {
            return nil
        }
        return CategoryRule(
            id: CategoryRule.ID(id),
            conditions: decoded,
            categoryID: FinanceCategory.ID(categoryID),
            priority: priority,
            origin: CategoryRule.Origin(rawValue: origin) ?? .user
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
