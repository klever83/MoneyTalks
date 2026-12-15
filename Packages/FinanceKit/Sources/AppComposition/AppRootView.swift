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

/// Каждый вызов «Открыть в» — отдельный запрос. Даже у разных файлов может совпасть URL.
/// После перехода оставшийся файл не перехватывает вкладку при каждой разблокировке.
struct TabNavigation {
    /// Порядок вкладок совпадает с корневым TabView.
    enum Tab: Hashable {
        case overview, transactions, `import`, accounts, settings
    }

    var selectedTab = Tab.overview
    var incomingFiles: [URL] = []
    private(set) var importRequested = false

    /// До первого разблокированного запуска новые запросы ждут восстановления предыдущих.
    private(set) var didResume = false
    private let inbox: StatementInbox

    /// В тестах можно передать изолированные каталоги вместо контейнера приложения.
    init(inbox: StatementInbox = .app) {
        self.inbox = inbox
    }

    /// Даже готовый результат не показан, пока пользователь на другой вкладке.
    var showsImport: Bool { didResume && selectedTab == .import }

    /// Во время запуска и блокировки сохраняем место в очереди без чтения содержимого.
    mutating func receive(_ url: URL) {
        guard url.isFileURL, !inbox.isPrivatePath(url) else { return }
        incomingFiles.append(inbox.reserve(url))
        importRequested = true
    }

    /// Один раз после разблокировки возвращаем непрочитанные копии предыдущего запуска.
    /// Убираем только пересечение с уже выделенными путями этого запуска, не исходные URL.
    mutating func selectImportIfNeeded(canOpen: Bool) {
        guard canOpen else { return }
        if !didResume {
            didResume = true
            let queued = Set(incomingFiles)
            let pending = inbox.pending().filter { !queued.contains($0) }
            incomingFiles.insert(contentsOf: pending, at: 0)
            if !pending.isEmpty { importRequested = true }
        }
        guard importRequested else { return }
        importRequested = false
        selectedTab = .import
    }
}

/// Вкладки и первый запуск доступны только после открытия базы или восстановления из копии.
public struct AppRootView: View {
    private enum Launch {
        case opening, failed
        case ready(Dependencies)
    }

    @State private var launch: Launch
    @State private var lock = AppLock()
    @AppStorage(SettingsKey.appearance) private var appearance: Appearance = .dark
    @AppStorage(SettingsKey.categorizedWithRulesVersion) private var categorizedWithRulesVersion = 0
    @State private var navigation = TabNavigation()
    @State private var firstLaunch = FirstLaunch()
    @State private var historyRetry = 0
    /// Подтверждение замены переживает пересоздание вкладок, включая настройки.
    @State private var showsRestored = false
    /// Анкета разбора трат, открытая с экрана импорта.
    @State private var isQuickReviewPresented = false

    /// Без переданных зависимостей сначала открывает базу на диске с возможностью восстановления.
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
                            firstLaunch.finish()
                            launch = .ready(Dependencies(database: database))
                        }
                    }
                    .navigationTitle("Восстановление")
                }
                .disabled(lock.isLocked)
                .accessibilityHidden(lock.isLocked)
            case let .ready(dependencies):
                tabs(dependencies)
                    .id(ObjectIdentifier(dependencies.database))
                    .disabled(!dependencies.database.session.canWrite)
                    .allowsHitTesting(dependencies.database.session.canWrite)
            }
        }
        .alert("Данные восстановлены из копии.", isPresented: Binding(
            get: { showsRestored && !lock.isLocked },
            set: { if !$0 { showsRestored = false } }
        )) {
            Button("OK", role: .cancel) {}
        }
        .onOpenURL { navigation.receive($0) }
        // Одна блокировка на весь запуск, включая сбой, повтор и восстановление.
        .appLock(lock)
        .preferredColorScheme(appearance.colorScheme)
    }

    /// Не заменяем содержимое обычного «Обзора» при смене вкладки или блокировке.
    @ViewBuilder
    private func overview(_ dependencies: Dependencies) -> some View {
        switch firstLaunch.state {
        case .finished:
            AnalyticsScreen(
                analytics: dependencies.analytics,
                categories: dependencies.categories,
                loadRates: { [loader = dependencies.exchangeRates] keys in _ = await loader.load(keys) }
            )
        case .checking:
            ProgressView()
        case .failed:
            ContentUnavailableView {
                Label("Не удалось загрузить обзор", systemImage: "exclamationmark.triangle")
            } actions: {
                Button("Повторить попытку") { historyRetry += 1 }
            }
        case .welcome:
            // Сохраняем стек и черновик при блокировке. Файл открывается на другой вкладке.
            let show = canOpen && navigation.didResume && !navigation.importRequested
            WelcomeOverview(
                accounts: dependencies.accounts,
                openImport: { navigation.selectedTab = .import },
                skip: firstLaunch.finish
            )
            .disabled(!show)
            .accessibilityHidden(!show)
            .opacity(show ? 1 : 0)
            .background { if !show { ProgressView() } }
        }
    }

    /// Входящая выписка ждёт окончания замены и закрытия сообщения, которое скрывает превью.
    private var canOpen: Bool { lock.canInteract && !firstLaunch.isRestoring && !showsRestored }

    /// При отмене проверки сохраняем вкладки с их черновиками. Только успешная
    /// замена создаёт новые экраны с правом записи в восстановленную базу.
    private func tabs(_ dependencies: Dependencies) -> some View {
        TabView(selection: $navigation.selectedTab) {
            Tab("Обзор", systemImage: "chart.pie", value: .overview) {
                overview(dependencies)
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
                    canReadFiles: { canOpen && navigation.showsImport },
                    incomingFile: lock.nextFile(in: $navigation.incomingFiles) {
                        navigation.didResume && canOpen
                    },
                    onReviewCategories: {
                        navigation.selectedTab = .transactions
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
                SettingsScreen(lock: lock, backup: dependencies.backup, onRestore: { event in
                    firstLaunch.handleRestore(event)
                    guard event == .succeeded else { return }
                    // Закрываем старые формы, превью и сообщения. Очередь из «Файлов» живёт выше вкладок.
                    isQuickReviewPresented = false
                    launch = .ready(Dependencies(database: dependencies.database.afterRestore()))
                    showsRestored = true
                }) {
                    CategoriesScreen(repository: dependencies.categories, rules: dependencies.categoryRules)
                }
            }
        }
        .onChange(of: (!navigation.didResume || navigation.importRequested) && canOpen, initial: true) { _, _ in
            navigation.selectImportIfNeeded(canOpen: canOpen)
        }
        .task(id: firstLaunch.state == .finished ? nil : historyRetry) {
            await firstLaunch.observeHistory(dependencies.observeUserHistory)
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
            guard !Task.isCancelled, dependencies.database.session.canWrite else { return }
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
