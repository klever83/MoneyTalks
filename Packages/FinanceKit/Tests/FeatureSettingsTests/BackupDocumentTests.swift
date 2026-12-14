import DesignSystem
@testable import FeatureSettings
import Foundation
import Testing

@Suite("Временные файлы резервной копии")
struct BackupDocumentTests {
    private let files = FileManager.default

    @Test("При запуске удаляются только наши незавершённые экспорты, включая прежние файлы")
    func interrupted() throws {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        let document = try BackupDocument(in: root)
        try Data([1]).write(to: document.url)
        let legacy = root.appendingPathComponent("MoneyTalks-\(UUID()).sqlite")
        try Data([2]).write(to: legacy)
        let journals = ["-wal", "-shm", "-journal"].map { URL(fileURLWithPath: legacy.path + $0) }
        for path in journals { try Data([4]).write(to: path) }
        let saved = root.appendingPathComponent(document.url.lastPathComponent)
        let unrelated = root.appendingPathComponent("MoneyTalks-export-preview")
        let unowned = root.appendingPathComponent("MoneyTalks-sample.sqlite")
        let other = root.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: other, withIntermediateDirectories: false)
        let nested = other.appendingPathComponent(legacy.lastPathComponent)
        let kept = [saved, unrelated, unowned, nested]
        for path in kept { try Data([3]).write(to: path) }
        let linkedFile = root.appendingPathComponent("MoneyTalks-\(UUID()).sqlite")
        let linkedFolder = root.appendingPathComponent("MoneyTalks-export-\(UUID())")
        try files.createSymbolicLink(at: linkedFile, withDestinationURL: saved)
        try files.createSymbolicLink(at: linkedFolder, withDestinationURL: other)

        BackupDocument.cleanAbandoned(in: root)
        BackupDocument.cleanAbandoned(in: root)
        #expect(!files.fileExists(atPath: document.url.deletingLastPathComponent().path))
        #expect(!files.fileExists(atPath: legacy.path))
        for path in journals { #expect(!files.fileExists(atPath: path.path)) }
        for path in kept + [linkedFile] {
            #expect(try Data(contentsOf: path) == Data([3]))
        }
        #expect(files.fileExists(atPath: linkedFolder.path))
    }

    @Test("Повторная инициализация при живом процессе не прерывает экспорт")
    func active() throws {
        let first = try BackupDocument()
        try Data([1]).write(to: first.url)
        prepareBackupExports()
        let next = try BackupDocument()
        try Data([2]).write(to: next.url)
        #expect(try Data(contentsOf: first.url) == Data([1]))
        first.remove()
        #expect(!files.fileExists(atPath: first.url.deletingLastPathComponent().path))
        #expect(try Data(contentsOf: next.url) == Data([2]))
        next.remove()
        #expect(!files.fileExists(atPath: next.url.deletingLastPathComponent().path))
    }
}
