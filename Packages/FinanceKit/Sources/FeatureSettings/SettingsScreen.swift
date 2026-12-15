import DesignSystem
import Domain
import SwiftUI

public struct SettingsScreen<Categories: View>: View {
    @AppStorage(SettingsKey.appearance) private var appearance: Appearance = .dark
    @AppStorage(SettingsKey.convertToBaseCurrency) private var convertsToBase = true
    @AppStorage(SettingsKey.baseCurrencyCode) private var baseCurrencyCode = Currency.byn.code

    private let lock: AppLock
    private let backup: any BackupService
    private let categories: () -> Categories
    private let onRestore: @MainActor (RestoreEvent) -> Void

    /// Пока меняется база, корневой экран откладывает первый запуск и обработку входящих файлов.
    /// При успехе он пересоздаёт вкладки с новыми репозиториями и показывает итог замены.
    public init(
        lock: AppLock, backup: any BackupService,
        onRestore: @escaping @MainActor (RestoreEvent) -> Void,
        @ViewBuilder categories: @escaping () -> Categories
    ) {
        self.onRestore = onRestore
        self.lock = lock
        self.backup = backup
        self.categories = categories
    }

    /// Чем подтверждается владелец: Face ID, Touch ID или код-пароль.
    private var method: DeviceAuthMethod { lock.method }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Пересчитывать в основную валюту", isOn: $convertsToBase)
                    if convertsToBase {
                        BaseCurrencyPicker(code: $baseCurrencyCode)
                    }
                } header: {
                    Text("Валюта")
                } footer: {
                    Text(convertsToBase
                        ? "Итоги в Обзоре пересчитываются по официальному курсу НБ РБ на день операции."
                        : "Итоги в Обзоре показываются отдельно по каждой валюте.")
                }

                Section("Оформление") {
                    Picker("Тема", selection: $appearance) {
                        ForEach(Appearance.allCases) { appearance in
                            Text(appearance.title).tag(appearance)
                        }
                    }
                }

                Section {
                    Toggle(isOn: Binding(
                        get: { lock.isEnabled },
                        set: { enabled in Task { await lock.setEnabled(enabled) } }
                    )) {
                        Text("Блокировка: \(Text(method.title))")
                    }
                    .disabled(method == .unavailable || lock.isAuthenticating)
                } header: {
                    Text("Безопасность")
                } footer: {
                    if method == .unavailable {
                        Text("Чтобы включить блокировку, задайте код-пароль в настройках устройства.")
                    } else {
                        Text("При возвращении в приложение после сворачивания понадобится \(Text(method.title)). В переключателе приложений суммы скрыты.")
                    }
                }

                BackupSection(service: backup, lock: lock, onRestore: onRestore)

                Section {
                    NavigationLink("Категории") { categories() }
                }
            }
            .navigationTitle("Настройки")
        }
    }
}

/// Одно поле для настроек и первого запуска. Выбор валюты не переключает режим пересчёта.
package struct BaseCurrencyPicker: View {
    @Binding private var code: String

    /// Связь с кодом основной валюты из настроек устройства.
    package init(code: Binding<String>) {
        _code = code
    }

    package var body: some View {
        Picker(selection: $code) {
            ForEach(Currency.supported) { currency in
                Text(currency.code).tag(currency.code)
            }
        } label: {
            Text("Основная валюта")
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
