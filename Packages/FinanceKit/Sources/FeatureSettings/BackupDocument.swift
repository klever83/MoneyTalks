import Darwin
import Foundation
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#endif

/// Готовим общую папку до открытия базы, в том числе при запуске в режиме восстановления.
package func prepareBackupExports() { _ = BackupExportDirectory.shared }

/// Один экземпляр на весь процесс. Повторный запуск сцены не затронет
/// файл, который в это время сохраняется в другом окне.
struct BackupExportDirectory: Sendable {
    #if os(iOS)
    static let shared = Self(root: FileManager.default.temporaryDirectory)
    #else
    // Вне контейнера приложения не сканируем общую временную папку Mac.
    static let shared = Self(root: FileManager.default.temporaryDirectory, clean: false)
    #endif

    let root: URL

    init(root: URL, clean: Bool = true) {
        self.root = root
        if clean { BackupDocument.cleanAbandoned(in: root) }
    }
}

/// Экспорт владеет одной временной папкой. Её имя отделяет наши снимки
/// от документов, которые система передала приложению через «Открыть в».
final class BackupDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.data]
    let url: URL

    private static let prefix = "MoneyTalks-export-"

    init(in directory: BackupExportDirectory = .shared, date: Date = .now) throws {
        let folder = directory.root.appendingPathComponent(Self.prefix + UUID().uuidString, isDirectory: true)
        url = folder.appendingPathComponent(BackupModel.fileName(on: date))
        var attributes: [FileAttributeKey: Any] = [:]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.complete
        #endif
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: attributes)
    }

    init(configuration: ReadConfiguration) throws {
        throw CocoaError(.featureUnsupported)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try FileWrapper(url: url)
    }

    /// Очистка после аварийного завершения. Прежняя версия оставляла файл
    /// MoneyTalks-<UUID>.sqlite прямо в tmp. Не обходим чужие папки и ссылки.
    static func cleanAbandoned(in root: URL) {
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
        guard let entries = try? files.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys)) else { return }
        // Старые экспорты могли прерваться ещё во время записи SQLite.
        let suffixes = [".sqlite", ".sqlite-wal", ".sqlite-shm", ".sqlite-journal"]
        for path in entries {
            let name = path.lastPathComponent
            guard name.hasPrefix("MoneyTalks-"),
                  let info = try? path.resourceValues(forKeys: keys), info.isSymbolicLink == false else { continue }
            if info.isDirectory == true, name.hasPrefix(prefix),
               UUID(uuidString: String(name.dropFirst(prefix.count))) != nil {
                removeSnapshot(in: path)
            } else if info.isRegularFile == true, let suffix = suffixes.first(where: name.hasSuffix),
                      UUID(uuidString: String(name.dropFirst("MoneyTalks-".count).dropLast(suffix.count))) != nil {
                try? files.removeItem(at: path)
            }
        }
    }

    /// Даже в нашей папке не удаляем посторонние файлы и ссылки. rmdir
    /// не затронет содержимое, появившееся после чтения списка.
    private static func removeSnapshot(in folder: URL) {
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isRegularFileKey]
        guard let directory = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              directory.isDirectory == true, directory.isSymbolicLink == false,
              let contents = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))
        else { return }
        let name = /MoneyTalks-[0-9]{4}-[0-9]{2}-[0-9]{2}\.sqlite(?:-wal|-shm|-journal)?/
        for item in contents where item.lastPathComponent.wholeMatch(of: name) != nil {
            guard let info = try? item.resourceValues(forKeys: keys), info.isSymbolicLink == false,
                  info.isRegularFile == true else { continue }
            try? files.removeItem(at: item)
        }
        folder.withUnsafeFileSystemRepresentation { path in
            if let path { _ = Darwin.rmdir(path) }
        }
    }

    func remove() { Self.removeSnapshot(in: url.deletingLastPathComponent()) }

    deinit { remove() }
}

#if os(iOS)
/// Передаём системному диалогу готовый снимок. При использовании FileWrapper
/// SwiftUI создаёт ещё одну копию, путь к которой не возвращается при отмене.
struct BackupExportPicker: UIViewControllerRepresentable {
    let source: URL
    let finish: @MainActor (URL?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let controller = UIDocumentPickerViewController(forExporting: [source], asCopy: true)
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    @MainActor
    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let finish: @MainActor (URL?) -> Void
        init(finish: @escaping @MainActor (URL?) -> Void) { self.finish = finish }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            finish(urls.first)
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            finish(nil)
        }
    }
}
#endif
