import DesignSystem
import Domain
import FeatureAccounts
import FeatureSettings
import SwiftUI

/// Проверка живёт у вкладок, чтобы увидеть первый счёт даже вне «Обзора».
/// Переход к импорту, открытие формы и отмена не завершают первый запуск.
@MainActor
@Observable
final class FirstLaunch {
    /// Только подтверждённое отсутствие истории допускает переход из проверки к приветствию.
    enum State { case checking, welcome, failed, finished }

    private(set) var state: State
    private(set) var isRestoring = false
    private let defaults: UserDefaults

    /// Отметка устройства не зависит от того, остались ли в базе видимые счета.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        state = defaults.bool(forKey: SettingsKey.firstLaunchCompleted) ? .finished : .checking
    }

    /// Отсутствие ответа, отмена и ошибка не подтверждают пустоту базы.
    /// При первом признаке истории наблюдение больше не нужно.
    func observeHistory(_ history: () -> AsyncThrowingStream<Bool, any Error>) async {
        guard state != .finished, !Task.isCancelled else { return }
        state = .checking
        do {
            for try await hasHistory in history() {
                guard !Task.isCancelled, state != .finished else { return }
                if hasHistory {
                    finish()
                    return
                }
                state = .welcome
            }
        } catch {
            // При потере подписки нельзя продолжать предлагать создание первого счёта.
        }
        guard !Task.isCancelled, state != .finished else { return }
        state = .failed
    }

    /// Явный пропуск, существующая история и успешное восстановление завершают шаг один раз.
    func finish() {
        defaults.set(true, forKey: SettingsKey.firstLaunchCompleted)
        state = .finished
    }

    /// Даже пустая восстановленная копия означает, что пользователь выбрал свой способ начала работы.
    func handleRestore(_ event: RestoreEvent) {
        isRestoring = event == .started
        if event == .succeeded { finish() }
    }
}

/// Приветствие занимает место сводки на первой вкладке. У остальных вкладок своя навигация.
struct WelcomeOverview: View {
    let accounts: any AccountRepository
    let openImport: () -> Void
    let skip: () -> Void
    @AppStorage(SettingsKey.baseCurrencyCode) private var baseCurrencyCode = Currency.byn.code

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Добро пожаловать в MoneyTalks")
                            .font(.title2.bold())
                            .accessibilityAddTraits(.isHeader)
                        Text("Операции хранятся на этом устройстве.")
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                    BaseCurrencyPicker(code: $baseCurrencyCode)
                }
                Section {
                    Button(action: openImport) {
                        Label {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Импортировать выписку")
                                    .font(.headline)
                                Text("Перед сохранением вы сможете проверить операции.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "square.and.arrow.down")
                        }
                    }
                    NavigationLink {
                        AddAccountForm(repository: accounts, currency: Currency(code: baseCurrencyCode))
                    } label: {
                        Label("Создать счёт вручную", systemImage: "creditcard")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Button("Пропустить", action: skip)
            }
            .lineLimit(nil)
            .navigationTitle("Обзор")
        }
    }
}
