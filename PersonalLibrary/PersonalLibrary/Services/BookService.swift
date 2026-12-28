import Foundation
import SwiftData

/// 书籍服务 — 提供数据操作的业务逻辑
/// 当前版本使用 SwiftData 本地存储，未来可扩展为网络 API
@Observable
class BookService {
    private var modelContext: ModelContext

    init(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    static func localAuthorDescription(for name: String, excluding bookID: PersistentIdentifier? = nil,
                                       in context: ModelContext) -> String? {
        guard BookIdentityMatcher.isKnownAuthor(name) else { return nil }
        let request = FetchDescriptor<Book>(predicate: #Predicate { $0.author == name && $0.authorDescription != nil })
        return (try? context.fetch(request))?
            .filter { $0.persistentModelID != bookID }
            .compactMap(\.authorDescription)
            .filter { !Book.descriptionNeedsRefresh($0) }
            .max { $0.count < $1.count }
    }

    /// 通过 ISBN 搜索书籍信息
    /// 已通过 ISBNLookupService 在 AddBookView 中实现
    func lookupISBN(_ isbn: String) async throws -> Book? {
        return nil
    }

    /// 当月零点（1 号 00:00）。日历计算理论上不会失败，但避免强解包导致崩溃。
    static func startOfCurrentMonth(now: Date = Date(), calendar: Calendar = .current) -> Date? {
        calendar.date(from: calendar.dateComponents([.year, .month], from: now))
    }

    /// 获取本月阅读统计
    func monthlyStats() -> (pagesRead: Int, minutesRead: Int, booksFinished: Int) {
        guard let startOfMonth = Self.startOfCurrentMonth() else { return (0, 0, 0) }

        let descriptor = FetchDescriptor<ReadingRecord>(
            predicate: #Predicate<ReadingRecord> { record in
                record.date >= startOfMonth
            }
        )

        let records = (try? modelContext.fetch(descriptor)) ?? []
        let pages = records.reduce(0) { $0 + $1.pagesRead }
        let minutes = records.reduce(0) { $0 + $1.durationMinutes }

        // 使用内存过滤避免 SwiftData Predicate 中 enum 比较问题
        // (iOS 17.1+ 中 #Predicate 对 RawRepresentable enum 的比较可能编译失败或运行时崩溃)
        let allBooksDescriptor = FetchDescriptor<Book>()
        let allBooks = (try? modelContext.fetch(allBooksDescriptor)) ?? []
        let booksFinished = allBooks.filter { book in
            guard book.status == .finished, let finished = book.finishedDate else { return false }
            return finished >= startOfMonth
        }.count

        return (pages, minutes, booksFinished)
    }

    // MARK: - Shared Data Helpers

    /// 查找或创建标签（供 WeReadService / WeReadSyncService 等共用）
    /// 按 trim 后的名字查找/创建，避免「签名」与「签名 」被当作两个标签。
    static func findOrCreateTag(name: String, modelContext: ModelContext) throws -> Tag {
        let tagName = name.trimmingCharacters(in: .whitespaces)
        var descriptor = FetchDescriptor<Tag>(
            predicate: #Predicate { $0.name == tagName }
        )
        descriptor.fetchLimit = 1

        if let existing = try modelContext.fetch(descriptor).first {
            return existing
        }
        let tag = Tag(name: tagName)
        modelContext.insert(tag)
        return tag
    }

    /// 查找或创建书架（供 WeReadService / WeReadSyncService 等共用）
    static func findOrCreateBookshelf(name: String, icon: String, modelContext: ModelContext) throws -> Bookshelf {
        let shelfName = name
        var descriptor = FetchDescriptor<Bookshelf>(
            predicate: #Predicate { $0.name == shelfName }
        )
        descriptor.fetchLimit = 1

        if let existing = try modelContext.fetch(descriptor).first {
            return existing
        }
        let shelf = Bookshelf(name: name, icon: icon)
        modelContext.insert(shelf)
        return shelf
    }

    /// WeRead 封面图片最大允许 10MB（防超大响应耗尽内存）
    private static let maxCoverSize = 10 * 1024 * 1024

    /// 下载封面时把 DNS 校验结果用于实际连接，每一跳都受响应大小限制。
    static func downloadImage(
        from urlString: String,
        maximumResponseBytes: Int = maxCoverSize,
        hostResolver: any AIHostAddressResolving = SystemAIHostResolver(),
        transport: any AIPinnedHTTPTransport = NetworkPinnedHTTPTransport()
    ) async -> Data? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        let client = SecureAIHTTPDataClient(maximumResponseBytes: maximumResponseBytes, purpose: .publicCover,
                                            hostResolver: hostResolver, transport: transport)
        do {
            let (data, response) = try await client.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else { return nil }
            return CoverImageProcessor.catalogThumbnail(from: data)
        } catch {
            return nil
        }
    }
}

// MARK: - ISBN 去重检查

/// ISBN 重复检查工具
enum ISBNDuplicateChecker {

    /// 清理 ISBN（去除连字符和空格，只保留数字和 X）
    static func cleanISBN(_ isbn: String) -> String {
        isbn.replacingOccurrences(of: "[^0-9Xx]", with: "", options: .regularExpression).uppercased()
    }

    /// 查找本地是否已有相同 ISBN 的书籍
    /// - Parameter bookType: 限定载体。同一 ISBN 的纸质书与电子书是两本不同的书
    ///   （常见于"实体书 + 微信读书电子版都收"），传入类型可避免电子书拦住纸质书的添加。
    ///   传 nil 表示不限载体（保持旧行为）。
    /// - Returns: 已有的书籍，如果没找到返回 nil
    @MainActor
    static func findExisting(isbn: String, bookType: BookType? = nil, in context: ModelContext) -> Book? {
        matchingBooks(isbn: isbn, in: context) { book in
            guard let bookType else { return true }
            return book.bookType == bookType
        }.first
    }

    /// 查找同 ISBN 但载体不同的版本（用于"你已有电子书版"这类温和提示）。
    @MainActor
    static func findOtherEditions(isbn: String, excluding bookType: BookType, in context: ModelContext) -> [Book] {
        matchingBooks(isbn: isbn, in: context) { $0.bookType != bookType }
    }

    /// 取出所有 ISBN 匹配的书（已做连字符等格式归一化）。
    ///
    /// ⚠️ 绝不能用「捞一批到内存再过滤」的写法：曾用 `fetchLimit = 500` 全表捞取，
    /// 而真实库有 2742 本带 ISBN 的书 → 位次靠后的 ~82% 扫码时查不到重复，
    /// 导致已存在的书被重复添加（真实案例：《我已经没有烦恼了》排在最末）。
    /// 匹配必须下推到数据库 predicate，不受任何条数上限影响。
    @MainActor
    private static func matchingBooks(isbn: String, in context: ModelContext, matchesType: (Book) -> Bool) -> [Book] {
        let cleaned = cleanISBN(isbn)
        guard !cleaned.isEmpty else { return [] }

        // 库里 ISBN 的写法可能带连字符/空格，扫出来的是纯数字（或反之）。
        // 用「纯数字」和「原始输入」两种形式各查一次，覆盖绝大多数情况。
        var seen = Set<PersistentIdentifier>()
        var result: [Book] = []
        for candidate in Set([cleaned, isbn]) {
            let descriptor = FetchDescriptor<Book>(
                predicate: #Predicate { $0.isbn == candidate }
            )
            for book in (try? context.fetch(descriptor)) ?? [] where matchesType(book) && seen.insert(book.persistentModelID).inserted {
                result.append(book)
            }
        }

        // 仍没命中时，才做一次归一化兜底（处理库里存了连字符、而查询值是纯数字这类差异）。
        // 不设条数上限——正确性优先于这条冷路径的开销。
        if result.isEmpty {
            let identity = BookIdentityMatcher.canonicalISBN(cleaned) ?? cleaned
            let all = (try? context.fetch(FetchDescriptor<Book>(predicate: #Predicate { $0.isbn != nil }))) ?? []
            result = all.filter { book in
                guard matchesType(book), let bookISBN = book.isbn else { return false }
                return (BookIdentityMatcher.canonicalISBN(bookISBN) ?? cleanISBN(bookISBN)) == identity
            }
        }

        return result
    }
}
