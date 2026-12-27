import Foundation
import SwiftData
import Testing
import UIKit
@testable import PersonalLibrary

@MainActor
@Suite("恢复书库的启动迁移")
struct LibraryMigrationTests {
    @Test("同一设备先后打开两座独立旧库时，两者都修复缺失的微信书架")
    func eachLibraryReceivesItsOwnRepairs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        for version in ["原库", "恢复的旧库"] {
            let url = root.appendingPathComponent(version).appendingPathComponent("PersonalLibrary.store")
            // 旧版实体列表还没有迁移完成记录，验证磁盘库可轻量升级。
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let oldSchema = Schema([Book.self, ReadingRecord.self, Bookshelf.self, PersonalLibrary.Tag.self,
                                    ImportRecord.self, SyncHistoryRecord.self])
            try autoreleasepool {
                let config = ModelConfiguration("PersonalLibrary", schema: oldSchema, url: url, cloudKitDatabase: .none)
                let old = try ModelContainer(for: oldSchema, configurations: [config])
                let book = Book(title: "合成书", author: "作者")
                book.wereadBookId = "synthetic-book"
                old.mainContext.insert(book)
                try old.mainContext.save()
            }

            let container = try StorageManager.openDiskContainer(at: url, cloud: .none)
            try StartupLibraryMigrations(modelContainer: container).run()
            let repaired = try ModelContext(container).fetch(FetchDescriptor<Book>()).first
            #expect(repaired?.bookshelf?.name == "微信读书", "本库应独立获得书架修复：\(version)")
        }
    }
    @Test("封面迁移取消或只读存储写入失败后，重新打开可写书库会完成修复")
    func interruptedCoverRepairCanRetry() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("PersonalLibrary.store")
        let library = try StorageManager.openDiskContainer(at: url, cloud: .none)
        let book = Book(title: "合成占位封面", author: "作者")
        book.wereadBookId = "synthetic-retry"
        book.coverImageData = Data(repeating: 1, count: 38)
        library.mainContext.insert(book)
        try library.mainContext.save()

        let cancelled = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await StorageManager.shared.migrateOversizedCoversIfNeeded(library)
        }.result
        #expect(throws: CancellationError.self) { try cancelled.get() }

        let config = ModelConfiguration("PersonalLibrary", schema: library.schema, url: url,
                                        allowsSave: false, cloudKitDatabase: .none)
        let readOnly = try ModelContainer(for: library.schema, configurations: [config])
        await #expect(throws: (any Error).self) {
            try await StorageManager.shared.migrateOversizedCoversIfNeeded(readOnly)
        }
        #expect(throws: (any Error).self) { try StartupLibraryMigrations(modelContainer: readOnly).run() }
        try StartupLibraryMigrations(modelContainer: library).run()
        try await StorageManager.shared.migrateOversizedCoversIfNeeded(library)
        let cleaned = try #require(ModelContext(library).fetch(FetchDescriptor<Book>()).first)
        #expect(cleaned.coverImageData == nil)
        #expect(cleaned.bookshelf?.name == "微信读书")
    }

    @Test("离线保存的微型 PNG 在启动修复后仍可显示，原始内容保留")
    func tinyValidCoverSurvivesMigration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try StorageManager.openDiskContainer(at: root.appendingPathComponent("PersonalLibrary.store"), cloud: .none)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let cover = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 3), format: format).pngData { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 3))
        }
        try #require(cover.count < 1024)
        let book = Book(title: "离线微型封面", author: "合成作者")
        book.coverImageData = cover
        library.mainContext.insert(book)
        try library.mainContext.save()
        #expect(book.hasCoverData)

        try await StorageManager.shared.migrateOversizedCoversIfNeeded(library)
        let saved = try #require(ModelContext(library).fetch(FetchDescriptor<Book>()).first)
        #expect(saved.coverImageData == cover)
        #expect(saved.hasCoverData)
    }

}
