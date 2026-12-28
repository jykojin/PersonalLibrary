import Foundation
import SwiftData

/// 从用户选择的书单回填空缺的 AI 简介。
///
/// 只写 `bookIntroduction` 为空的书，**绝不新增书籍**，所以重复执行安全。
enum BookIntroductionSeeder {

    /// seed 里的一条记录：`intro` 必有，四个匹配键都可能缺失。
    struct SeedEntry: Sendable {
        let title: String?
        let author: String?
        let isbn: String?
        let wereadId: String?
        let intro: String
    }

    struct Result {
        /// 实际写入介绍的书本数
        let updated: Int
        /// 在库里找不到对应书籍的 seed 条数
        let unmatched: Int
    }

    /// 按 微信读书ID → ISBN → 书名+作者 的顺序匹配已有书籍，把 `intro` 写进 `bookIntroduction`。
    ///
    /// - 仅对确认同版本的重复记录一起回填；冲突和歧义计入未匹配。
    /// - 只写 `bookIntroduction` 为空的书，不会盖掉后来手改的内容
    /// - 不调用 `save()`，由调用方决定何时落盘
    @discardableResult
    static func backfill(_ entries: [SeedEntry], into context: ModelContext) -> Result {
        guard let books = try? context.fetch(FetchDescriptor<Book>()) else {
            return Result(updated: 0, unmatched: entries.count)
        }

        // 一次 fetch 建三张索引，避免逐条查询
        var byWereadId: [String: [Book]] = [:]
        var byISBN: [String: [Book]] = [:]
        var byTitleAuthor: [TitleAuthor: [Book]] = [:]
        for book in books {
            if let key = normalized(book.wereadBookId) {
                byWereadId[key, default: []].append(book)
            }
            if let key = isbnKey(book.isbn) {
                byISBN[key, default: []].append(book)
            }
            if let key = titleAuthorKey(title: book.title, author: book.author) {
                byTitleAuthor[key, default: []].append(book)
            }
        }

        var updated = 0
        var unmatched = 0

        for entry in entries {
            let isbn = isbnKey(entry.isbn)
            let remoteID = normalized(entry.wereadId)
            let candidates: [Book]
            if let remoteID, let books = byWereadId[remoteID] {
                candidates = books
            } else if let isbn, let books = byISBN[isbn] {
                candidates = books
            } else if let key = titleAuthorKey(title: entry.title, author: entry.author) {
                candidates = byTitleAuthor[key] ?? []
            } else {
                candidates = []
            }

            let matched = candidates.filter { book in
                if let isbn, let stored = isbnKey(book.isbn), isbn != stored { return false }
                if let remoteID, let stored = normalized(book.wereadBookId), remoteID != stored { return false }
                return true
            }
            guard !matched.isEmpty, representsOneEdition(matched) else {
                unmatched += 1
                continue
            }

            for book in matched where (book.bookIntroduction ?? "").isEmpty {
                book.bookIntroduction = entry.intro
                updated += 1
            }
        }

        return Result(updated: updated, unmatched: unmatched)
    }

    private static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func isbnKey(_ value: String?) -> String? {
        BookIdentityMatcher.canonicalISBN(value) ?? normalized(value)
    }

    private static func representsOneEdition(_ books: [Book]) -> Bool {
        guard books.count > 1 else { return true }
        let isbns = books.compactMap { isbnKey($0.isbn) }
        let remoteIDs = books.compactMap { normalized($0.wereadBookId) }
        guard Set(isbns).count <= 1, Set(remoteIDs).count <= 1 else { return false }
        return isbns.count == books.count || remoteIDs.count == books.count
    }

    private struct TitleAuthor: Hashable {
        let title: String
        let author: String
    }

    private static func titleAuthorKey(title: String?, author: String?) -> TitleAuthor? {
        guard let title = normalized(title) else { return nil }
        return TitleAuthor(title: title, author: normalized(author) ?? "")
    }
}
