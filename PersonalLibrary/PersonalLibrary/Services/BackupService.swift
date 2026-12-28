import Foundation
import CoreData
import SwiftData
import SQLite3
import ZIPFoundation

/// 备份信息
struct BackupInfo: Identifiable {
    let id = UUID()
    let url: URL
    let date: Date
    let fileSize: Int64

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }

    var formattedDate: String {
        Self.dateFormatter.string(from: date)
    }
}

/// 备份错误
enum BackupError: LocalizedError {
    case databaseNotFound
    case backupTooLarge
    case tooManyArchiveEntries
    case restoreFailed(String)

    var errorDescription: String? {
        switch self {
        case .databaseNotFound:
            return "找不到数据库文件"
        case .backupTooLarge:
            return "备份文件超过可恢复的大小上限"
        case .tooManyArchiveEntries:
            return "备份中的文件和目录超过可恢复的数量上限"
        case .restoreFailed(let reason):
            return "恢复失败：\(reason)"
        }
    }
}

/// 数据库备份与恢复服务
/// 备份分享单个一致快照，恢复时先校验独立副本，下次冷启动才切换活动书库。
final class BackupService {
    static let shared = BackupService()

    /// 数据库文件名（与 ModelConfiguration name 一致）
    private let dbFileName = "PersonalLibrary.store"

    private let databaseURL: URL
    private let backupDirectory: URL
    private let restoreBudget: RestoreBudget

    struct RestoreBudget {
        var maximumBytes: Int64 = .max
        var maximumEntries = 100_000
        var reserveBytes: Int64 = 64 * 1024 * 1024

        func checkSpace(for bytes: Int64, availableBytes: Int64) throws {
            guard bytes <= maximumBytes else { throw BackupError.backupTooLarge }
            guard availableBytes >= bytes, availableBytes - bytes >= reserveBytes else {
                throw BackupError.restoreFailed("可用空间不足，无法恢复备份")
            }
        }
    }

    init(
        databaseURL: URL = ModelConfiguration("PersonalLibrary").url,
        backupDirectory: URL = URL.documentsDirectory.appendingPathComponent("Backups"),
        restoreBudget: RestoreBudget = .init()
    ) {
        self.databaseURL = databaseURL
        self.backupDirectory = backupDirectory
        self.restoreBudget = restoreBudget
    }

    private struct Selection: Codable {
        var active: UUID?
        var pending: UUID?
    }

    private static let selectionLock = NSLock()
    private static var restoresInProgress = Set<UUID>()
    private var automaticSyncs: [UUID: Task<Void, Never>] = [:]
    private(set) var restoreStartupError: Error?
    static let restorePrepared = Notification.Name("LibraryRestorePrepared")
    private var baseDirectory: URL { databaseURL.deletingLastPathComponent() }
    private var selectionURL: URL { baseDirectory.appendingPathComponent("PersonalLibrary.selection") }
    private var restoredLibraries: URL { baseDirectory.appendingPathComponent("RestoredLibraries") }

    private func directory(for generation: UUID) -> URL {
        restoredLibraries.appendingPathComponent(generation.uuidString)
    }

    /// 重新核对当前磁盘库。注册自动任务、写完成时间与恢复发布共用这把锁。
    func withActiveLibrary(_ container: ModelContainer, perform: () -> Void) {
        Self.selectionLock.withLock {
            guard let config = container.configurations.first, !config.isStoredInMemoryOnly,
                  let selection = try? readSelection(), selection.pending == nil,
                  let active = try? store(for: selection.active),
                  active.standardizedFileURL == config.url.standardizedFileURL else { return }
            perform()
        }
    }

    @MainActor
    func runAutomaticSync(in container: ModelContainer, sync: @escaping @MainActor () async -> Void) async {
        let id = UUID()
        var registered: Task<Void, Never>?
        withActiveLibrary(container) {
            let task = Task { if !Task.isCancelled { await sync() } }
            automaticSyncs[id] = task
            registered = task
        }
        guard let registered else { return }
        defer { _ = Self.selectionLock.withLock { automaticSyncs.removeValue(forKey: id) } }
        await withTaskCancellationHandler {
            await registered.value
        } onCancel: {
            registered.cancel()
        }
    }

    private func store(for generation: UUID?) throws -> URL {
        guard let generation else { return databaseURL }
        let url = directory(for: generation).appendingPathComponent(Self.archiveRoot).appendingPathComponent(dbFileName)
        guard FileManager.default.fileExists(atPath: url.path) else { throw BackupError.databaseNotFound }
        return url
    }

    private func readSelection() throws -> Selection {
        do {
            return try JSONDecoder().decode(Selection.self, from: Data(contentsOf: selectionURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return Selection()
        }
    }

    private func writeSelection(_ selection: Selection) throws {
        try JSONEncoder().encode(selection).write(to: selectionURL, options: .atomic)
    }

    /// 在锁内，且仅在活动库已正常打开后，回收中断恢复留下的代次。
    private func removeAbandonedRestores(keeping selection: Selection) {
        let fm = FileManager.default
        let attributes: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        func isDirectory(_ url: URL) -> Bool {
            guard let info = try? url.resourceValues(forKeys: attributes) else { return false }
            return info.isDirectory == true && info.isSymbolicLink != true
        }
        guard isDirectory(restoredLibraries),
              let children = try? fm.contentsOfDirectory(at: restoredLibraries,
                                                          includingPropertiesForKeys: Array(attributes)) else { return }
        for child in children {
            guard let id = UUID(uuidString: child.lastPathComponent), child.lastPathComponent == id.uuidString,
                  id != selection.active, id != selection.pending, !Self.restoresInProgress.contains(id),
                  isDirectory(child), let names = try? fm.contentsOfDirectory(atPath: child.path) else { continue }
            let root = child.appendingPathComponent(Self.archiveRoot)
            guard isDirectory(root) else { continue }
            if Set(names) != [Self.archiveRoot, Self.restoreMarker] {
                // 旧版本没有标记，只有可识别的私家书藏恢复结构才属于可清理范围。
                guard names == [Self.archiveRoot], let contents = try? fm.contentsOfDirectory(atPath: root.path),
                      contents.isEmpty || contents.contains(dbFileName) else { continue }
            }
            try? fm.removeItem(at: child)
        }
    }

    func openForLaunch(_ open: (URL) throws -> ModelContainer) throws -> ModelContainer {
        try Self.selectionLock.withLock {
            var selection = try readSelection()
            guard let pending = selection.pending else {
                let active = try open(store(for: selection.active))
                removeAbandonedRestores(keeping: selection)
                return active
            }
            let old = selection.active
            do {
                let restored = try open(store(for: pending))
                let activated = Selection(active: pending, pending: nil)
                try writeSelection(activated)
                removeAbandonedRestores(keeping: activated)
                return restored
            } catch {
                restoreStartupError = error
                let original = try open(store(for: old))
                selection.pending = nil
                // 取消待恢复标记写入失败时保留两个目录，下次启动可继续恢复。
                if (try? writeSelection(selection)) != nil {
                    removeAbandonedRestores(keeping: selection)
                }
                return original
            }
        }
    }

    /// 旧版备份可能在主文件旁附带 SQLite WAL。
    static func walSidecarURL(for url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + "-wal")
    }

    // MARK: - Public

    /// 创建备份，返回备份文件 URL（用于分享面板）
    func createBackup() async throws -> BackupInfo {
        let database = try Self.selectionLock.withLock { try store(for: readSelection().active) }
        let fm = FileManager.default
        guard fm.fileExists(atPath: database.path) else { throw BackupError.databaseNotFound }
        let staging = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let snapshot = staging.appendingPathComponent(Self.archiveRoot)
        try fm.createDirectory(at: snapshot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }

        // 由 Core Data 处理活动写入、WAL 和外部二进制附件。
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: NSManagedObjectModel())
        try coordinator.replacePersistentStore(
            at: snapshot.appendingPathComponent(dbFileName),
            destinationOptions: [NSSQLitePragmasOption: ["journal_mode": "DELETE"]],
            withPersistentStoreFrom: database, type: .sqlite
        )
        let draft = staging.appendingPathComponent("backup.plbackup")
        try fm.zipItem(at: snapshot, to: draft)
        let size = try Self.regularFileSize(at: draft)
        try validateArchive(Archive(url: draft, accessMode: .read, pathEncoding: nil), size: size)
        let now = Date()
        let directory = backupDirectory
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let name = "PersonalLibrary_\(formatter.string(from: now))_\(UUID().uuidString.prefix(8)).plbackup"
        let destination = directory.appendingPathComponent(name)
        try fm.moveItem(at: draft, to: destination)
        return BackupInfo(url: destination, date: now, fileSize: size)
    }

    private static let archiveRoot = "Library-v1"
    private static let restoreMarker = ".personal-library-restore"

    /// 新归档与旧 SQLite 备份都在独立目录读取、迁移并验证。
    func restoreBackup(from sourceURL: URL) async throws {
        let generation = UUID()
        let directory = directory(for: generation)
        let store = directory.appendingPathComponent(Self.archiveRoot).appendingPathComponent(dbFileName)
        let fm = FileManager.default
        _ = Self.selectionLock.withLock { Self.restoresInProgress.insert(generation) }
        var published = false
        defer {
            if !published { try? fm.removeItem(at: directory) }
            _ = Self.selectionLock.withLock { Self.restoresInProgress.remove(generation) }
        }
        try fm.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: directory.appendingPathComponent(Self.restoreMarker))
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }

        var error: NSError?
        var read: Result<Void, Error>?
        NSFileCoordinator().coordinate(readingItemAt: sourceURL, options: [], error: &error) { url in
            read = Result {
                let size = try Self.regularFileSize(at: url)
                try checkSpace(for: size, in: directory)
                if let archive = try? Archive(url: url, accessMode: .read, pathEncoding: nil) {
                    try extract(archive, size: size, into: directory)
                } else {
                    try Self.validateSQLiteHeader(at: url)
                    let wal = Self.walSidecarURL(for: url)
                    var walSize: Int64?
                    if fm.fileExists(atPath: wal.path) {
                        let bytes = try Self.regularFileSize(at: wal)
                        guard bytes <= restoreBudget.maximumBytes - size else { throw BackupError.backupTooLarge }
                        try checkSpace(for: size + bytes, in: directory)
                        walSize = bytes
                    }
                    try Self.copyRegularFile(at: url, to: store, bytes: size)
                    if let walSize {
                        try Self.copyRegularFile(at: wal, to: Self.walSidecarURL(for: store), bytes: walSize)
                    }
                }
            }
        }
        if let error { throw error }
        guard let read else { throw BackupError.restoreFailed("未能读取所选文件") }
        try read.get()
        try Self.validate(store: store)

        let running = try Self.selectionLock.withLock {
            var selection = try readSelection()
            selection.pending = generation
            try writeSelection(selection)
            published = true
            return Array(automaticSyncs.values)
        }
        for task in running { task.cancel() }
    }

    private static func regularFileSize(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size >= 0 else { throw BackupError.restoreFailed("无法读取备份文件大小") }
        return Int64(size)
    }

    private func checkSpace(for bytes: Int64, in directory: URL) throws {
        let fileSystem = try FileManager.default.attributesOfFileSystem(forPath: directory.path)
        guard let free = (fileSystem[.systemFreeSize] as? NSNumber)?.int64Value else {
            throw BackupError.restoreFailed("可用空间不足，无法恢复备份")
        }
        try restoreBudget.checkSpace(for: bytes, availableBytes: free)
    }

    private static func copyRegularFile(at source: URL, to destination: URL, bytes: Int64) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw BackupError.restoreFailed("无法创建恢复文件")
        }
        let output = try FileHandle(forWritingTo: destination)
        defer { try? output.close() }
        var remaining = bytes
        while let block = try input.read(upToCount: 256 * 1024), !block.isEmpty {
            try Task.checkCancellation()
            guard Int64(block.count) <= remaining else { throw BackupError.restoreFailed("备份文件大小发生变化") }
            try output.write(contentsOf: block)
            remaining -= Int64(block.count)
        }
        guard remaining == 0 else { throw BackupError.restoreFailed("备份文件读取不完整") }
    }

    private func validateArchive(_ archive: Archive, size: Int64) throws {
        // v1 使用无压缩归档，提取的总字节数不能超过文件本身。
        guard size <= restoreBudget.maximumBytes else { throw BackupError.backupTooLarge }
        var remaining = UInt64(size)
        var entries = Set<String>()
        for entry in archive {
            try Task.checkCancellation()
            guard entries.count < restoreBudget.maximumEntries else { throw BackupError.tooManyArchiveEntries }
            let names = entry.path.split(separator: "/", omittingEmptySubsequences: false)
            guard names.first == Substring(Self.archiveRoot), entries.insert(entry.path).inserted,
                  names.dropLast().allSatisfy({ !$0.isEmpty }),
                  names.allSatisfy({ $0 != "." && $0 != ".." }),
                  !entry.path.contains("\0"), entry.type != .symlink, !entry.isCompressed,
                  entry.uncompressedSize <= remaining else {
                throw BackupError.restoreFailed("无效的书库归档")
            }
            remaining -= entry.uncompressedSize
        }
    }

    private func extract(_ archive: Archive, size: Int64, into directory: URL) throws {
        try validateArchive(archive, size: size)
        for entry in archive {
            try Task.checkCancellation()
            let output = directory.appendingPathComponent(entry.path)
            guard try archive.extract(entry, to: output) == entry.checksum else {
                throw BackupError.restoreFailed("备份文件校验失败")
            }
        }
    }

    private static func validateSQLiteHeader(at store: URL) throws {
        // 空文件会被 Core Data 初始化为新库，须先验证文件头。
        let handle = try FileHandle(forReadingFrom: store)
        defer { try? handle.close() }
        guard try handle.read(upToCount: 16) == Data("SQLite format 3\0".utf8) else {
            throw BackupError.restoreFailed("文件不完整，或不是书库备份")
        }
    }

    private static func validate(store: URL) throws {
        try validateSQLiteHeader(at: store)
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(store.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            throw BackupError.restoreFailed("无法读取备份数据库")
        }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, "PRAGMA quick_check", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW,
              let row = sqlite3_column_text(statement, 0), String(cString: row) == "ok",
              sqlite3_step(statement) == SQLITE_DONE else {
            throw BackupError.restoreFailed("备份数据库完整性校验失败")
        }
        let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(type: .sqlite, at: store)
        guard let entities = metadata[NSStoreModelVersionHashesKey] as? [String: Data],
              entities["Book"] != nil else {
            throw BackupError.restoreFailed("数据库不属于私人图书馆")
        }
        let restored = try StorageManager.openDiskContainer(at: store, cloud: .none)
        _ = try ModelContext(restored).fetchCount(FetchDescriptor<Book>())
    }

    /// 获取本地备份列表
    func listLocalBackups() -> [BackupInfo] {
        let backupDir = backupDirectory
        let fm = FileManager.default

        guard let contents = try? fm.contentsOfDirectory(
            at: backupDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var backups: [BackupInfo] = []
        for url in contents where url.pathExtension == "plbackup" {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            let fileSize = attrs?[.size] as? Int64 ?? 0
            let date = attrs?[.modificationDate] as? Date ?? Date()
            backups.append(BackupInfo(url: url, date: date, fileSize: fileSize))
        }

        return backups.sorted { $0.date > $1.date }
    }

    /// 删除本地备份
    func deleteBackup(_ backup: BackupInfo) throws {
        try FileManager.default.removeItem(at: backup.url)

        // 也删除关联的 WAL 文件
        try? FileManager.default.removeItem(at: Self.walSidecarURL(for: backup.url))
    }
}
