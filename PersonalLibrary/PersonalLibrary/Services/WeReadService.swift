import Foundation
import SwiftData

// MARK: - WeRead API 数据模型

/// 微信读书书架同步响应
struct WeReadShelfResponse: Codable {
    let books: [WeReadShelfBook]?
    let bookProgress: [WeReadBookProgress]?
    let synckey: Int?
    let removed: [String]?
}

/// 书架中的书籍
struct WeReadShelfBook: Codable {
    let bookId: String
    let title: String?
    let author: String?
    let cover: String?
    let translator: String?
    let category: String?
    let publisher: String?
    let publishTime: String?
    let intro: String?
    let isbn: String?
    let price: Double?
    let finished: Int?  // 1 = 已读完（不可靠，需配合 progress 判断）
    let format: String?  // epub, txt, pdf
    let type: Int?  // 0=电子书, 2=有声书(推测)
    let readUpdateTime: Int?  // 加入书架时间（Unix 时间戳）
    let finishReadingTime: Int?  // 读完时间（Unix 时间戳）
}

/// 划线/高亮列表响应
struct WeReadBookmarkListResponse: Codable {
    let updated: [WeReadBookmark]
    var hasMore: Int? = nil

    var highlights: [WeReadBookmark] {
        get throws {
            let marks = updated.filter { $0.type != 0 }
            guard (hasMore ?? 0) == 0,
                  marks.allSatisfy({ $0.markText?.isEmpty == false }) else { throw WeReadError.noData }
            return marks
        }
    }
}

/// 单条划线
struct WeReadBookmark: Codable {
    let bookmarkId: String?
    let markText: String?
    let chapterName: String?
    let createTime: Int?  // Unix 时间戳
    var type: Int? = nil
}

/// 阅读进度
struct WeReadBookProgress: Codable {
    let bookId: String
    let progress: Int?  // 0-100 百分比
    let chapterUid: Int?
    let chapterIdx: Int?
    let readingTime: Int?  // 秒
    let updateTime: Int?  // Unix 时间戳（最后阅读时间）
    let ttsTime: Int?  // 有声书收听时间（秒）
    let finishedDate: Int?  // 读完时间（Unix 时间戳）

    static func totalReadingSeconds(_ readingTime: Int?, _ ttsTime: Int?) -> TimeInterval {
        TimeInterval(max(0, readingTime ?? 0)) + TimeInterval(max(0, ttsTime ?? 0))
    }

    var readingHours: Double { Self.totalReadingSeconds(readingTime, ttsTime) / 3600 }
}

/// 阅读详情（开始/完成时间）
struct WeReadReadDetail {
    var startReadingTime: Int?
    var finishReadingTime: Int?
}

/// 用于 UI 展示的导入条目
struct WeReadImportItem: Identifiable {
    let id: String  // bookId
    let title: String
    let author: String
    let cover: String?
    let publisher: String?
    let isbn: String?
    let intro: String?
    let translator: String?
    let category: String?
    let progress: Int  // 0-100
    let readingTime: Int  // 秒
    let ttsTime: Int  // 有声书时长（秒）
    var totalReadingSeconds: TimeInterval { WeReadBookProgress.totalReadingSeconds(readingTime, ttsTime) }
    var readingHours: Double { totalReadingSeconds / 3600 }
    let isFinished: Bool
    let declaredBookType: BookType?
    var bookType: BookType { declaredBookType ?? .ebook } // 新条目的展示和入库默认值
    let isUserImported: Bool  // true = 用户导入(type==1), false = 平台书(type==0)
    let addedTime: Date?  // 加入书架时间
    let finishedTime: Date?  // 读完时间
    let price: Double?  // 书价（元）
    let publishTime: String?  // 出版时间（字符串，如 "2020-01"）
    var isSelected: Bool = true

    init(id: String, title: String, author: String, cover: String? = nil,
         publisher: String? = nil, isbn: String? = nil, intro: String? = nil,
         translator: String? = nil, category: String? = nil,
         progress: Int = 0, readingTime: Int = 0, ttsTime: Int = 0,
         isFinished: Bool = false, bookType: BookType? = .ebook,
         isUserImported: Bool = false,
         addedTime: Date? = nil, finishedTime: Date? = nil,
         price: Double? = nil, publishTime: String? = nil,
         isSelected: Bool = true) {
        self.id = id
        self.title = title
        self.author = author
        self.cover = cover
        self.publisher = publisher
        self.isbn = isbn
        self.intro = intro
        self.translator = translator
        self.category = category
        self.progress = progress
        self.readingTime = readingTime
        self.ttsTime = ttsTime
        self.isFinished = isFinished
        self.declaredBookType = bookType
        self.isUserImported = isUserImported
        self.addedTime = addedTime
        self.finishedTime = finishedTime
        self.price = price
        self.publishTime = publishTime
        self.isSelected = isSelected
    }
}

extension WeReadImportItem {
    func matchesBoundMedium(_ book: Book) -> Bool {
        guard let declaredBookType else { return book.bookType == .ebook || book.bookType == .audiobook }
        return book.bookType == declaredBookType
    }
}

/// Builds the local edition candidates once per import or sync. Keep checking each record's
/// binding because another remote item in the same batch can already have claimed it.
struct WeReadUnboundBookIndex {
    private struct TitleAuthor: Hashable {
        let title: String
        let author: String
    }
    private var byISBN: [String: [Book]] = [:]
    private var byTitleAuthor: [TitleAuthor: [Book]] = [:]

    init(in context: ModelContext) throws {
        let descriptor = FetchDescriptor<Book>(predicate: #Predicate { !$0.isArchived && $0.wereadBookId == nil })
        for book in try context.fetch(descriptor) where book.bookType != .paper {
            if let isbn = Self.isbnKey(book.isbn) { byISBN[isbn, default: []].append(book) }
            byTitleAuthor[TitleAuthor(title: book.title, author: book.author), default: []].append(book)
        }
    }

    private static func isbnKey(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        return BookIdentityMatcher.canonicalISBN(raw) ?? raw
    }

    func uniqueMatch(for item: WeReadImportItem) -> Book? {
        guard let medium = item.declaredBookType else { return nil }
        func eligible(_ book: Book) -> Bool {
            !book.isArchived && book.wereadBookId == nil && book.bookType == medium
        }
        let isbn = Self.isbnKey(item.isbn)
        if let isbn {
            let matches = (byISBN[isbn] ?? []).filter(eligible)
            if !matches.isEmpty { return matches.count == 1 ? matches[0] : nil }
        }
        let named = byTitleAuthor[TitleAuthor(title: item.title, author: item.author)] ?? []
        let matches = named.filter { eligible($0) && (isbn == nil || $0.isbn?.isEmpty != false) }
        return matches.count == 1 ? matches[0] : nil
    }
}

/// Stable identity and original URL of a book inserted by the current import.
struct WeReadCoverTarget: Sendable {
    let id: PersistentIdentifier
    let remoteID: String
    let url: String
    let title: String

    init?(_ book: Book) {
        guard let remoteID = book.wereadBookId, let url = book.coverImageURL, !url.isEmpty else { return nil }
        id = book.persistentModelID
        self.remoteID = remoteID
        self.url = url
        title = book.title
    }

    private func eligibleBook(in context: ModelContext) -> Book? {
        let id = self.id
        var descriptor = FetchDescriptor<Book>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        guard let book = try? context.fetch(descriptor).first, !book.isArchived,
              book.wereadBookId == remoteID, book.coverImageURL == url, book.coverImageData == nil else { return nil }
        return book
    }

    func download(in container: ModelContainer, isCurrent: @escaping @Sendable () -> Bool,
                  using downloader: @Sendable (String) async -> Data?) async {
        guard !Task.isCancelled, isCurrent(), eligibleBook(in: ModelContext(container)) != nil else { return }
        let downloaded = await EnrichmentRequestEligibility.$current.withValue({
            isCurrent() && eligibleBook(in: ModelContext(container)) != nil
        }) {
            await downloader(url)
        }
        guard let data = downloaded, !Task.isCancelled, isCurrent() else { return }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        guard let book = eligibleBook(in: context) else { return }
        book.coverImageData = data
        try? context.save()
    }
}

// MARK: - WeRead API Service

/// 微信读书 API 服务（Web Cookie 模式）
actor WeReadService: WeReadDataSource {
    nonisolated var usesBookmarkPolling: Bool { true }

    private let baseURL = "https://weread.qq.com"
    private let session: WeReadCredentialSession
    nonisolated var authorizationGeneration: UUID? { session.generation }
    nonisolated var libraryOwner: WeReadLibraryOwner { session.libraryOwner }
    func resolveLibraryOwner() async throws -> WeReadLibraryOwner {
        guard session.hasVerifiedOwner else { throw WeReadError.readerIdentityUnavailable }
        return session.libraryOwner
    }
    private let httpClient: any HTTPDataClient

    init(httpClient: any HTTPDataClient = WeReadCredentialSession.httpClient,
         session: WeReadCredentialSession = .web) {
        self.httpClient = httpClient
        self.session = session
    }


    // MARK: - Cookie 管理（使用 Keychain 安全存储）

    /// 仅保存访问阅读接口所需的两个凭据。
    func setCookies(_ cookieString: String) throws {
        let normalized = WeReadLoginPolicy.normalize(cookieString)
        guard WeReadLoginPolicy.readerID(in: normalized) != nil else { throw WeReadError.authFailed }
        try session.replace(with: normalized)
    }

    /// 获取当前 Cookie（优先内存，fallback Keychain）
    func getCookies() -> String {
        session.read()
    }

    /// 检查是否已登录
    func isLoggedIn() -> Bool {
        !getCookies().isEmpty
    }

    /// 清除登录状态
    func logout() {
        session.disconnect()
    }

    // MARK: - WeReadDataSource Protocol

    func isConnected() -> Bool {
        isLoggedIn()
    }

    func disconnect() {
        logout()
    }

    // MARK: - API 调用

    /// 获取书架数据
    func fetchShelf() async throws -> WeReadShelfResponse {
        let url = URL(string: "\(baseURL)/web/shelf/sync")!
        let data = try await makeRequest(url: url)
        return try JSONDecoder().decode(WeReadShelfResponse.self, from: data)
    }

    /// 获取书籍详情
    func fetchBookInfo(bookId: String) async throws -> WeReadShelfBook {
        let safeId = try validateBookId(bookId)
        let url = URL(string: "\(baseURL)/web/book/info?bookId=\(safeId)")!
        let data = try await makeRequest(url: url)
        return try JSONDecoder().decode(WeReadShelfBook.self, from: data)
    }

    /// 获取书籍划线/高亮列表
    func fetchBookmarks(bookId: String) async throws -> [WeReadBookmark] {
        let safeId = try validateBookId(bookId)
        let url = URL(string: "\(baseURL)/web/book/bookmarklist?bookId=\(safeId)")!
        let data = try await makeRequest(url: url)
        let response = try JSONDecoder().decode(WeReadBookmarkListResponse.self, from: data)
        return try response.highlights
    }

    /// 获取阅读详情（开始阅读时间、完成时间等）
    func fetchReadDetail(bookId: String) async throws -> WeReadReadDetail {
        let safeId = try validateBookId(bookId)
        let url = URL(string: "\(baseURL)/web/book/getProgress?bookId=\(safeId)")!
        let data = try await makeRequest(url: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let book = json["book"] as? [String: Any] else {
            throw WeReadError.noData
        }
        return WeReadReadDetail(
            startReadingTime: book["startReadingTime"] as? Int,
            finishReadingTime: book["finishReadingTime"] as? Int
        )
    }

    /// 刷新 Cookie
    func renewCookie() async throws -> Bool {
        var request = URLRequest(url: URL(string: "\(baseURL)/web/login/renewal")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let body = ["rq": "%2Fweb%2Fshelf%2Fsync"]
        request.httpBody = try JSONEncoder().encode(body)

        let (data, response, generation) = try await session.send(request, using: httpClient)

        if let httpResponse = response as? HTTPURLResponse,
           httpResponse.statusCode == 200 {
            // 关键：从响应头获取新 Cookie 并更新存储
            try updateCookiesFromResponse(httpResponse, generation: generation)

            // 检查响应体
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let errCode = json["errCode"] as? Int {
                return errCode == 0
            }
            return true
        }
        return false
    }

    /// 从 HTTP 响应头的 Set-Cookie 更新本地存储的 Cookie
    private func updateCookiesFromResponse(_ response: HTTPURLResponse, generation: UUID) throws {
        guard let headerFields = response.allHeaderFields as? [String: String],
              let url = response.url else { return }

        let newCookies = HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: url)
        guard !newCookies.isEmpty else { return }

        try session.update(for: generation) { current in
            WeReadLoginPolicy.applying(newCookies, to: current)
        }
    }

    // MARK: - 导入逻辑

    // MARK: - 统一补全方法

    /// 补全单本微信读书图书信息（协议方法，单本调用时使用）
    func enrichBook(bookId: String) async throws -> WeReadEnrichResult {
        return try await enrichBook(bookId: bookId, cachedProgress: nil)
    }

    /// 补全单本微信读书图书信息（批量调用时传入缓存进度，避免重复拉取书架）
    func enrichBook(bookId: String, cachedProgress: [String: WeReadBookProgress]?) async throws -> WeReadEnrichResult {
        // 1. 续期 Cookie（仅无缓存时，即单本补全时需要）
        if cachedProgress == nil {
            _ = try? await renewCookie()
        }

        var result = WeReadEnrichResult()

        // CB_ 前缀是用户导入书的固定标识
        if bookId.hasPrefix("CB_") {
            result.isUserImported = true
        }

        // 2. 获取书籍详情
        do {
            let info = try await fetchBookInfo(bookId: bookId)
            result.title = info.title
            result.author = info.author
            result.cover = info.cover
            result.translator = info.translator
            result.category = info.category
            result.publisher = info.publisher
            result.isbn = info.isbn
            result.intro = info.intro
            result.price = info.price
            result.publishTime = info.publishTime
            if let type = info.type {
                if type == 2 || type == 3 {
                    result.bookType = .audiobook
                }
                if type == 1 {
                    result.isUserImported = true
                }
            }
        } catch {
            result.failedRequests.insert(.bookInfo)
            AppLogger.warning("enrichBook[\(bookId)] fetchBookInfo failed: \(error)", category: "WeRead")
        }

        // 3. 获取阅读时长和进度（优先用缓存，否则拉书架）
        if let progressMap = cachedProgress {
            if let progress = progressMap[bookId] {
                result.readingHours = progress.readingHours
                if let prog = progress.progress, prog > 0 {
                    result.progress = prog
                }
            }
        } else {
            do {
                let shelfData = try await fetchShelf()
                if let progressList = shelfData.bookProgress,
                   let progress = progressList.first(where: { $0.bookId == bookId }) {
                    result.readingHours = progress.readingHours
                    if let prog = progress.progress, prog > 0 {
                        result.progress = prog
                    }
                }
            } catch {
                result.failedRequests.insert(.shelfProgress)
                AppLogger.warning("enrichBook[\(bookId)] fetchShelf failed: \(error)", category: "WeRead")
            }
        }

        // 4. 获取阅读详情（开始阅读时间、完成时间）
        do {
            let detail = try await fetchReadDetail(bookId: bookId)
            if let startTime = detail.startReadingTime, startTime > 0 {
                result.startedReadingTime = Date(timeIntervalSince1970: TimeInterval(startTime))
                result.addedTime = Date(timeIntervalSince1970: TimeInterval(startTime))
            }
            if let finishTime = detail.finishReadingTime, finishTime > 0 {
                result.finishedTime = Date(timeIntervalSince1970: TimeInterval(finishTime))
            }
        } catch {
            result.failedRequests.insert(.readingDetail)
            AppLogger.warning("enrichBook[\(bookId)] readDetail failed: \(error)", category: "WeRead")
        }

        return result
    }

    /// 获取所有可导入的书籍（合并书架和进度信息）
    func fetchAllBooks() async throws -> [WeReadImportItem] {
        try await fetchShelfSnapshot().items
    }

    func fetchShelfSnapshot() async throws -> WeReadShelfSnapshot {
        let url = URL(string: "\(baseURL)/web/shelf/sync")!
        let data = try await makeRequest(url: url)
        guard let response = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WeReadError.noData
        }
        return try WeReadShelfSnapshot(response: response)
    }

    /// 将选中的微信读书书籍导入到本地数据库
    @MainActor
    func importBooks(
        _ items: [WeReadImportItem],
        modelContext callerContext: ModelContext,
        isCurrent suppliedCheck: (@Sendable () -> Bool)? = nil,
        owner suppliedOwner: WeReadLibraryOwner? = nil,
        separateCopyIDs: Set<String> = [],
        coverDownloader: @escaping @Sendable (String) async -> Data? = { await BookService.downloadImage(from: $0) }
    ) async throws -> ImportSummary {
        let generation = authorizationGeneration
        let owner = suppliedOwner ?? libraryOwner
        let isCurrent: @Sendable () -> Bool = suppliedCheck ?? { self.authorizationGeneration == generation }
        guard isCurrent() else { throw WeReadError.authFailed }
        let modelContext = ModelContext(callerContext.container)
        modelContext.autosaveEnabled = false
        var addedBooks: [Book] = []
        var skipped = 0
        var ownerConfirmationIDs = Set<String>()

        // 获取或创建"微信读书"标签和书架（MainActor 操作）
        let wereadTag = try findOrCreateTag(name: "微信读书", modelContext: modelContext)
        let wereadShelf = try findOrCreateBookshelf(name: "微信读书", icon: "iphone", modelContext: modelContext)

        let bound = try modelContext.fetch(FetchDescriptor<Book>(predicate: #Predicate { $0.wereadBookId != nil }))
        var boundByID = Dictionary(grouping: bound, by: \.wereadBookId)
        var unboundIndex: WeReadUnboundBookIndex?

        // 先插入所有书籍（不下载封面），速度优先
        for item in items where item.isSelected {
            let sameRemoteID = boundByID[item.id] ?? []
            let matching = sameRemoteID.filter {
                item.matchesBoundMedium($0) && owner.contains($0.wereadConnectionID)
            }
            if !matching.isEmpty {
                for book in matching where book.wereadConnectionID != owner.id {
                    book.wereadConnectionID = owner.id
                }
                skipped += 1
                continue
            }
            if !separateCopyIDs.contains(item.id) {
                if sameRemoteID.contains(where: { owner.requiresConfirmation(for: $0.wereadConnectionID) }) {
                    ownerConfirmationIDs.insert(item.id)
                    continue
                }
                if unboundIndex == nil { unboundIndex = try WeReadUnboundBookIndex(in: modelContext) }
                if unboundIndex?.uniqueMatch(for: item) != nil {
                    skipped += 1
                    continue
                }
            }

            let book = Book(
                title: item.title,
                author: item.author,
                translator: item.translator,
                isbn: item.isbn,
                publisher: item.publisher,
                bookType: item.bookType,
                bookDescription: item.intro,
                coverImageURL: item.cover
            )
            book.wereadBookId = item.id
            book.wereadConnectionID = owner.id
            book.addSource = .wereadImported
            book.isWereadUserImported = item.isUserImported

            // 价格
            if let price = item.price, price > 0, price.isFinite {
                book.price = "¥\(String(format: "%.2f", price))"
            }
            // 出版日期
            if let pt = item.publishTime, !pt.isEmpty {
                book.publishDate = WeReadSyncService.parsePublishDate(pt)
            }
            // 阅读时长
            book.wereadReadingHours = item.readingHours
            // 阅读进度
            if item.progress > 0 {
                book.wereadProgress = item.progress
            }

            // 加入时间：优先微信读书的加入书架时间
            if let addedTime = item.addedTime {
                book.addedDate = addedTime
            }

            // 阅读状态：已读完→已读，有阅读时间/进度→正在读，其余→闲置
            if item.isFinished {
                book.status = .finished
                book.finishedDate = item.finishedTime ?? Date()
            } else if item.progress > 0 || item.readingTime > 0 || item.ttsTime > 0 {
                book.status = .reading
            } else {
                book.status = .idle
            }
            book.statusChangedDate = Date()

            // 书架
            book.bookshelf = wereadShelf

            // 标签
            var bookTags: [Tag] = [wereadTag]
            if let category = item.category, !category.isEmpty {
                let categoryTag = try findOrCreateTag(name: category, modelContext: modelContext)
                bookTags.append(categoryTag)
            }
            book.tags = bookTags

            modelContext.insert(book)
            boundByID[item.id, default: []].append(book)
            addedBooks.append(book)
        }

        // 记录导入历史
        let totalSelected = items.filter { $0.isSelected }.count
        let record = ImportRecord(source: "微信读书导入", totalCount: totalSelected,
                                  successCount: addedBooks.count, skippedCount: skipped + ownerConfirmationIDs.count)
        modelContext.insert(record)
        guard isCurrent() else { throw WeReadError.authFailed }
        try modelContext.save()

        let targets = addedBooks.compactMap(WeReadCoverTarget.init)
        let container = modelContext.container
        let coverTask = Task.detached {
            for target in targets {
                guard !Task.isCancelled, isCurrent() else { break }
                await target.download(in: container, isCurrent: isCurrent, using: coverDownloader)
            }
        }

        return ImportSummary(imported: addedBooks.count, skipped: skipped, ownerConfirmationIDs: ownerConfirmationIDs, coverTask: coverTask)
    }

    /// 查找或创建书架（委托给 BookService）
    nonisolated private func findOrCreateBookshelf(name: String, icon: String, modelContext: ModelContext) throws -> Bookshelf {
        try BookService.findOrCreateBookshelf(name: name, icon: icon, modelContext: modelContext)
    }

    struct ImportSummary {
        let imported: Int
        let skipped: Int
        let ownerConfirmationIDs: Set<String>
        var coverTask: Task<Void, Never>?
    }

    // MARK: - Private Helpers

    /// 验证 bookId 格式（防止路径注入）
    private func validateBookId(_ bookId: String) throws -> String {
        // WeRead bookId 格式：字母数字、下划线、连字符（通常为纯数字或 hex）
        guard WeReadShelfSnapshot.isValidID(bookId) else {
            throw WeReadError.apiError(code: -1, message: "无效的书籍ID")
        }
        return bookId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? bookId
    }

    private var userAgent: String {
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
    }

    private func makeRequest(url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = 15  // 15秒超时，避免长时间等待
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://weread.qq.com", forHTTPHeaderField: "Referer")

        let (data, response, generation) = try await session.send(request, using: httpClient)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw WeReadError.networkError
        }

        // 从响应头更新 Cookie（服务器可能在任意请求中轮换）
        try updateCookiesFromResponse(httpResponse, generation: generation)

        // 检查 API 错误码
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let errCode = json["errCode"] as? Int, errCode != 0 {
            if errCode == -2012 {
                throw WeReadError.cookieExpired
            } else if errCode == -2013 {
                throw WeReadError.authFailed
            } else {
                let errMsg = json["errMsg"] as? String ?? "未知错误"
                throw WeReadError.apiError(code: errCode, message: errMsg)
            }
        }

        guard httpResponse.statusCode == 200 else {
            throw WeReadError.httpError(statusCode: httpResponse.statusCode)
        }

        return data
    }


    /// 查找或创建标签（委托给 BookService）
    nonisolated private func findOrCreateTag(name: String, modelContext: ModelContext) throws -> Tag {
        try BookService.findOrCreateTag(name: name, modelContext: modelContext)
    }
}

// MARK: - Enrich Result

/// 微信读书图书信息补全结果（统一数据结构）
struct WeReadEnrichResult {
    enum Request: Hashable {
        case bookInfo, shelfProgress, readingDetail
    }

    var failedRequests: Set<Request> = []
    var isComplete: Bool { failedRequests.isEmpty }
    var title: String?
    var author: String?
    var cover: String?
    var translator: String?
    var category: String?
    var publisher: String?
    var isbn: String?
    var intro: String?
    var price: Double?
    var publishTime: String?
    var bookType: BookType?
    var isUserImported: Bool?  // type==1 为用户导入
    var readingHours: Double = 0
    var progress: Int = 0
    var startedReadingTime: Date?
    var isStartedReadingTimeEstimated: Bool = false
    var finishedTime: Date?
    var addedTime: Date?  // 加入书架时间（取自 startReadingTime）

    func applyToBook(_ book: Book) {
        // --- 填空策略：本地为空才写入 ---
        if book.title.isEmpty, let t = title, !t.isEmpty {
            book.title = t
        }
        if book.author.isEmpty, let a = author, !a.isEmpty {
            book.author = a
        }
        if (book.coverImageURL == nil || book.coverImageURL!.isEmpty), let c = cover, !c.isEmpty {
            book.coverImageURL = c
        }
        if (book.translator == nil || book.translator!.isEmpty), let t = translator, !t.isEmpty {
            book.translator = t
        }
        if (book.publisher == nil || book.publisher!.isEmpty), let p = publisher, !p.isEmpty {
            book.publisher = p
        }
        if (book.isbn == nil || book.isbn!.isEmpty), let i = isbn, !i.isEmpty {
            book.isbn = i
        }
        if (book.bookDescription == nil || book.bookDescription!.isEmpty), let d = intro, !d.isEmpty {
            book.bookDescription = d
        }
        if (book.price == nil || book.price!.isEmpty), let p = price, p > 0, p.isFinite {
            book.price = "¥\(String(format: "%.2f", p))"
        }
        if let type = bookType, type == .audiobook, book.bookType != .audiobook {
            book.bookType = .audiobook
        }
        if let imported = isUserImported, imported {
            book.isWereadUserImported = true
        }
        if let st = startedReadingTime {
            if !isStartedReadingTimeEstimated {
                // 真实值：始终覆盖（无论之前是估算还是空）
                book.startedReadingDate = st
                book.isStartedReadingDateEstimated = false
            } else if book.startedReadingDate == nil || book.isStartedReadingDateEstimated {
                // 估算值：填空 或 更新已有的估算值（估算值之间允许更新）
                book.startedReadingDate = st
                book.isStartedReadingDateEstimated = true
            }
        }
        // addedTime 填空：仅首次enrichment（wereadEnrichedDate为nil）时设置
        if let at = addedTime, book.wereadEnrichedDate == nil {
            book.addedDate = at
        }

        // --- 有不同就更新策略（防止 0 值覆盖，使用容差避免浮点精度问题）---
        if abs(readingHours - book.wereadReadingHours) > 0.001 && readingHours > 0 {
            book.wereadReadingHours = readingHours
        }
        if progress != book.wereadProgress && progress > 0 {
            book.wereadProgress = progress
        }

        // --- 有不同就覆盖策略 ---
        if let ft = finishedTime, book.finishedDate != ft {
            book.finishedDate = ft
        }
    }
}

// MARK: - Errors

enum WeReadError: Error, LocalizedError {
    case networkError
    case cookieExpired
    case credentialStorageFailed
    case authFailed
    case httpError(statusCode: Int)
    case apiError(code: Int, message: String)
    case noData
    case readerIdentityUnavailable

    var requiresLogin: Bool {
        switch self {
        case .authFailed, .cookieExpired, .httpError(401), .httpError(403): return true
        default: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .networkError: return "网络连接失败"
        case .credentialStorageFailed: return "无法将登录凭据保存到钥匙串，请解锁设备后重试。"
        case .cookieExpired: return "登录已过期，请重新扫码登录"
        case .authFailed: return "认证失败，请重新登录"
        case .httpError(let code): return "HTTP 错误 (\(code))"
        case .apiError(_, let message): return "API 错误: \(message)"
        case .noData: return "没有获取到数据"
        case .readerIdentityUnavailable: return "暂时无法核实微信读书账号，请重试。"
        }
    }
}
