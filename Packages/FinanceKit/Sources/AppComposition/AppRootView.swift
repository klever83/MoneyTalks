import BankParsersBY
import Categorization
import DesignSystem
import FeatureAccounts
import FeatureAnalytics
import FeatureCategories
import FeatureImport
import FeatureSettings
import FeatureTransactions
import SwiftUI

public struct AppRootView: View {
    private let dependencies: Dependencies
    @AppStorage(SettingsKey.appearance) private var appearance: Appearance = .dark
    @AppStorage(SettingsKey.categorizedWithRulesVersion) private var categorizedWithRulesVersion = 0
    @State private var lock = AppLock()
    @State private var selectedTab = RootTab.overview
    /// Выписка, открытая в MoneyTalks через «Поделиться» или «Открыть в»: её подхватывает вкладка импорта.
    @State private var incomingFiles: [URL] = []
    @State private var shouldSelectImport = false
    /// Анкета разбора трат, открытая с экрана импорта.
    @State private var isQuickReviewPresented = false

    private enum RootTab: Hashable {
        case overview, transactions, `import`, accounts, settings
    }

    public init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    public var body: some View {
        // Пока сцена закрыта, не меняем вкладку и не отдаём файл даже уже открытому импорту.
        let fileToOpen = lock.nextFile(in: $incomingFiles)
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
                    incomingFile: fileToOpen,
                    onReviewCategories: {
                        selectedTab = .transactions
                        isQuickReviewPresented = true
                    }
                )
            }
            Tab("Счета", systemImage: "creditcard", value: .accounts) {
                AccountsScreen(repository: dependencies.accounts)
            }
            Tab("Настройки", systemImage: "gearshape", value: .settings) {
                SettingsScreen(lock: lock, backup: dependencies.backup) {
                    CategoriesScreen(repository: dependencies.categories, rules: dependencies.categoryRules)
                }
            }
        }
        .onOpenURL { url in
            guard url.isFileURL else { return }
            guard !incomingFiles.contains(url) else { return }
            incomingFiles.append(url)
            shouldSelectImport = true
        }
        .onChange(of: shouldSelectImport && fileToOpen.wrappedValue != nil) { _, ready in
            guard ready else { return }
            // Ожидающий файл не возвращает пользователя на вкладку после каждой разблокировки.
            shouldSelectImport = false
            selectedTab = .import
        }
        .appLock(lock)
        .preferredColorScheme(appearance.colorScheme)
        // Версию сбрасывает и восстановление из копии: тогда раскладка запускается сразу, без перезапуска.
        .task(id: categorizedWithRulesVersion) { await categorizeWithNewRules() }
    }

    /// После обновления встроенных правил раскладывает уже загруженные операции без категории.
    /// Один раз на версию правил и после восстановления из копии; при ошибке повторит при следующем запуске.
    private func categorizeWithNewRules() async {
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
