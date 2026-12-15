import Analytics
import BankParsersBY
import Categorization
import Domain
import ExchangeRates
import FeatureSettings
import Persistence
import StatementImport

/// Все зависимости приложения в одном месте. Фичи получают только нужные им протоколы.
public struct Dependencies: Sendable {
    /// При замене сохраняем пул SQLite, но создаём новый комплект репозиториев и экранов.
    let database: AppDatabase

    /// Проверка первого запуска не зависит от подписок экранов и текущей вкладки.
    let observeUserHistory: @Sendable () -> AsyncThrowingStream<Bool, any Error>
    public let accounts: any AccountRepository
    public let transactions: any TransactionRepository
    public let categories: any CategoryRepository
    public let imports: any ImportRepository
    public let categoryRules: any CategoryRuleRepository
    public let categorizer: any TransactionCategorizer
    public let analytics: any AnalyticsRepository
    /// Общий кэш курсов для остатков на счетах и аналитики.
    let rateCache: GRDBExchangeRateRepository
    /// Загрузка недостающих курсов НБ РБ в кэш (#10).
    public let exchangeRates: ExchangeRateLoader
    /// Резервная копия базы в файл (#69).
    public let backup: any BackupService
    public let parserRegistry: ParserRegistry

    init(database: AppDatabase) {
        self.database = database
        observeUserHistory = database.observeUserHistory
        accounts = GRDBAccountRepository(database: database)
        transactions = GRDBTransactionRepository(database: database)
        categories = GRDBCategoryRepository(database: database)
        imports = GRDBImportRepository(database: database)
        let rules = GRDBCategoryRuleRepository(database: database)
        categoryRules = rules
        categorizer = RuleBasedTransactionCategorizer(repository: rules, categories: categories)
        analytics = GRDBAnalyticsRepository(database: database)
        rateCache = GRDBExchangeRateRepository(database: database)
        exchangeRates = ExchangeRateLoader(repository: rateCache)
        backup = GRDBBackupService(database: database)
        parserRegistry = ParserRegistry(parsers: BankParsersBY.all)
    }

    /// Рабочая база на диске.
    public static func live() throws -> Dependencies {
        prepareBackupExports()
        return Dependencies(database: try AppDatabase.onDisk())
    }

    /// База в памяти: для превью и UI-тестов.
    public static func inMemory() throws -> Dependencies {
        Dependencies(database: try AppDatabase.inMemory())
    }
}
