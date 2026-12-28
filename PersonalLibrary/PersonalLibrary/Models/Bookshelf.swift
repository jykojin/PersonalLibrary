import Foundation
import SwiftData

/// 书架模型 — 用于分类管理书籍
@Model
final class Bookshelf {
    var name: String = ""
    var icon: String = "books.vertical"  // SF Symbol name
    var createdDate: Date = Date()
    var sortOrder: Int = 0

    @Relationship(deleteRule: .nullify, inverse: \Book.bookshelf)
    var books: [Book]? = []

    init(name: String, icon: String = "books.vertical", sortOrder: Int = 0) {
        self.name = name
        self.icon = icon
        self.sortOrder = sortOrder
        self.createdDate = Date()
    }
}

extension Bookshelf {
    var activeBooks: [Book] { (books ?? []).filter { !$0.isArchived } }

    static func remove(_ id: PersistentIdentifier, includingBooks: Bool, in container: ModelContainer) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        var request = FetchDescriptor<Bookshelf>(predicate: #Predicate { $0.persistentModelID == id })
        request.fetchLimit = 1
        guard let shelf = try context.fetch(request).first else { return }
        if includingBooks {
            for book in shelf.books ?? [] { context.delete(book) }
        }
        // The shelf relationship nullifies all surviving books, including archived records.
        context.delete(shelf)
        try context.save()
    }
}

enum LibraryShelfScope: Hashable {
    case collection, weRead, shelf(PersistentIdentifier)

    static func isWeReadMember(_ book: Book) -> Bool {
        !book.isArchived && book.wereadBookId != nil
    }

    func members(in books: [Book], shelves: [Bookshelf]) -> [Book] {
        switch self {
        case .collection: return books.filter { !$0.isArchived }
        case .weRead: return books.filter(Self.isWeReadMember)
        case .shelf(let id):
            return shelves.first { $0.persistentModelID == id }?.activeBooks.sorted { $0.addedDate > $1.addedDate } ?? []
        }
    }
}
