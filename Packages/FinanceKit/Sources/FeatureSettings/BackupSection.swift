import DesignSystem
import Domain
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Общий сценарий выбора и подтверждения для настроек и сбоя при запуске.
@MainActor
@Observable
final class BackupModel {
    enum Mode {
        case settings(any BackupService)
        case recovery(retry: @MainActor () -> Void, restore: @MainActor (URL) async throws -> Void)
    }

    private(set) var isWorking = false
    private(set) var exportDocument: BackupDocument?
    // Система закрывает окно до вызова обработчика. Сохраняем документ до завершения экспорта.
    var isExporting = false
    var pendingRestore: URL?
    var message: String?

    let mode: Mode
    let lock: AppLock
    private let defaults: UserDefaults

    init(mode: Mode, lock: AppLock, defaults: UserDefaults = .standard) {
        self.mode = mode
        self.lock = lock
        self.defaults = defaults
    }

    nonisolated static func fileName(on date: Date = .now) -> String {
        "MoneyTalks-\(ExchangeRateKey.day(for: date)).sqlite"
    }

    var canStart: Bool { !lock.isLocked && !isWorking && exportDocument == nil }

    func retry() {
        guard canStart, case let .recovery(retry, _) = mode else { return }
        retry()
    }

    func prepareExport() async {
        guard canStart, case let .settings(service) = mode else { return }
        isWorking = true
        defer { isWorking = false }
        let document = BackupDocument()
        do {
            try await service.exportBackup(to: document.url)
            guard !lock.isLocked else { return }
            exportDocument = document
            isExporting = true
        } catch {
            message = String(localized: "Не удалось сохранить копию. Проверьте свободное место и повторите попытку.")
        }
    }

    func finishExport(_ result: Result<URL, any Error>?) {
        guard let document = exportDocument else { return }
        document.remove()
        exportDocument = nil
        isExporting = false
        switch result {
        case .success:
            message = String(localized: "Резервная копия сохранена.")
        case let .failure(error) where (error as? CocoaError)?.code != .userCancelled:
            message = String(localized: "Не удалось сохранить копию. Проверьте свободное место и повторите попытку.")
        default:
            break
        }
    }

    func finishImport(_ result: Result<[URL], any Error>?) {
        pendingRestore = nil
        guard canStart else { return }
        switch result {
        case let .success(urls):
            pendingRestore = urls.first
        case let .failure(error) where (error as? CocoaError)?.code != .userCancelled:
            message = String(localized: "Не удалось открыть файл. Выберите его ещё раз.")
        default:
            break
        }
    }

    func restore(from url: URL) async {
        guard canStart else { return }
        isWorking = true
        defer { isWorking = false }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            switch mode {
            case let .settings(service):
                try await service.restoreBackup(from: url)
                message = String(localized: "Данные восстановлены из копии.")
            case let .recovery(_, restore):
                try await restore(url)
            }
            // После успешной замены заново применяем текущие встроенные правила.
            defaults.removeObject(forKey: SettingsKey.categorizedWithRulesVersion)
        } catch BackupError.notBackup {
            message = String(localized: "Файл повреждён или не является резервной копией MoneyTalks. Выберите другую копию.")
        } catch BackupError.newerVersion {
            message = String(localized: "Копия сделана более новой версией MoneyTalks. Обновите приложение и повторите.")
        } catch {
            message = String(localized: "Не удалось восстановить копию. Проверьте доступ к файлу и свободное место.")
        }
    }
}

/// Каждый экспорт владеет отдельным файлом, в том числе при ошибке или закрытии экрана.
final class BackupDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("MoneyTalks-\(UUID()).sqlite")

    init() {}

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.featureUnsupported)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try FileWrapper(url: url)
    }

    func remove() {
        try? FileManager.default.removeItem(at: url)
    }

    deinit { remove() }
}

public struct BackupSection: View {
    @State private var model: BackupModel
    @State private var isImporting = false
    @State private var confirmsExport = false

    init(service: any BackupService, lock: AppLock) {
        _model = State(initialValue: BackupModel(mode: .settings(service), lock: lock))
    }

    public init(
        lock: AppLock,
        retry: @escaping @MainActor () -> Void,
        restore: @escaping @MainActor (URL) async throws -> Void
    ) {
        _model = State(initialValue: BackupModel(mode: .recovery(retry: retry, restore: restore), lock: lock))
    }

    public var body: some View {
        Section {
            switch model.mode {
            case .settings:
                Button("Сохранить резервную копию") { confirmsExport = true }
            case .recovery:
                Button("Повторить попытку") { model.retry() }
            }
            Button("Восстановить из копии") { isImporting = true }
            if model.isWorking { ProgressView() }
        } header: {
            Text("Данные")
        } footer: {
            if case .settings = model.mode {
                Text("Данные хранятся на этом устройстве. Сохраняйте копию в надёжном месте, чтобы перенести историю на другой телефон.")
            }
        }
        .disabled(!model.canStart)
        .confirmationDialog("Сохранить копию без пароля?", isPresented: $confirmsExport, titleVisibility: .visible) {
            Button("Сохранить") { Task { await model.prepareExport() } }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Файл SQLite содержит финансовую историю без пароля. Любой, у кого есть файл, сможет её прочитать. Настройки приложения на этом устройстве, включая блокировку, в копию не входят.")
        }
        .fileExporter(
            isPresented: $model.isExporting,
            document: model.exportDocument,
            contentTypes: [.data],
            defaultFilename: BackupModel.fileName()
        ) { result in
            model.finishExport(result)
        } onCancellation: {
            model.finishExport(nil)
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            model.finishImport(result)
        } onCancellation: {
            model.finishImport(nil)
        }
        .confirmationDialog(
            "Заменить данные копией?",
            isPresented: Binding(get: { model.pendingRestore != nil }, set: { if !$0 { model.pendingRestore = nil } }),
            titleVisibility: .visible,
            presenting: model.pendingRestore
        ) { url in
            // URL принадлежит этому диалогу. SwiftUI может очистить pendingRestore до запуска Task.
            Button("Заменить", role: .destructive) { Task { await model.restore(from: url) } }
            Button("Отмена", role: .cancel) {}
        } message: { url in
            Text("Файл «\(url.lastPathComponent)» заменит все счета, операции, категории и правила. Настройки приложения и блокировки сохранятся.")
        }
        .alert(
            model.message ?? "",
            isPresented: Binding(get: { model.message != nil && !model.lock.isLocked }, set: { if !$0 { model.message = nil } })
        ) {
            Button("OK", role: .cancel) {}
        }
        .onChange(of: model.lock.isLocked) { _, locked in
            if locked {
                confirmsExport = false
                isImporting = false
                model.pendingRestore = nil
                model.finishExport(nil)
            }
        }
    }
}
