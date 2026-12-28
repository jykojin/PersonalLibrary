import Foundation
import SwiftData

/// 标签维护工具 — 合并同名重复标签。
enum TagMaintenance {

    static func apply(_ names: [String], to bookIDs: [PersistentIdentifier], in container: ModelContainer) throws {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let normalized = Set(names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }).subtracting([""])
        guard !normalized.isEmpty, !bookIDs.isEmpty else { return }
        let tags = try normalized.sorted().map { try BookService.findOrCreateTag(name: $0, modelContext: context) }
        for id in bookIDs {
            var request = FetchDescriptor<Book>(predicate: #Predicate { $0.persistentModelID == id })
            request.fetchLimit = 1
            guard let book = try context.fetch(request).first else { continue }
            let existing = book.tags ?? []
            let existingNames = Set(existing.map(\.name))
            let added = tags.filter { !existingNames.contains($0.name) }
            if !added.isEmpty { book.tags = existing + added }
        }
        if context.hasChanges { try context.save() }
    }

    static func rename(_ oldName: String, to name: String, in context: ModelContext) throws -> Int {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw RenameError.empty }
        let matches = try context.fetch(FetchDescriptor<Tag>(predicate: #Predicate { $0.name == oldName }))
        guard matches.count == 1, let tag = matches.first else { throw RenameError.unavailable }
        let count = tag.books?.count ?? 0
        if name == oldName { return count }
        let existing = try context.fetchCount(FetchDescriptor<Tag>(predicate: #Predicate { $0.name == name }))
        guard existing == 0 else { throw RenameError.duplicate }
        tag.name = name
        try context.save()
        return count
    }

    private enum RenameError: LocalizedError {
        case empty, unavailable, duplicate

        var errorDescription: String? {
            switch self {
            case .empty: "请输入标签名称。"
            case .unavailable: "找不到唯一的原标签，请重新选择。"
            case .duplicate: "已存在同名标签，请使用其他名称。"
            }
        }
    }

    /// 合并同名（trim 后）重复标签。
    /// 每组保留 `createdDate` 最早者作为 canonical，规范化其名称为 trim 后的形式，
    /// 把重复标签上的书籍重新指向 canonical（去重避免同一本书重复引用），删除多余标签。
    /// - Returns: 被删除（合并掉）的标签数量。
    @discardableResult
    static func mergeDuplicateTags(in context: ModelContext, saveChanges: Bool = true) throws -> Int {
        let allTags = try context.fetch(FetchDescriptor<Tag>())

        // 按 trim 后名字分组
        var groups: [String: [Tag]] = [:]
        for tag in allTags {
            let key = tag.name.trimmingCharacters(in: .whitespaces)
            groups[key, default: []].append(tag)
        }

        var removed = 0
        var changed = false
        for (trimmedName, tags) in groups {
            // 组内按创建时间升序，最早的作为 canonical
            let sorted = tags.sorted { $0.createdDate < $1.createdDate }
            guard let canonical = sorted.first else { continue }

            // 规范化 canonical 名称（去掉可能的尾随/前导空格）
            if canonical.name != trimmedName {
                canonical.name = trimmedName
                changed = true
            }

            // 组内只有一个就无需合并
            guard sorted.count > 1 else { continue }

            for dup in sorted.dropFirst() {
                for book in dup.books ?? [] {
                    var bookTags = book.tags ?? []
                    bookTags.removeAll { $0.persistentModelID == dup.persistentModelID }
                    if !bookTags.contains(where: { $0.persistentModelID == canonical.persistentModelID }) {
                        bookTags.append(canonical)
                    }
                    book.tags = bookTags
                }
                context.delete(dup)
                removed += 1
                changed = true
            }
        }

        if changed && saveChanges {
            try context.save()
        }
        return removed
    }
}

enum BibliographicNameField {
    case author, publisher

    func rename(_ old: String, to name: String, in context: ModelContext) throws -> Int {
        let books = try context.fetch(FetchDescriptor<Book>())
        var count = 0
        for book in books {
            let names = Book.bibliographicNames(in: self == .author ? book.author : book.publisher)
            guard names.contains(old) else { continue }
            let changed = names.map { $0 == old ? name : $0 }.joined(separator: ", ")
            switch self {
            case .author: book.author = changed
            case .publisher: book.publisher = changed
            }
            count += 1
        }
        if context.hasChanges { try context.save() }
        return count
    }
}
