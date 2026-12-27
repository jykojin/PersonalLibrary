import Foundation
import SwiftData

/// 完成记录与业务数据一起备份、恢复，并在同一库中提交。
@Model
final class AppliedLibraryMigration {
    var name: String = ""

    init(_ name: String) { self.name = name }

    static func contains(_ name: String, in context: ModelContext) throws -> Bool {
        var descriptor = FetchDescriptor<AppliedLibraryMigration>(predicate: #Predicate { $0.name == name })
        descriptor.fetchLimit = 1
        return try !context.fetch(descriptor).isEmpty
    }
}

@MainActor
struct StartupLibraryMigrations {
    let modelContainer: ModelContainer

    func run() throws {
        let migration = "library-metadata-v1"
        let context = ModelContext(modelContainer)
        context.autosaveEnabled = false
        guard try !AppliedLibraryMigration.contains(migration, in: context) else { return }
        let books = try context.fetch(FetchDescriptor<Book>())
        _ = PublicationDateMigration.repair(books)

        let missingShelf = books.filter { $0.wereadBookId != nil && $0.bookshelf == nil }
        if !missingShelf.isEmpty {
            let shelf = try BookService.findOrCreateBookshelf(name: "微信读书", icon: "iphone", modelContext: context)
            let tag = try BookService.findOrCreateTag(name: "微信读书", modelContext: context)
            for book in missingShelf {
                book.bookshelf = shelf
                if book.tags?.contains(where: { $0.name == tag.name }) != true {
                    book.tags = (book.tags ?? []) + [tag]
                }
            }
        }

        for book in books {
            // 旧 rawValue「导入」解码为 .imported，切换后写回当前编码。
            if book.addSource == .imported {
                book.addSource = .manual
                book.addSource = .imported
            }
            if book.lastEnrichmentDate != nil && book.hasCollapsedIntro {
                book.lastEnrichmentDate = nil
            }
        }
        _ = try TagMaintenance.mergeDuplicateTags(in: context, saveChanges: false)
        context.insert(AppliedLibraryMigration(migration))
        try context.save()
    }
}
