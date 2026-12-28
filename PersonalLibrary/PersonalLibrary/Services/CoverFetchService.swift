import Foundation
import SwiftData
import UIKit

// MARK: - 简易异步信号量（限制并发数）

/// 轻量级异步信号量，用于限制并发任务数
actor AsyncSemaphore {
    private let limit: Int
    private var count: Int
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var waiters: [Waiter] = []

    init(limit: Int) {
        self.limit = limit
        self.count = limit
    }

    @discardableResult
    func wait() async -> Bool {
        guard !Task.isCancelled else { return false }
        if count > 0 {
            count -= 1
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: false) }
                else { waiters.append(Waiter(id: id, continuation: continuation)) }
            }
        } onCancel: {
            Task { await self.removeWaiter(id) }
        }
    }

    private func removeWaiter(_ id: UUID) {
        guard let position = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: position).continuation.resume(returning: false)
    }

    func signal() {
        if waiters.isEmpty {
            count = min(count + 1, limit)
        } else {
            let waiter = waiters.removeFirst()
            waiter.continuation.resume(returning: true)
        }
    }
}

// MARK: - 封面内存缓存

/// UIImage 内存缓存，避免重复 Data→UIImage 解码
final class CoverImageCache: @unchecked Sendable {
    static let shared = CoverImageCache()

    private final class Entry {
        let image: UIImage
        let version: BookCoverSnapshot?
        init(_ image: UIImage, version: BookCoverSnapshot?) {
            self.image = image
            self.version = version
        }
    }

    private let cache = NSCache<NSObject, Entry>()
    private let lock = NSLock()

    init() {
        cache.countLimit = 200  // 最多缓存 200 张
        cache.totalCostLimit = 100 * 1024 * 1024  // 100MB 上限
    }

    func image(for key: AnyHashable, version: BookCoverSnapshot? = nil) -> UIImage? {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = cache.object(forKey: key as NSObject) else { return nil }
        guard entry.version == version else {
            cache.removeObject(forKey: key as NSObject)
            return nil
        }
        return entry.image
    }

    func set(_ image: UIImage, for key: AnyHashable, version: BookCoverSnapshot? = nil) {
        lock.lock()
        defer { lock.unlock() }
        cache.setObject(Entry(image, version: version), forKey: key as NSObject)
    }

    func remove(for key: AnyHashable) {
        lock.lock()
        defer { lock.unlock() }
        cache.removeObject(forKey: key as NSObject)
    }
}

// MARK: - 封面域名白名单策略（独立出来便于单测）

/// 自动查询仅访问各书目服务用于图片、详情或搜索的 HTTPS 路由。
enum CoverImageDomainPolicy {
    static func isAllowed(_ urlStr: String) -> Bool {
        guard let url = URL(string: urlStr) else { return false }
        return allows(url, resource: .image)
    }

    static func isCatalogHost(_ host: String) -> Bool {
        ["book.douban.com", "covers.openlibrary.org", "books.google.com", "books.googleapis.com"].contains(host)
            || isImageCDN(host)
    }

    private static func isImageCDN(_ host: String) -> Bool {
        host.wholeMatch(of: /^img[0-9]{1,2}\.doubanio\.com$/) != nil
            || host.wholeMatch(of: /^img[0-9]{1,2}m[0-9]{1,2}\.ddimg\.cn$/) != nil
    }

    static func allows(_ url: URL, resource: CatalogCoverResource) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host?.lowercased(),
              url.user == nil, url.password == nil, url.fragment == nil, url.port == nil || url.port == 443 else { return false }
        switch resource {
        case .page:
            return host == "book.douban.com" && url.query == nil &&
                url.path.wholeMatch(of: /^\/(?:subject\/[0-9]+|isbn\/[0-9Xx]{10,13})\/?$/) != nil
        case .search:
            return host == "book.douban.com" && url.path == "/j/subject_suggest"
        case .directImage, .image:
            if isImageCDN(host) {
                return ["jpg", "jpeg", "png", "webp", "gif", "avif"].contains(url.pathExtension.lowercased())
            }
            if host == "covers.openlibrary.org" {
                return url.path.wholeMatch(of: /^\/b\/(?:id|isbn|olid|oclc|lccn)\/[A-Za-z0-9-]+\.(?:jpg|jpeg|png)$/) != nil
            }
            return (host == "books.google.com" || host == "books.googleapis.com")
                && ["/books/content", "/books/publisher/content"].contains(url.path)
        }
    }
}

/// 只为指定的目录资源生成公开请求头；重定向时也只带这些固定值。
enum CatalogCoverResource {
    case directImage, image, page, search

    var maximumResponseBytes: Int {
        switch self {
        case .directImage, .image: 5 * 1024 * 1024
        case .page: 2_000_000
        case .search: 512 * 1024
        }
    }

    func applyPublicHeaders(to request: inout URLRequest) {
        request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36",
                         forHTTPHeaderField: "User-Agent")
        switch self {
        case .directImage: request.setValue("https://book.douban.com/", forHTTPHeaderField: "Referer")
        case .image: request.setValue("https://book.douban.com", forHTTPHeaderField: "Referer")
        case .page: request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        case .search: break
        }
    }
}

// MARK: - 封面获取服务

enum CatalogCoverAccessIssue: Error, Equatable, Sendable {
    case blockedAddress, sourceRestricted, network

    init(_ error: Error) {
        if let issue = error as? Self { self = issue }
        else if error as? AIEndpointPolicyError == .privateOrReservedHost { self = .blockedAddress }
        else { self = .network }
    }
}

enum CatalogCoverLookupResult: Equatable, Sendable {
    case found(Data), noVerifiedCover, unavailable(CatalogCoverAccessIssue), cancelled

    var imageData: Data? {
        if case .found(let data) = self { return data }
        return nil
    }
}

/// 封面图片获取服务
/// 从豆瓣页面解析封面图片 URL，下载后缓存到本地
actor CoverFetchService {

    static let shared = CoverFetchService()

    private let hostResolver: any AIHostAddressResolving
    private let transport: any AIPinnedHTTPTransport
    private let waitForDouban: @Sendable () async -> Void

    init(hostResolver: any AIHostAddressResolving = CatalogCoverHostResolver(),
         transport: any AIPinnedHTTPTransport = NetworkPinnedHTTPTransport(),
         waitForDouban: @escaping @Sendable () async -> Void = { await DoubanRateLimiter.shared.wait() }) {
        self.hostResolver = hostResolver
        self.transport = transport
        self.waitForDouban = waitForDouban
    }

    private func data(for url: URL, resource: CatalogCoverResource) async throws -> (Data, HTTPURLResponse)? {
        let client = SecureAIHTTPDataClient(maximumResponseBytes: resource.maximumResponseBytes,
            purpose: .catalogCover(resource), hostResolver: hostResolver, transport: transport)
        let (data, response) = try await client.data(for: URLRequest(url: url, timeoutInterval: resource == .search ? 10 : 15))
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        switch http.statusCode {
        case 200: return (data, http)
        case 404, 410: return nil
        case 401, 403, 407, 429, 451: throw CatalogCoverAccessIssue.sourceRestricted
        default: throw CatalogCoverAccessIssue.network
        }
    }

    private struct DoubanCoverSource {
        let imageURL: String?
    }

    /// 并发控制：最多同时 3 个封面下载，防止滚动时网络风暴。
    private let semaphore = AsyncSemaphore(limit: 3)

    func lookupCover(coverImageURL: String?, isbn: String?, doubanURL: String?, title: String?,
                     author: String?) async -> CatalogCoverLookupResult {
        guard await semaphore.wait() else { return .cancelled }
        let result = await resolveCover(coverImageURL: coverImageURL, isbn: isbn, doubanURL: doubanURL, title: title, author: author)
        await semaphore.signal()
        return Task.isCancelled ? .cancelled : result
    }

    func fetchCoverThrottled(
        coverImageURL: String?,
        isbn: String?,
        doubanURL: String?,
        title: String?,
        author: String?
    ) async -> Data? {
        await lookupCover(coverImageURL: coverImageURL, isbn: isbn, doubanURL: doubanURL, title: title, author: author).imageData
    }

    func fetchCover(isbn: String?, doubanURL: String?, title: String? = nil, author: String? = nil,
                    coverImageURL: String? = nil) async -> Data? {
        await resolveCover(coverImageURL: coverImageURL, isbn: isbn, doubanURL: doubanURL, title: title, author: author).imageData
    }

    private func resolveCover(coverImageURL: String?, isbn: String?, doubanURL: String?, title: String?,
                              author: String?) async -> CatalogCoverLookupResult {
        var issue: CatalogCoverAccessIssue?
        var wasCancelled = false
        func attempt<Value>(_ operation: () async throws -> Value?) async -> Value? {
            guard !Task.isCancelled, !wasCancelled else { return nil }
            do { return try await operation() }
            catch {
                if error is CancellationError || (error as? URLError)?.code == .cancelled {
                    wasCancelled = true
                } else if issue == nil || issue == .network {
                    // 保留更明确的失败原因。后续来源仍然可以提供图片。
                    issue = CatalogCoverAccessIssue(error)
                }
                return nil
            }
        }

        var attemptedImages = Set<String>()
        func image(at address: String?, resource: CatalogCoverResource = .image) async -> Data? {
            guard let address, !Task.isCancelled else { return nil }
            let url = convertDoubanCoverURL(address)
            guard attemptedImages.insert(url).inserted else { return nil }
            return await attempt { try await self.downloadImage(from: url, resource: resource) }
        }

        if let data = await image(at: coverImageURL, resource: .directImage) { return .found(data) }
        let cleanISBN = BookIdentityMatcher.normalizedISBN(isbn)
        var pages = [doubanURL].compactMap { $0 }
        if let cleanISBN {
            let isbnPage = "https://book.douban.com/isbn/\(cleanISBN)/"
            if !pages.contains(isbnPage) { pages.append(isbnPage) }
        }
        for page in pages {
            guard let source = await attempt({ try await self.doubanCoverSource(page, isbn: cleanISBN, title: title, author: author) }) else { continue }
            if let data = await image(at: source.imageURL) { return .found(data) }
            // 已有详情和目标 ISBN 一致时，再走 ISBN 跳转只会重复同一页。
            if cleanISBN != nil { break }
        }
        if let cleanISBN {
            if let data = await image(at: openLibraryCoverURL(isbn: cleanISBN)) { return .found(data) }
        } else if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            let cleanTitle = cleanSearchTitle(title)
            let queries = cleanTitle.isEmpty || cleanTitle == title ? [title] : [cleanTitle, title]
            for query in queries {
                let url = await attempt { try await self.searchDoubanCover(query: query, originalTitle: title, author: author) }
                if let data = await image(at: url) { return .found(data) }
            }
        }
        if Task.isCancelled || wasCancelled { return .cancelled }
        guard let issue else { return .noVerifiedCover }
        switch issue {
        case .blockedAddress: AppLogger.debug("封面来源地址未通过安全检查", category: "CoverFetch")
        case .sourceRestricted: AppLogger.debug("封面来源限制访问", category: "CoverFetch")
        case .network: AppLogger.debug("封面来源请求失败", category: "CoverFetch")
        }
        return .unavailable(issue)
    }

    func fetchCoverFromDouban(doubanURL: String) async -> Data? {
        await fetchCover(isbn: nil, doubanURL: doubanURL)
    }

    private func doubanCoverSource(_ address: String, isbn: String?, title: String?, author: String?) async throws -> DoubanCoverSource? {
        guard let url = URL(string: address), isDoubanBookPage(url),
              let html = try await doubanHTML(at: url) else { return nil }
        let title = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if isbn != nil || !title.isEmpty {
            guard let page = DoubanBookPage.parse(html), BookIdentityMatcher.matches(
                requestedTitle: title, requestedAuthor: author, requestedISBN: isbn,
                candidateTitle: page.title, candidateAuthor: page.author, candidateISBN: page.isbn,
                titleMatchPolicy: .explicitSubtitleWithISBN
            ) else { return nil }
            return DoubanCoverSource(imageURL: page.coverImageURL)
        }
        return DoubanCoverSource(imageURL: DoubanBookPage.coverImage(in: html))
    }

    private func isDoubanBookPage(_ url: URL) -> Bool {
        url.scheme == "https" && url.host?.lowercased() == "book.douban.com"
            && url.path.range(of: #"^/(?:subject/[0-9]+|isbn/[0-9Xx]{10,13})/?$"#, options: .regularExpression) != nil
    }

    private func doubanHTML(at url: URL) async throws -> String? {
        await waitForDouban()
        try Task.checkCancellation()
        guard let (data, response) = try await self.data(for: url, resource: .page) else { return nil }
        guard let finalURL = response.url, isDoubanBookPage(finalURL) else { throw CatalogCoverAccessIssue.network }
        return String(data: data, encoding: .utf8)
    }

    /// default=false 让缺图的版本返回 404。
    private func openLibraryCoverURL(isbn: String) -> String {
        "https://covers.openlibrary.org/b/isbn/\(isbn)-L.jpg?default=false"
    }

    func fetchCoverFromOpenLibrary(isbn: String) async -> Data? {
        guard let cleanISBN = BookIdentityMatcher.normalizedISBN(isbn) else { return nil }
        return try? await downloadImage(from: openLibraryCoverURL(isbn: cleanISBN))
    }

    func fetchCoverFromDoubanSearch(title: String, author: String?) async -> Data? {
        await fetchCover(isbn: nil, doubanURL: nil, title: title, author: author)
    }

    /// 括号中的版本信息可从检索词省去，验证返回条目时仍使用原书名。
    private func cleanSearchTitle(_ title: String) -> String {
        title.replacingOccurrences(of: #"（[^）]*）|\([^)]*\)"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func searchDoubanCover(query: String, originalTitle: String, author: String?) async throws -> String? {
        var components = URLComponents(string: "https://book.douban.com/j/subject_suggest")!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = components.url else { return nil }
        await waitForDouban()
        try Task.checkCancellation()
        guard let (data, response) = try await self.data(for: url, resource: .search) else { return nil }
        guard response.url?.host?.lowercased() == "book.douban.com",
              let results = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw CatalogCoverAccessIssue.network
        }
        let pictures = results.compactMap { result -> String? in
            guard result["type"] as? String == "b", let title = result["title"] as? String,
                  BookIdentityMatcher.matches(requestedTitle: originalTitle, requestedAuthor: author,
                                              candidateTitle: title, candidateAuthor: result["author_name"] as? String),
                  let picture = result["pic"] as? String, CoverImageDomainPolicy.isAllowed(picture) else { return nil }
            return picture.replacingOccurrences(of: "/view/subject/s/", with: "/view/subject/l/")
        }
        // 缺少 ISBN 时，同名同作者也可能有不同版本。
        guard Set(pictures).count == 1 else { return nil }
        return pictures.first
    }

    func downloadWithReferer(urlStr: String) async -> Data? {
        try? await downloadImage(from: convertDoubanCoverURL(urlStr), resource: .directImage)
    }

    private func convertDoubanCoverURL(_ urlStr: String) -> String {
        guard let host = URL(string: urlStr)?.host?.lowercased(),
              host == "doubanio.com" || host.hasSuffix(".doubanio.com") else { return urlStr }
        return urlStr.replacingOccurrences(of: "/lpic/", with: "/view/subject/l/public/")
    }

    private func downloadImage(from address: String, resource: CatalogCoverResource = .image) async throws -> Data? {
        guard !Task.isCancelled, CoverImageDomainPolicy.isAllowed(address), let url = URL(string: address) else { return nil }
        guard let (data, _) = try await self.data(for: url, resource: resource) else { return nil }
        try Task.checkCancellation()
        guard let image = CoverImageProcessor.catalogThumbnail(from: data) else {
            AppLogger.debug("目录封面无法解码或是占位图", category: "CoverFetch")
            return nil
        }
        return image
    }
}
