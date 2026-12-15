import Darwin
import Foundation

/// iOS передаёт копию через Documents/Inbox или tmp/<bundle id>-Inbox.
/// У разных выписок может совпасть путь, пока пользователь проверяет первую.
package struct StatementInbox: Sendable {
    private let documents: URL?
    private let temporary: URL
    private let bundleID: String?
    private let pendingRoot: URL?

    /// Без собственного каталога очереди передаём URL как есть.
    package init(
        documents: URL? = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first,
        temporary: URL = FileManager.default.temporaryDirectory, bundleID: String? = Bundle.main.bundleIdentifier,
        pendingRoot: URL? = nil
    ) {
        self.documents = documents
        self.temporary = temporary
        self.bundleID = bundleID
        self.pendingRoot = pendingRoot
    }

    /// Только в контейнере iOS. На Mac не обходим общие папки в поисках выписок.
    #if os(iOS)
    package static let app = Self(
        pendingRoot: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("MoneyTalks-Incoming", isDirectory: true)
    )
    #else
    package static let app = Self()
    #endif

    /// До проверки пути не обращаемся к файловой системе по переданному URL.
    /// При блокировке допустимо лишь переименовать собственную копию без чтения байтов.
    /// При отказе системы оставляем исходный URL для обычного открытия после разблокировки.
    package func reserve(_ url: URL) -> URL {
        guard let root = pendingRoot, containsCopy(url) else { return url }
        let files = FileManager.default
        let stamp = Int64(Date.now.timeIntervalSince1970 * 1_000_000)
        let folder = root.appendingPathComponent("\(stamp)-\(UUID())", isDirectory: true)
        let target = folder.appendingPathComponent(url.lastPathComponent, isDirectory: false)
        do {
            try files.createDirectory(at: root, withIntermediateDirectories: true)
            guard type(root) == .typeDirectory else { return url }
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
            // rename не переходит к копированию при разных томах и не читает содержимое.
            guard rename(url.path, target.path) == 0 else {
                _ = rmdir(folder.path)
                return url
            }
            return target
        } catch {
            return url
        }
    }

    /// После перезапуска подбираем ожидающие и прерванные до показа результата запросы.
    /// Вызывается после разблокировки. Внешние URL не сохраняются между запусками.
    package func pending() -> [URL] {
        guard let root = pendingRoot, type(root) == .typeDirectory else { return [] }
        let files = FileManager.default
        let names = (try? files.contentsOfDirectory(atPath: root.path)) ?? []
        return names.sorted().compactMap { name in
            let folder = root.appendingPathComponent(name, isDirectory: true)
            guard isRequestFolder(folder), let items = try? files.contentsOfDirectory(atPath: folder.path),
                  items.count == 1, let item = items.first else { return nil }
            let file = folder.appendingPathComponent(item, isDirectory: false)
            return type(file) == .typeRegular ? file : nil
        }
    }

    /// В режиме без очереди удаляем системную копию сразу после успешного чтения.
    /// При неудачном переносе в очередь исходный путь уже мог занять новый файл.
    func removeReadCopy(_ url: URL) {
        guard pendingRoot == nil, containsCopy(url) else { return }
        _ = unlink(url.path)
    }

    /// После показа результата или отмены удаляем исключительно копию этого запроса.
    func discardReservation(_ url: URL) {
        let folder = url.deletingLastPathComponent()
        guard isRequestFolder(folder), type(url) == .typeRegular else { return }
        if unlink(url.path) == 0 { _ = rmdir(folder.path) }
    }

    /// Симлинки вместо файла, Inbox или каталога запроса не дают права на перенос и удаление.
    private func containsCopy(_ url: URL) -> Bool {
        guard url.isFileURL, !url.path.contains("\0") else { return false }
        let folder = url.deletingLastPathComponent()
        let documentInbox = documents.map { containerPath($0) + "/Inbox" }
        let temporaryInbox = bundleID.flatMap { $0.isEmpty ? nil : containerPath(temporary) + "/" + $0 + "-Inbox" }
        guard containerPath(folder) == documentInbox || containerPath(folder) == temporaryInbox else { return false }
        return type(folder) == .typeDirectory && type(url) == .typeRegular
    }

    /// iOS использует и /var, и /private/var. Не разрешаем симлинки по входящему URL.
    private func containerPath(_ url: URL) -> String {
        let path = url.path
        return path.hasPrefix("/private/var/") ? String(path.dropFirst("/private".count)) : path
    }

    /// Проверяем структуру и принадлежность каталога перед восстановлением или удалением.
    private func isRequestFolder(_ folder: URL) -> Bool {
        let name = folder.lastPathComponent
        guard let root = pendingRoot, folder.deletingLastPathComponent().path == root.path,
              let separator = name.firstIndex(of: "-"), Int64(name[..<separator]) != nil,
              UUID(uuidString: String(name[separator...].dropFirst())) != nil
        else { return false }
        return type(root) == .typeDirectory && type(folder) == .typeDirectory
    }

    /// Проверяем сам объект, в том числе если он является символической ссылкой.
    private func type(_ url: URL) -> FileAttributeType? {
        try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
    }
}
