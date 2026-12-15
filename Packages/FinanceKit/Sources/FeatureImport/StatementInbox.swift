import Darwin
import Foundation
import Synchronization

/// iOS передаёт копию через Documents/Inbox или tmp/<bundle id>-Inbox.
/// У разных выписок может совпасть путь, пока пользователь проверяет первую.
package struct StatementInbox: Sendable {
    private let documents: URL?
    private let temporary: URL
    private let bundleID: String?
    private let pendingRoot: URL?

    /// Без каталога очереди не присваиваем себе системные файлы по их имени.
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

    /// Если кэш недоступен, пробуем выделить отдельный путь в tmp этого же приложения.
    /// На общих для Mac путях очередь не создаём и не ищем.
    private var roots: [URL] {
        guard let pendingRoot else { return [] }
        return [pendingRoot, temporary.appendingPathComponent("MoneyTalks-Incoming", isDirectory: true)]
    }

    /// Проверяем только метаданные собственной копии. Переименование не читает байтов,
    /// не следует по ссылкам и никогда не заменяет файл другого запроса.
    package func reserve(_ url: URL) -> URL {
        guard isInboxPath(url), let original = identity(at: path(url)) else { return url }
        let stamp = Int64(Date.now.timeIntervalSince1970 * 1_000_000)
        let name = "\(stamp)_\(UUID())_\(original)"
        for root in roots {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            let target = folder.appendingPathComponent(url.lastPathComponent, isDirectory: false)
            guard createDirectory(root, existing: true), createDirectory(folder, existing: false) else { continue }
            if identity(at: path(url)) == original, moveItem(path(url), path(target)) {
                guard identity(at: path(target)) == original else {
                    // Смена имени между проверкой и переносом. Никогда не затираем следующее поступление.
                    if moveItem(path(target), path(url)) { removeEmptyFolder(folder) }
                    return url
                }
                return target
            }
            removeEmptyFolder(folder)
        }
        // Не читаем и не удаляем по общему имени, если его не удалось закрепить.
        return url
    }

    /// Вызывается после разблокировки. Завершённые запросы только дочищаем.
    package func pending() -> [URL] {
        var pending: [URL] = []
        for root in roots {
            for name in names(in: root) {
                let folder = root.appendingPathComponent(name, isDirectory: true)
                guard let expected = expectedIdentity(in: folder) else { continue }
                let items = names(in: folder)
                guard items.count == 1, let item = items.first else { continue }
                let url = folder.appendingPathComponent(item, isDirectory: false)
                guard identity(at: path(url)) == expected else { continue }
                if name.hasPrefix("done-") {
                    removeCopy(url, expected: expected)
                } else {
                    pending.append(url)
                }
            }
        }
        return pending.sorted {
            $0.deletingLastPathComponent().lastPathComponent < $1.deletingLastPathComponent().lastPathComponent
        }
    }

    /// Порционное чтение. В тесте медленный поставщик может задержать одну порцию.
    var readChunk: @Sendable (FileHandle) throws -> Data? = { try $0.read(upToCount: 64 * 1024) }

    /// Перед открытием и каждой порцией проверяем отзыв. Главный поток не ждёт
    /// поставщика файла. Уже начатый вызов может завершиться, его результат отбрасываем.
    func read(_ url: URL, fromInbox: Bool, access: borrowing Atomic<Bool>) throws -> Data {
        func checkAccess() throws {
            guard access.load(ordering: .acquiring), !Task.isCancelled else { throw CancellationError() }
        }

        guard url.isFileURL, !url.path.contains("\0"), !fromInbox || !isInboxPath(url) else {
            throw CocoaError(.fileReadNoPermission)
        }
        try checkAccess()
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        try checkAccess()
        let fd = Darwin.open(path(url), O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else {
            switch errno {
            case ENOENT, ENOTDIR: throw CocoaError(.fileReadNoSuchFile)
            case EPERM, EACCES, ELOOP: throw CocoaError(.fileReadNoPermission)
            default: throw CocoaError(.fileReadUnknown)
            }
        }
        defer { close(fd) }
        try checkAccess()
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw CocoaError(.fileReadUnknown)
        }
        let expected = expectedIdentity(in: url.deletingLastPathComponent())
        if isPrivatePath(url) {
            guard fromInbox, let expected, identity(info) == expected else { throw CocoaError(.fileReadUnknown) }
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        var data = Data()
        while true {
            try checkAccess()
            let part = try readChunk(file)
            try checkAccess()
            guard let part, !part.isEmpty else { break }
            data.append(part)
        }
        if let expected, fstat(fd, &info) != 0 || identity(info) != expected {
            throw CocoaError(.fileReadUnknown)
        }
        try checkAccess()
        return data
    }

    /// Сначала выводим запрос из очереди. Даже если unlink не удался, после перезапуска
    /// повторяем только удаление проверенной копии, без нового предпросмотра.
    func discardReservation(_ url: URL) {
        let folder = url.deletingLastPathComponent()
        guard let expected = expectedIdentity(in: folder),
              identity(at: path(url)) == expected, names(in: folder) == [url.lastPathComponent] else { return }
        let done = folder.deletingLastPathComponent()
            .appendingPathComponent("done-" + folder.lastPathComponent, isDirectory: true)
        if moveItem(path(folder), path(done)) {
            removeCopy(done.appendingPathComponent(url.lastPathComponent, isDirectory: false), expected: expected)
        } else {
            removeCopy(url, expected: expected)
        }
    }

    /// Операции подменяем в тестах отказов, не меняя права контейнера.
    /// Перенос в рамках тома не копирует файл и не заменяет существующее имя.
    var moveItem: @Sendable (String, String) -> Bool = {
        renamex_np($0, $1, UInt32(RENAME_EXCL | RENAME_NOFOLLOW_ANY)) == 0
    }
    /// Удаляем одно имя относительно уже проверенного дескриптора папки.
    var removeFile: @Sendable (Int32, String) -> Bool = { unlinkat($0, $1, 0) == 0 }

    /// Удаление относительно открытого каталога защищает от подмены его симлинком.
    private func removeCopy(_ url: URL, expected: String) {
        let folder = url.deletingLastPathComponent()
        let fd = directory(folder)
        guard fd >= 0 else { return }
        defer { close(fd) }
        let name = url.lastPathComponent
        guard identity(at: name, relativeTo: fd) == expected, removeFile(fd, name) else { return }
        removeEmptyFolder(folder)
    }

    /// Только эти два пути считаем системными, без обращения к внешним URL.
    private func isInboxPath(_ url: URL) -> Bool {
        guard url.isFileURL, !url.path.contains("\0") else { return false }
        let folder = path(url.deletingLastPathComponent())
        let documentInbox = documents.map { path($0) + "/Inbox" }
        let temporaryInbox = bundleID.flatMap { $0.isEmpty ? nil : path(temporary) + "/" + $0 + "-Inbox" }
        return folder == documentInbox || folder == temporaryInbox
    }

    /// Прямую ссылку извне на чужой запрос не принимаем за новое обращение.
    package func isPrivatePath(_ url: URL) -> Bool {
        roots.contains { path(url).hasPrefix(path($0) + "/") }
    }

    /// Имя папки сохраняет исходную идентичность файла между запусками.
    private func expectedIdentity(in folder: URL) -> String? {
        guard roots.contains(where: { path($0) == path(folder.deletingLastPathComponent()) }) else { return nil }
        let name = folder.lastPathComponent
        let parts = name.dropFirst(name.hasPrefix("done-") ? 5 : 0).split(separator: "_")
        guard parts.count == 3, Int64(parts[0]) != nil, UUID(uuidString: String(parts[1])) != nil else { return nil }
        return String(parts[2])
    }

    /// Идентичность копии в контейнере, включая перезапись на том же inode.
    /// Для проверки повторного импорта по-прежнему используется SHA-256 содержимого.
    private func identity(_ info: stat) -> String? {
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else { return nil }
        let birth = info.st_birthtimespec
        let modified = info.st_mtimespec
        return "\(info.st_dev).\(info.st_ino).\(birth.tv_sec).\(birth.tv_nsec).\(modified.tv_sec).\(modified.tv_nsec).\(info.st_size)"
    }

    /// Проверка относительно открытого каталога либо по полному пути без переходов по ссылкам.
    private func identity(at name: String, relativeTo directory: Int32 = AT_FDCWD) -> String? {
        var info = stat()
        guard fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 else { return nil }
        return identity(info)
    }

    /// Системные сокращения раскрываем без обхода пользовательских ссылок.
    private func path(_ url: URL) -> String {
        let path = url.path
        return path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
    }

    /// Вызывающий код закрывает дескриптор сам либо передаёт его в fdopendir.
    private func directory(_ url: URL) -> Int32 {
        Darwin.open(path(url), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
    }

    /// Повторное использование разрешено для корня, папку запроса создаём заново.
    private func createDirectory(_ url: URL, existing: Bool) -> Bool {
        let parent = directory(url.deletingLastPathComponent())
        guard parent >= 0 else { return false }
        defer { close(parent) }
        return mkdirat(parent, url.lastPathComponent, 0o700) == 0 || (existing && errno == EEXIST)
    }

    /// Никогда не выполняем рекурсивную очистку входящих файлов.
    private func removeEmptyFolder(_ url: URL) {
        let parent = directory(url.deletingLastPathComponent())
        guard parent >= 0 else { return }
        defer { close(parent) }
        _ = unlinkat(parent, url.lastPathComponent, AT_REMOVEDIR)
    }

    /// Перечисляем открытый каталог, не разрешая симлинки в пути к нему.
    private func names(in url: URL) -> [String] {
        let fd = directory(url)
        guard fd >= 0 else { return [] }
        guard let entries = fdopendir(fd) else { close(fd); return [] }
        defer { closedir(entries) }
        var names: [String] = []
        while let entry = readdir(entries) {
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names
    }
}
