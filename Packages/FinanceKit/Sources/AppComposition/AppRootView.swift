import BankParsersBY
import Categorization
import DesignSystem
import FeatureAccounts
import FeatureAnalytics
import FeatureCategories
import FeatureImport
import FeatureSettings
import FeatureTransactions
import Persistence
import SwiftUI

public struct AppRootView: View {
    private enum Launch {
        case opening, failed
        case ready(Dependencies)
    }

    @State private var launch: Launch
    @State private var lock = AppLock()
    @AppStorage(SettingsKey.appearance) private var appearance: Appearance = .dark
    @AppStorage(SettingsKey.categorizedWithRulesVersion) private var categorizedWithRulesVersion = 0
    @State private var selectedTab = RootTab.overview
    /// Выписка, открытая в MoneyTalks через «Поделиться» или «Открыть в»: её подхватывает вкладка импорта.
    @State private var incomingFiles: [URL] = []
    @State private var shouldSelectImport = false
    /// Анкета разбора трат, открытая с экрана импорта.
    @State private var isQuickReviewPresented = false

    private enum RootTab: Hashable {
        case overview, transactions, `import`, accounts, settings
    }

    public init(dependencies: Dependencies? = nil) {
        _launch = State(initialValue: dependencies.map(Launch.ready) ?? .opening)
    }

    public var body: some View {
        ZStack {
            switch launch {
            case .opening:
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task {
                        do {
                            let dependencies = try await Task.detached(priority: .userInitiated) {
                                try Dependencies.live()
                            }.value
                            launch = .ready(dependencies)
                        } catch {
                            launch = .failed
                        }
                    }
            case .failed:
                NavigationStack {
                    Form {
                        Text("Не удалось открыть базу данных. Повторите попытку или выберите резервную копию. Перед заменой приложение проверит файл.")
                        BackupSection(lock: lock) {
                            launch = .opening
                        } restore: { url in
                            let database = try await AppDatabase.recoverOnDisk(from: url)
                            launch = .ready(Dependencies(database: database))
                        }
                    }
                    .navigationTitle("Восстановление")
                }
                .disabled(lock.isLocked)
                .accessibilityHidden(lock.isLocked)
            case let .ready(dependencies):
                tabs(dependencies)
            }
        }
        .onOpenURL { url in
            guard url.isFileURL else { return }
            guard !incomingFiles.contains(url) else { return }
            incomingFiles.append(url)
            shouldSelectImport = true
        }
        .onChange(of: shouldSelectImport && lock.nextFile(in: $incomingFiles).wrappedValue != nil) { _, ready in
            guard ready else { return }
            // Ожидающий файл не возвращает пользователя на вкладку после каждой разблокировки.
            shouldSelectImport = false
            selectedTab = .import
        }
        // Одна блокировка на весь запуск, включая сбой, повтор и восстановление.
        .appLock(lock)
        .preferredColorScheme(appearance.colorScheme)
    }

    private func tabs(_ dependencies: Dependencies) -> some View {
        TabView(selection: $selectedTab) {
            Tab("Обзор", systemImage: "chart.pie", value: .overview) {
                AnalyticsScreen(
                    analytics: dependencies.analytics,
                    categories: dependencies.categories,
                    loadRates: { [loader = dependencies.exchangeRates] keys in _ = await loader.load(keys) }
                )
            }
            Tab("Операции", systemImage: "list.bullet.rectangle", value: .transactions) {
                TransactionsScreen(
                    transactions: dependencies.transactions,
                    accounts: dependencies.accounts,
                    categories: dependencies.categories,
                    categorizer: dependencies.categorizer,
                    rules: dependencies.categoryRules,
                    isQuickReviewPresented: $isQuickReviewPresented
                )
            }
            Tab("Импорт", systemImage: "square.and.arrow.down", value: .import) {
                ImportScreen(
                    registry: dependencies.parserRegistry,
                    banks: BankParsersBY.banks,
                    accounts: dependencies.accounts,
                    transactions: dependencies.transactions,
                    imports: dependencies.imports,
                    categories: dependencies.categories,
                    categorizer: dependencies.categorizer,
                    incomingFile: lock.nextFile(in: $incomingFiles),
                    onReviewCategories: {
                        selectedTab = .transactions
                        isQuickReviewPresented = true
                    }
                )
            }
            Tab("Счета", systemImage: "creditcard", value: .accounts) {
                AccountsScreen(
                    repository: dependencies.accounts,
                    observeRates: dependencies.rateCache.observeRates,
                    loadRates: { [loader = dependencies.exchangeRates] keys in _ = await loader.load(keys) }
                )
            }
            Tab("Настройки", systemImage: "gearshape", value: .settings) {
                SettingsScreen(lock: lock, backup: dependencies.backup) {
                    CategoriesScreen(repository: dependencies.categories, rules: dependencies.categoryRules)
                }
            }
        }
        // Версию сбрасывает и восстановление из копии: тогда раскладка запускается сразу, без перезапуска.
        .task(id: categorizedWithRulesVersion) { await categorizeWithNewRules(dependencies) }
    }

    /// После обновления встроенных правил раскладывает уже загруженные операции без категории.
    /// Один раз на версию правил и после восстановления из копии; при ошибке повторит при следующем запуске.
    private func categorizeWithNewRules(_ dependencies: Dependencies) async {
        guard categorizedWithRulesVersion < BuiltInRules.version else { return }
        do {
            try await CategoryBackfill.run(transactions: dependencies.transactions, categorizer: dependencies.categorizer)
            categorizedWithRulesVersion = BuiltInRules.version
        } catch {
            // Не критично: операции останутся без категории до следующего запуска.
        }
    }
}

#Preview {
    if let dependencies = try? Dependencies.inMemory() {
        AppRootView(dependencies: dependencies)
    }
}
