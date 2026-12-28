import Foundation
import SwiftData
import Testing
@testable import PersonalLibrary

@MainActor
@Suite("单文件书库备份与恢复")
struct LibraryBackupTests {
    @Test("超过 8 GiB 的书库只要有足够的磁盘空间就能通过恢复预算校验")
    func largeRestoreUsesActualAvailableSpace() throws {
        let budget = BackupService.RestoreBudget()
        let bytes: Int64 = 12 * 1024 * 1024 * 1024
        let required = bytes + budget.reserveBytes
        try budget.checkSpace(for: bytes, availableBytes: required)
        #expect(throws: BackupError.self) { try budget.checkSpace(for: bytes, availableBytes: required - 1) }
    }

    @Test("超过恢复容量的备份不会出现在可分享列表", arguments: [true, false])
    func backupIsRestorableBeforeSharing(limitEntries: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try Library(in: root, name: "source")
        let store = try original.open()
        store.mainContext.insert(Book(title: "可恢复性样本", author: "样本"))
        try store.mainContext.save()
        var budget = BackupService.RestoreBudget()
        if limitEntries { budget.maximumEntries = 1 }
        else { budget.maximumBytes = 512 }
        let limited = BackupService(databaseURL: original.url, backupDirectory: root, restoreBudget: budget)
        await #expect(throws: BackupError.self) { _ = try await limited.createBackup() }
        #expect(limited.listLocalBackups().isEmpty)
    }

    @Test("恢复前核对归档项数和可用空间，拒绝后原书库仍可打开", arguments: [true, false])
    func restoreStaysWithinDiskBudget(entryBudget: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try Library(in: root, name: "original")
        let store = try original.open()
        store.mainContext.insert(Book(title: "保留此书", author: "样本"))
        try store.mainContext.save()
        let archive = try await original.service.createBackup()
        var budget = BackupService.RestoreBudget()
        if entryBudget { budget.maximumEntries = 1 }
        else { budget.reserveBytes = .max }
        let limited = BackupService(databaseURL: original.url, backupDirectory: root, restoreBudget: budget)
        await #expect(throws: BackupError.self) { try await limited.restoreBackup(from: archive.url) }
        let reopened = try limited.openForLaunch(Library.openStore)
        #expect(reopened.configurations.first?.url == original.url)
        #expect(try reopened.mainContext.fetch(FetchDescriptor<Book>()).map(\.title) == ["保留此书"])
    }
    private struct Library {
        let service: BackupService
        let url: URL

        init(in root: URL, name: String) throws {
            let directory = root.appendingPathComponent(name)
            let backups = directory.appendingPathComponent("Backups")
            try FileManager.default.createDirectory(at: backups, withIntermediateDirectories: true)
            url = directory.appendingPathComponent("PersonalLibrary.store")
            service = BackupService(databaseURL: url, backupDirectory: backups)
        }

        func open() throws -> ModelContainer {
            try service.openForLaunch(Self.openStore)
        }

        static func openStore(at url: URL) throws -> ModelContainer {
            try StorageManager.openDiskContainer(at: url, cloud: .none)
        }
    }

    @Test("只有正常打开且未等待恢复的活动书库可以启动自动同步")
    func syncRunsOnlyForActivePersistentLibrary() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let library = try Library(in: root, name: "Library")
        let container = try library.open()
        container.mainContext.insert(Book(title: "原书库", author: "合成作者"))
        try container.mainContext.save()
        var starts = 0
        func activate(_ startupError: Error?, due: Bool = true, in current: ModelContainer? = nil) async {
            await PersonalLibraryApp.runAutoSyncIfNeeded(in: current ?? container, startupError: startupError, backups: library.service,
                                                         isDue: { due }) { starts += 1 }
        }
        let fallback = StorageManager.makeContainerOrFallback { throw CocoaError(.fileReadNoPermission) }
        await activate(fallback.startupError)
        #expect(starts == 0)
        await activate(nil, due: false)
        #expect(starts == 0)
        await activate(nil)
        #expect(starts == 1)
        let backup = try await library.service.createBackup()
        try await library.service.restoreBackup(from: backup.url)
        await activate(nil)
        #expect(starts == 1)
        let restored = try library.open()
        await activate(nil)
        #expect(starts == 1)
        await activate(nil, in: restored)
        #expect(starts == 2)
    }

    @Test("发布恢复后取消进行中的自动同步，完成时只更新原活动库")
    func pendingRestoreCancelsOnlyAutomaticRun() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let library = try Library(in: root, name: "Library")
        let container = try library.open()
        let backup = try await library.service.createBackup()
        let (entered, didEnter) = AsyncStream<Void>.makeStream()
        let (paused, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        var sawCancellation = false
        var recorded = 0
        let running = Task {
            defer { didEnter.finish() }
            await PersonalLibraryApp.runAutoSyncIfNeeded(in: container, startupError: nil, backups: library.service,
                                                         isDue: { true }) {
                didEnter.yield()
                for await _ in paused { break }
                sawCancellation = Task.isCancelled
                library.service.withActiveLibrary(container) { recorded += 1 }
            }
        }
        for await _ in entered { break }
        try await library.service.restoreBackup(from: backup.url)
        resume.finish()
        await running.value
        #expect(sawCancellation)
        #expect(recorded == 0)
        let restored = try library.open()
        library.service.withActiveLibrary(container) { recorded += 1 }
        #expect(recorded == 0)
        library.service.withActiveLibrary(restored) { recorded += 1 }
        #expect(recorded == 1)
    }

    @Test("活动库成功打开后仅回收中断恢复留下的代次")
    func collectInterruptedRestoreAfterSuccessfulOpen() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let library = try Library(in: root, name: "Library")
        let live = try library.open()
        live.mainContext.insert(Book(title: "需要保留的书库", author: "合成作者"))
        try live.mainContext.save()
        let backup = try await library.service.createBackup()
        try await library.service.restoreBackup(from: backup.url)
        let generations = library.url.deletingLastPathComponent().appendingPathComponent("RestoredLibraries")
        let previous = try #require(fm.contentsOfDirectory(at: generations, includingPropertiesForKeys: nil).first)
        try await library.service.restoreBackup(from: backup.url)
        let pending = try #require(fm.contentsOfDirectory(at: generations, includingPropertiesForKeys: nil)
            .first { $0 != previous })
        let abandoned = generations.appendingPathComponent(UUID().uuidString)
        try fm.copyItem(at: pending, to: abandoned)
        // 旧版中断的恢复目录只有 Library-v1，尚无新版本的所有权标记。
        for file in try fm.contentsOfDirectory(at: abandoned, includingPropertiesForKeys: nil)
        where file.lastPathComponent != "Library-v1" {
            try fm.removeItem(at: file)
        }
        let unrelated = generations.appendingPathComponent(UUID().uuidString)
        let notes = unrelated.appendingPathComponent("Library-v1").appendingPathComponent("自留的笔记.txt")
        try fm.createDirectory(at: notes.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("个人文件".utf8).write(to: notes)

        #expect(throws: (any Error).self) {
            try library.service.openForLaunch { _ in throw CocoaError(.fileReadNoPermission) }
        }
        #expect(fm.fileExists(atPath: pending.path))
        #expect(fm.fileExists(atPath: previous.path))
        #expect(fm.fileExists(atPath: abandoned.path))
        let active = try library.open()
        #expect(try active.mainContext.fetch(FetchDescriptor<Book>()).map(\.title) == ["需要保留的书库"])
        #expect(!fm.fileExists(atPath: abandoned.path))
        #expect(!fm.fileExists(atPath: previous.path))
        #expect(fm.fileExists(atPath: notes.path))
        #expect(fm.fileExists(atPath: pending.path))
        #expect(fm.fileExists(atPath: library.url.path))
        #expect(fm.fileExists(atPath: backup.url.path))
        try fm.copyItem(at: pending, to: abandoned)
        _ = try library.open()
        #expect(!fm.fileExists(atPath: abandoned.path))
        #expect(fm.fileExists(atPath: pending.path))
    }

    @Test("只传输分享面板的单个文件，在新库中读到最近提交和外置封面")
    func sharedFileRestoresRecentCommitAndCover() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try Library(in: root, name: "Source")
        let container = try source.open()
        let cover = Data((0..<(2 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0) })
        let book = Book(title: "模拟书库：夜间列车", author: "合成作者")
        book.coverImageData = cover
        container.mainContext.insert(book)
        try container.mainContext.save()
        book.currentPage = 73
        try container.mainContext.save()

        let backup = try await source.service.createBackup()
        let received = root.appendingPathComponent("received.plbackup")
        try FileManager.default.copyItem(at: backup.url, to: received)
        let target = try Library(in: root, name: "Target")
        try await target.service.restoreBackup(from: received)
        let restoredContainer = try target.open()
        let restored = try #require(restoredContainer.mainContext.fetch(FetchDescriptor<Book>()).first)
        #expect(restored.title == "模拟书库：夜间列车")
        #expect(restored.currentPage == 73)
        #expect(restored.coverImageData == cover)
    }
    @Test("恢复未传完的文件会报告失败，重新打开可继续读取原库")
    func interruptedTransferPreservesLibrary() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try Library(in: root, name: "Current")
        do {
            let current = try library.open()
            current.mainContext.insert(Book(title: "原库中的合成书", author: "合成作者"))
            try current.mainContext.save()
        }
        let incomplete = root.appendingPathComponent("incomplete.plbackup")
        try Data().write(to: incomplete)

        await #expect(throws: (any Error).self) { try await library.service.restoreBackup(from: incomplete) }
        let reopened = try library.open()
        #expect(try reopened.mainContext.fetch(FetchDescriptor<Book>()).map(\.title) == ["原库中的合成书"])
    }

    @Test("旧版 SQLite 加 WAL 可恢复，启动打不开待恢复库时原库仍可用")
    func legacyBackupCanBeRetriedAfterActivationFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let oldDevice = try Library(in: root, name: "OldDevice")
        let writer = try oldDevice.open()
        writer.mainContext.insert(Book(title: "旧版最近提交", author: "合成作者"))
        try writer.mainContext.save()
        let legacy = root.appendingPathComponent("legacy.plbackup")
        try FileManager.default.copyItem(at: oldDevice.url, to: legacy)
        try FileManager.default.copyItem(at: BackupService.walSidecarURL(for: oldDevice.url),
                                         to: BackupService.walSidecarURL(for: legacy))
        let library = try Library(in: root, name: "CurrentDevice")
        let original = try library.open()
        original.mainContext.insert(Book(title: "保留原书库", author: "合成作者"))
        try original.mainContext.save()
        try await library.service.restoreBackup(from: legacy)

        // Inject a filesystem open error after staging, as can occur on the next launch.
        let fallback = try library.service.openForLaunch { url in
            guard url == library.url else { throw CocoaError(.fileReadNoPermission) }
            return try Library.openStore(at: url)
        }
        #expect(try fallback.mainContext.fetch(FetchDescriptor<Book>()).map(\.title) == ["保留原书库"])

        try await library.service.restoreBackup(from: legacy)
        let restored = try library.open()
        #expect(try restored.mainContext.fetch(FetchDescriptor<Book>()).map(\.title) == ["旧版最近提交"])
    }

}
