import DesignSystem
import Domain
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// События подтверждённой замены базы. Отмена выбора файла ничего не меняет.
/// Отмена проверки даёт failed. После succeeded владелец вкладок создаёт новый сеанс.
public enum RestoreEvent: Sendable {
    case started, succeeded, failed
}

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
    private weak var dismissedDocument: BackupDocument?
    private var pickerResult: URL?
    var pendingRestore: URL?
    var message: String?

    let mode: Mode
    let lock: AppLock
    private let defaults: UserDefaults

    private let onRestore: @MainActor (RestoreEvent) -> Void

    /// Сообщает о замене базы отдельно от экспорта и выбора файла.
    init(
        mode: Mode, lock: AppLock, defaults: UserDefaults = .standard,
        onRestore: @escaping @MainActor (RestoreEvent) -> Void = { _ in }
    ) {
        self.onRestore = onRestore
        self.mode = mode
        self.lock = lock
        self.defaults = defaults
    }

    nonisolated static func fileName(on date: Date = .now) -> String {
        "MoneyTalks-\(ExchangeRateKey.day(for: date)).sqlite"
    }

    /// При сбое запуска ещё нет открытой базы и допуска к ней. Повтор и аварийное
    /// восстановление зависят только от блокировки и занятости самого экрана.
    private var session: DatabaseSession? {
        guard case let .settings(service) = mode else { return nil }
        return service.session
    }

    /// Экспорт снимка и завершение выбора файла допустимы даже при обычной записи.
    var canStart: Bool { !lock.isLocked && !isWorking && exportDocument == nil && (session?.canWrite ?? true) }

    /// Проверяем занятость и при показе кнопки, и при обработке отложенного подтверждения.
    var canRestore: Bool { canStart && (session?.canRestore ?? true) }

    func retry() {
        guard canStart, case let .recovery(retry, _) = mode else { return }
        retry()
    }

    func prepareExport() async {
        guard canStart, case let .settings(service) = mode else { return }
        dismissedDocument = nil
        isWorking = true
        defer { isWorking = false }
        do {
            let document = try BackupDocument()
            try await service.exportBackup(to: document.url)
            guard !lock.isLocked else { return }
            exportDocument = document
            isExporting = true
        } catch {
            message = String(localized: "Не удалось сохранить копию. Проверьте свободное место и повторите попытку.")
        }
    }

    /// В iOS закрытие sheet и ответ UIDocumentPicker приходят в любом порядке.
    /// При закрытии свайпом ответа может вообще не быть. Файл очищаем сразу,
    /// а поздний успех принимаем только от этого же диалога до новой операции.
    func dismissPicker() {
        guard !isExporting, let document = exportDocument else { return }
        let result = pickerResult
        finishExport(result.map { .success($0) })
        if result == nil { dismissedDocument = document }
    }

    func finishPicker(_ document: BackupDocument, destination: URL?) {
        guard !lock.isLocked else { return }
        if document === exportDocument {
            pickerResult = destination
            isExporting = false
        } else if document === dismissedDocument, canStart {
            dismissedDocument = nil
            reportExport(destination.map { .success($0) })
        }
    }

    func finishExport(_ result: Result<URL, any Error>?) {
        dismissedDocument = nil
        pickerResult = nil
        guard let document = exportDocument else { return }
        document.remove()
        exportDocument = nil
        isExporting = false
        reportExport(result)
    }

    private func reportExport(_ result: Result<URL, any Error>?) {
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
        dismissedDocument = nil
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

    /// Закрываем запись до проверки копии. При отмене ждём ответа службы, так как
    /// замена могла уже завершиться. Повтор и аварийное восстановление обходятся без сеанса.
    func restore(from url: URL) async {
        guard !Task.isCancelled, canStart else { return }
        if let session, !session.beginRestore() { return }
        message = nil
        isWorking = true
        onRestore(.started)
        var result = RestoreEvent.failed
        defer {
            session?.endRestore(replaced: result == .succeeded)
            isWorking = false
            onRestore(result)
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            switch mode {
            case let .settings(service):
                try await service.restoreBackup(from: url)
            case let .recovery(_, restore):
                try await restore(url)
            }
            // После успешной замены заново применяем текущие встроенные правила.
            defaults.removeObject(forKey: SettingsKey.categorizedWithRulesVersion)
            result = .succeeded
        } catch is CancellationError {
            // До замены не было изменений. Возвращаем прежние экраны без сообщения об успехе.
        } catch BackupError.notBackup {
            message = String(localized: "Файл повреждён или не является резервной копией MoneyTalks. Выберите другую копию.")
        } catch BackupError.newerVersion {
            message = String(localized: "Копия сделана более новой версией MoneyTalks. Обновите приложение и повторите.")
        } catch {
            message = String(localized: "Не удалось восстановить копию. Проверьте доступ к файлу и свободное место.")
        }
    }
}

public struct BackupSection: View {
    @State private var model: BackupModel
    @State private var isImporting = false
    @State private var confirmsExport = false

    /// Из настроек передаём события восстановления корневой навигации.
    init(service: any BackupService, lock: AppLock, onRestore: @escaping @MainActor (RestoreEvent) -> Void) {
        _model = State(initialValue: BackupModel(mode: .settings(service), lock: lock, onRestore: onRestore))
    }

    /// При ошибке открытия базы нет сеанса вкладок, можно выбрать другую копию или повторить запуск.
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
                    #if os(iOS)
                    .sheet(isPresented: $model.isExporting, onDismiss: model.dismissPicker) {
                        if let document = model.exportDocument {
                            BackupExportPicker(source: document.url) { destination in
                                model.finishPicker(document, destination: destination)
                            }
                            .ignoresSafeArea()
                            .disabled(false)
                        }
                    }
                    #else
                    .fileExporter(
                        isPresented: $model.isExporting,
                        document: model.exportDocument,
                        contentTypes: [.data],
                        defaultFilename: model.exportDocument?.url.lastPathComponent
                    ) { [document = model.exportDocument] result in
                        if let document, document === model.exportDocument { model.finishExport(result) }
                    } onCancellation: { [document = model.exportDocument] in
                        if let document, document === model.exportDocument { model.finishExport(nil) }
                    }
                    #endif
            case .recovery:
                Button("Повторить попытку") { model.retry() }
            }
            Button("Восстановить из копии") { isImporting = true }
                .disabled(!model.canRestore)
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
                .disabled(!model.canRestore)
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
