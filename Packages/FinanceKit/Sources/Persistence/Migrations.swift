import Domain
import Foundation
import GRDB

extension AppDatabase {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        #if DEBUG && targetEnvironment(simulator)
        // Пока схема меняется часто, в симуляторе база пересоздаётся при изменении миграций.
        // На реальном устройстве никогда: там могут быть настоящие данные.
        migrator.eraseDatabaseOnSchemaChange = true
        #endif

        migrator.registerMigration("v1") { db in
            try db.create(table: "accounts") { t in
                t.primaryKey("id", .blob)
                t.column("name", .text).notNull()
                t.column("kind", .text).notNull()
                t.column("currencyCode", .text).notNull()
                t.column("currencyDigits", .integer).notNull()
                t.column("bankID", .text)
                t.column("maskedNumber", .text)
                t.column("openingBalanceMinor", .integer).notNull().defaults(to: 0)
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
                t.column("deletedAt", .datetime)
            }

            try db.create(table: "categories") { t in
                t.primaryKey("id", .blob)
                t.column("name", .text).notNull()
                t.column("systemKey", .text).unique()
                t.column("systemImage", .text).notNull()
                t.column("colorHex", .text).notNull()
                t.column("parentID", .blob).references("categories", onDelete: .setNull)
                t.column("kind", .text).notNull()
                t.column("sortOrder", .integer).notNull().defaults(to: 0)
                t.column("updatedAt", .datetime).notNull()
                t.column("deletedAt", .datetime)
            }

            try db.create(table: "transactions") { t in
                t.primaryKey("id", .blob)
                t.column("accountID", .blob).notNull().references("accounts", onDelete: .cascade)
                t.column("bookedAt", .datetime).notNull()
                t.column("amountMinor", .integer).notNull()
                t.column("currencyCode", .text).notNull()
                t.column("currencyDigits", .integer).notNull()
                t.column("originalAmountMinor", .integer)
                t.column("originalCurrencyCode", .text)
                t.column("originalCurrencyDigits", .integer)
                t.column("merchantRaw", .text).notNull()
                t.column("merchantNormalized", .text).notNull()
                t.column("mcc", .integer)
                t.column("categoryID", .blob).references("categories", onDelete: .setNull)
                t.column("categoryLocked", .boolean).notNull().defaults(to: false)
                t.column("kind", .text).notNull()
                t.column("transferPairID", .blob)
                t.column("note", .text).notNull().defaults(to: "")
                t.column("source", .text).notNull()
                t.column("importBatchID", .blob)
                t.column("fingerprint", .text)
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
                t.column("deletedAt", .datetime)
            }
            try db.create(index: "transactions_account_date", on: "transactions", columns: ["accountID", "bookedAt"])
            try db.create(index: "transactions_category_date", on: "transactions", columns: ["categoryID", "bookedAt"])
            try db.create(index: "transactions_account_fingerprint", on: "transactions", columns: ["accountID", "fingerprint"])
        }

        migrator.registerMigration("v1-system-categories") { db in
            // Явные колонки схемы v1, а не `CategoryRecord`: запись знает о колонках из более поздних
            // миграций (`isHidden`), которых на этом шаге ещё нет.
            for (index, category) in SystemCategories.all.enumerated() {
                try db.execute(
                    sql: """
                    INSERT INTO categories (id, name, systemKey, systemImage, colorHex, parentID, kind, sortOrder, updatedAt)
                    VALUES (?, ?, ?, ?, ?, NULL, ?, ?, ?)
                    """,
                    arguments: [
                        category.id.rawValue, category.name, category.systemKey, category.systemImage,
                        category.colorHex, category.kind.rawValue, index, category.updatedAt,
                    ]
                )
            }
        }

        migrator.registerMigration("v2-category-rules") { db in
            // Только правила пользователя: встроенные живут в коде (`BuiltInRules`).
            try db.create(table: "categoryRules") { t in
                t.primaryKey("id", .blob)
                // `[CategoryRule.Condition]` в JSON: условия меняются чаще схемы.
                t.column("conditions", .text).notNull()
                t.column("categoryID", .blob).notNull().references("categories", onDelete: .cascade)
                t.column("priority", .integer).notNull().defaults(to: 0)
                t.column("origin", .text).notNull()
                t.column("createdAt", .datetime).notNull()
                t.column("updatedAt", .datetime).notNull()
                t.column("deletedAt", .datetime)
            }
        }

        migrator.registerMigration("v3-category-hidden") { db in
            try db.alter(table: "categories") { t in
                t.add(column: "isHidden", .boolean).notNull().defaults(to: false)
            }
        }

        migrator.registerMigration("v4-import-batches") { db in
            try db.create(table: "importBatches") { t in
                t.primaryKey("id", .blob)
                t.column("accountID", .blob).notNull().references("accounts", onDelete: .cascade)
                t.column("bankName", .text).notNull()
                t.column("fileName", .text).notNull()
                t.column("fileHash", .text).indexed()
                t.column("periodStart", .datetime)
                t.column("periodEnd", .datetime)
                t.column("importedAt", .datetime).notNull()
                t.column("transactionCount", .integer).notNull()
                t.column("duplicateCount", .integer).notNull().defaults(to: 0)
                t.column("previousOpeningBalanceMinor", .integer)
                t.column("rolledBackAt", .datetime)
            }
            try db.create(index: "transactions_import_batch", on: "transactions", columns: ["importBatchID"])
        }

        migrator.registerMigration("v5-import-batch-extras") { db in
            try db.alter(table: "importBatches") { t in
                t.add(column: "appliedOpeningBalanceMinor", .integer)
                t.add(column: "createdAccount", .boolean).notNull().defaults(to: false)
            }
        }

        migrator.registerMigration("v6-pending-transactions") { db in
            try db.alter(table: "transactions") { t in
                t.add(column: "isPending", .boolean).notNull().defaults(to: false)
                // Партия, импорт которой заменил холд проведённой операцией или снял отменённый:
                // откат этой партии возвращает холд. В модели не хранится, меняется только точечно.
                t.add(column: "supersededByBatchID", .blob)
            }
            try db.create(index: "transactions_superseded_batch", on: "transactions", columns: ["supersededByBatchID"])
        }

        migrator.registerMigration("v7-exchange-rates") { db in
            // Курсы НБ РБ (#10): сколько BYN за единицу валюты на день в Минске. Курс хранится
            // десятичной строкой, чтобы не терять знаки при пересчёте.
            try db.create(table: "exchangeRates") { t in
                t.column("currencyCode", .text).notNull()
                t.column("day", .text).notNull()
                t.column("bynRate", .text).notNull()
                t.primaryKey(["currencyCode", "day"])
            }
        }

        migrator.registerMigration("v8-transactions-date-index") { db in
            // Итоги Обзора и выборки по периоду без счёта фильтруют только по дате (#12):
            // без этого индекса каждый месяц графика — полный проход по операциям.
            try db.create(index: "transactions_booked_at", on: "transactions", columns: ["bookedAt"])
        }

        migrator.registerMigration("v9-more-system-categories") { db in
            // Новые системные категории для уже установленных приложений. У новых их уже создала
            // `v1-system-categories`, поэтому `INSERT OR IGNORE`. В конец списка, после категорий пользователя.
            try insertSystemCategories(SystemCategories.added, into: db)
        }

        migrator.registerMigration("v10-transfers-to-people") { db in
            // «Переводы людям» (P2P, MOBILE BANK): так же, как v9.
            try insertSystemCategories(SystemCategories.addedV10, into: db)
        }

        migrator.registerMigration("v11-transfer-declined") { db in
            // «Это не перевод»: отказ пользователя хранится в операции, чтобы раскладка при новой
            // версии правил или после восстановления копии не отмечала её переводом снова.
            try db.alter(table: "transactions") { t in
                t.add(column: "transferDeclined", .boolean).notNull().defaults(to: false)
            }
        }

        migrator.registerMigration("v12-merchant-key-place") { db in
            // Ключ мерчанта без места после кода страны и без «покупка товара» (Альфа):
            // правила «всегда так» переводятся на новый ключ.
            // Сразу в текущий ключ: промежуточная версия v2 сливала разных мерчантов
            // (`Retail NLD BOOKING.COM` и `Retail USA PAYPAL.COM` давали `com`). Базы, которые
            // v12 уже провела через v2, переводит v13.
            try MerchantKeyMigration.migrate(db, from: MerchantKeyMigration.keyV1, to: MerchantNormalizer.key)
        }

        migrator.registerMigration("v13-merchant-key-last-country") { db in
            // Базы, прошедшие v12 в версии #88 (ключ `MerchantKeyV2`): место режется по последнему
            // коду страны (`SUPER TUR BLR, MINSK`), без города после кода уходит только код.
            // После v12 текущей версии ключи уже верные, и миграция их не трогает.
            try MerchantKeyMigration.migrate(db, from: MerchantKeyV2.key, to: MerchantNormalizer.key)
        }

        migrator.registerMigration("v14-import-prior-transfers") { db in
            try db.create(table: "importPriorTransfers") { t in
                t.column("batchID", .blob).notNull().references("importBatches", onDelete: .cascade)
                t.column("transactionID", .blob).notNull().references("transactions", onDelete: .cascade)
                t.column("pairID", .blob).notNull()
                t.primaryKey(["batchID", "transactionID"])
            }
        }

        migrator.registerMigration("v15-opening-balance-history") { db in
            // У старых баз нет признака ручной правки. Даже совпадение суммы с последней
            // выпиской не доказывает авторство: текущий остаток становится исходным.
            try db.alter(table: "accounts") { t in
                t.add(column: "openingBalanceBatchID", .blob).references("importBatches", onDelete: .setNull)
            }
            try db.alter(table: "importBatches") { t in
                t.add(column: "previousOpeningBalanceBatchID", .blob).references("importBatches", onDelete: .setNull)
            }
            try db.execute(sql: """
                CREATE UNIQUE INDEX importBatches_balance_successor
                ON importBatches(previousOpeningBalanceBatchID)
                WHERE rolledBackAt IS NULL AND previousOpeningBalanceBatchID IS NOT NULL
                """)

            // Обычное сохранение счёта не передаёт автора. Правка суммы или валюты
            // разрывает цепочку, переименование счёта её сохраняет.
            try db.execute(sql: """
                CREATE TRIGGER accounts_manual_opening_balance
                AFTER UPDATE OF openingBalanceMinor, currencyCode, currencyDigits ON accounts
                WHEN OLD.openingBalanceBatchID IS NOT NULL
                  AND NEW.openingBalanceBatchID IS OLD.openingBalanceBatchID
                  AND (NEW.openingBalanceMinor != OLD.openingBalanceMinor
                       OR NEW.currencyCode != OLD.currencyCode OR NEW.currencyDigits != OLD.currencyDigits)
                BEGIN
                    UPDATE accounts SET openingBalanceBatchID = NULL WHERE id = NEW.id;
                END
                """)
        }

        migrator.registerMigration("v16-category-evidence") { db in
            // Снимок правила в JSON. Для старых операций основание неизвестно.
            try db.alter(table: "transactions") { t in
                t.add(column: "categoryEvidence", .text)
            }
            // При прямом UPDATE (например, связывании перевода) старое основание теряет силу.
            // Новое назначение записывает категорию и её снимок одновременно.
            try db.execute(sql: """
                CREATE TRIGGER transactions_clear_category_evidence
                AFTER UPDATE OF categoryID, categoryLocked, kind ON transactions
                WHEN NEW.categoryEvidence IS NOT NULL AND (
                    NEW.categoryID IS NULL OR NEW.categoryLocked OR NEW.kind = 'transfer'
                    OR (NEW.categoryID IS NOT OLD.categoryID AND NEW.categoryEvidence IS OLD.categoryEvidence)
                )
                BEGIN
                    UPDATE transactions SET categoryEvidence = NULL WHERE id = NEW.id;
                END
                """)
        }

        migrator.registerMigration("v17-transaction-posted-at") { db in
            // У старых операций дата проведения неизвестна и может отличаться от bookedAt.
            try db.alter(table: "transactions") { t in
                t.add(column: "postedAt", .datetime)
            }
        }

        migrator.registerMigration("v18-import-posting-exclusions") { db in
            // Пара принадлежит двум импортам. Хранить её как удалённый платёж
            // недостаточно: при откате любого из них нужен второй конец связи.
            try db.create(table: "importPostingExclusions") { t in
                t.column("batchID", .blob).notNull().indexed().references("importBatches", onDelete: .cascade)
                t.column("accountID", .blob).notNull().references("accounts", onDelete: .cascade)
                t.column("fingerprint", .text).notNull()
                t.column("transactionID", .blob).notNull().unique().references("transactions", onDelete: .cascade)
                t.primaryKey(["accountID", "fingerprint"])
            }
        }

        migrator.registerMigration("v19-posting-exclusions-per-batch") { db in
            // В v18 UNIQUE(transactionID) встроен в таблицу SQLite. Заменяем
            // таблицу целиком, сохраняя решения и совместимость с копиями v18.
            try db.rename(table: "importPostingExclusions", to: "previousPostingExclusions")
            try db.create(table: "importPostingExclusions") { t in
                t.column("batchID", .blob).notNull().references("importBatches", onDelete: .cascade)
                t.column("accountID", .blob).notNull().references("accounts", onDelete: .cascade)
                t.column("fingerprint", .text).notNull()
                t.column("transactionID", .blob).notNull().indexed().references("transactions", onDelete: .cascade)
                t.primaryKey(["accountID", "fingerprint"])
                // Индекс покрывает и поиск по batchID при откате второй выписки.
                t.uniqueKey(["batchID", "transactionID"])
            }
            try db.execute(sql: """
                INSERT INTO importPostingExclusions (batchID, accountID, fingerprint, transactionID)
                SELECT batchID, accountID, fingerprint, transactionID FROM previousPostingExclusions
                """)
            try db.drop(table: "previousPostingExclusions")
        }

        migrator.registerMigration("v20-import-account-hints") { db in
            // Вид исходной маски нужен для обычного повторного импорта. Старые маски
            // могли относиться и к карте, и к договору. Не угадываем их происхождение.
            try db.execute(sql: """
                ALTER TABLE importBatches ADD COLUMN createdAccountSource TEXT
                    CHECK (createdAccountSource IS NULL OR (createdAccount = 1 AND createdAccountSource IN ('card', 'account')))
                """)

            // Только явное согласие создаёт строку. Получателя берём из партии:
            // второго, потенциально противоречивого accountID здесь нет.
            try db.execute(sql: """
                CREATE TABLE importAccountHints (
                    bankID TEXT NOT NULL,
                    currencyCode TEXT NOT NULL,
                    source TEXT NOT NULL CHECK (source IN ('card', 'account')),
                    digits TEXT NOT NULL CHECK (typeof(digits) = 'text' AND length(CAST(digits AS BLOB)) = 4
                        AND digits GLOB '[0-9][0-9][0-9][0-9]'),
                    batchID BLOB NOT NULL UNIQUE REFERENCES importBatches(id) ON DELETE CASCADE,
                    PRIMARY KEY (bankID, currencyCode, source, digits)
                )
                """)

            // Мягкое удаление не вызывает ON DELETE. Смена валюты и обратная смена
            // тоже не должны оживить старую связь. Переименование счёта её сохраняет.
            try db.execute(sql: """
                CREATE TRIGGER accounts_clear_import_hints
                AFTER UPDATE OF deletedAt, kind, bankID, currencyCode, currencyDigits, maskedNumber ON accounts
                WHEN NEW.deletedAt IS NOT NULL OR NEW.kind = 'cash' OR NEW.bankID IS NOT OLD.bankID
                    OR NEW.currencyCode != OLD.currencyCode OR NEW.currencyDigits != OLD.currencyDigits
                    OR NEW.maskedNumber IS NOT OLD.maskedNumber
                BEGIN
                    DELETE FROM importAccountHints WHERE batchID IN (
                        SELECT id FROM importBatches WHERE accountID = NEW.id
                    );
                    UPDATE importBatches SET createdAccountSource = NULL
                        WHERE accountID = NEW.id AND createdAccountSource IS NOT NULL;
                END
                """)
        }

        return migrator
    }

    /// Системные категории для уже установленных приложений: `INSERT OR IGNORE` в конец списка.
    private static func insertSystemCategories(_ categories: [FinanceCategory], into db: Database) throws {
        for category in categories {
            try db.execute(
                sql: """
                INSERT OR IGNORE INTO categories (id, name, systemKey, systemImage, colorHex, parentID, kind, sortOrder, updatedAt)
                VALUES (?, ?, ?, ?, ?, NULL, ?, (SELECT COALESCE(MAX(sortOrder), -1) + 1 FROM categories), ?)
                """,
                arguments: [
                    category.id.rawValue, category.name, category.systemKey, category.systemImage,
                    category.colorHex, category.kind.rawValue, category.updatedAt,
                ]
            )
        }
    }
}
