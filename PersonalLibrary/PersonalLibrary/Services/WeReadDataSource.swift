import Foundation

// MARK: - 连接模式

/// 微信读书连接方式
enum WeReadConnectionMode: String, CaseIterable {
    case web = "web"
    case skill = "skill"

    var displayName: String {
        switch self {
        case .web: return "Web 登录"
        case .skill: return "Skill API"
        }
    }

    var description: String {
        switch self {
        case .web: return "通过扫码登录微信读书网页版，使用 Cookie 访问"
        case .skill: return "通过 API Key 调用微信读书 Skill 接口"
        }
    }

    // MARK: - Persistence

    private static let key = "weread_connection_mode"

    static var current: WeReadConnectionMode {
        get {
            guard let raw = UserDefaults.standard.string(forKey: key),
                  let mode = WeReadConnectionMode(rawValue: raw) else {
                return .skill
            }
            return mode
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: key)
        }
    }
}

/// Only a validated, full shelf may authorize archiving by omission.
struct WeReadShelfSnapshot {
    let items: [WeReadImportItem]
    let isComplete: Bool

    init(items: [WeReadImportItem]) {
        var seen = Set<String>()
        self.items = items.filter { Self.isValidID($0.id) && seen.insert($0.id).inserted }
        self.isComplete = false
    }

    init(response shelfData: [String: Any]) throws {
        let booksArray = shelfData["books"] as? [Any]
        let albumsArray = shelfData["albums"] as? [Any]
        guard booksArray != nil || albumsArray != nil else { throw WeReadError.noData }
        var seen = Set<String>()

        // 2. 构建进度映射（bookProgress 包含 readingTime、ttsTime、progress、finishedDate）
        var progressMap: [String: [String: Any]] = [:]
        if let progressArray = shelfData["bookProgress"] as? [[String: Any]] {
            for p in progressArray {
                if let bid = p["bookId"] as? String {
                    progressMap[bid] = p
                }
            }
        }

        // 3. 转换为 WeReadImportItem
        var items: [WeReadImportItem] = []

        for case let bookDict as [String: Any] in booksArray ?? [] {
            guard let bookId = bookDict["bookId"] as? String, Self.isValidID(bookId),
                  seen.insert(bookId).inserted else { continue }

            let title = bookDict["title"] as? String ?? "未知书名"
            let author = bookDict["author"] as? String ?? "未知作者"
            let cover = bookDict["cover"] as? String
            let publisher = bookDict["publisher"] as? String
            let isbn = bookDict["isbn"] as? String
            let intro = bookDict["intro"] as? String
            let translator = bookDict["translator"] as? String
            let category = bookDict["category"] as? String
            let finishReading = bookDict["finishReading"] as? Int ?? bookDict["finished"] as? Int ?? 0
            let readUpdateTime = bookDict["readUpdateTime"] as? Int
            let price = bookDict["price"] as? Double
            let publishTime = bookDict["publishTime"] as? String
            let finishReadingTime = bookDict["finishReadingTime"] as? Int

            // 进度数据
            let progress = progressMap[bookId]
            let readingTime = progress?["readingTime"] as? Int ?? 0
            let ttsTime = progress?["ttsTime"] as? Int ?? 0
            let progressPercent = progress?["progress"] as? Int ?? 0

            let isFinished = progressPercent >= 100
                || (finishReading == 1 && (finishReadingTime != nil || progress?["finishedDate"] != nil))

            let addedTime: Date?
            if let ts = readUpdateTime, ts > 0 {
                addedTime = Date(timeIntervalSince1970: TimeInterval(ts))
            } else {
                addedTime = nil
            }

            // 读完时间
            let finishedTime: Date?
            if isFinished {
                if let ts = finishReadingTime, ts > 0 {
                    finishedTime = Date(timeIntervalSince1970: TimeInterval(ts))
                } else if let ts = progress?["finishedDate"] as? Int, ts > 0 {
                    finishedTime = Date(timeIntervalSince1970: TimeInterval(ts))
                } else if let ts = progress?["updateTime"] as? Int, ts > 0 {
                    finishedTime = Date(timeIntervalSince1970: TimeInterval(ts))
                } else {
                    finishedTime = nil
                }
            } else {
                finishedTime = nil
            }

            let typeInt = bookDict["type"] as? Int
            let bookType: BookType?
            switch typeInt {
            case 0, 1: bookType = .ebook
            case 2, 3: bookType = .audiobook
            default: bookType = nil
            }
            let isUserImported = typeInt == 1 || bookId.hasPrefix("CB_")

            let item = WeReadImportItem(
                id: bookId,
                title: title,
                author: author,
                cover: cover,
                publisher: publisher,
                isbn: isbn,
                intro: intro,
                translator: translator,
                category: category,
                progress: progressPercent,
                readingTime: readingTime,
                ttsTime: ttsTime,
                isFinished: isFinished,
                bookType: bookType,
                isUserImported: isUserImported,
                addedTime: addedTime,
                finishedTime: finishedTime,
                price: price,
                publishTime: publishTime
            )
            items.append(item)
        }

        // 3. 处理有声书 (albums)
        for case let albumDict as [String: Any] in albumsArray ?? [] {
            guard let albumInfo = albumDict["albumInfo"] as? [String: Any],
                  let albumId = albumInfo["albumId"] as? String, Self.isValidID(albumId),
                  seen.insert(albumId).inserted else { continue }

            let name = albumInfo["name"] as? String ?? "未知专辑"
            let authorName = albumInfo["authorName"] as? String ?? "未知"
            let cover = albumInfo["cover"] as? String
            let intro = albumInfo["intro"] as? String

            let item = WeReadImportItem(
                id: albumId,
                title: name,
                author: authorName,
                cover: cover,
                intro: intro,
                progress: 0,
                readingTime: 0,
                ttsTime: 0,
                isFinished: false,
                bookType: .audiobook,
                addedTime: nil,
                finishedTime: nil
            )
            items.append(item)
        }

        self.items = items
        // The unpaginated shelf enumerates books and albums independently.
        // bookCount covers books only. Missing groups or skipped entries narrow the evidence.
        let count = shelfData["bookCount"] as? NSNumber
        let completeBooks = count.map { CFGetTypeID($0) != CFBooleanGetTypeID() } == true &&
            booksArray.map { shelfData["bookCount"] as? Int == $0.count } == true
        let completeGroups = booksArray != nil && albumsArray != nil &&
            items.count == (booksArray?.count ?? 0) + (albumsArray?.count ?? 0)
        let terminal = ["hasMore", "isPartial", "isDelta"].allSatisfy {
            shelfData[$0] == nil || shelfData[$0] as? Int == 0
        }
        let full = ["isFull", "full"].allSatisfy {
            shelfData[$0] == nil || shelfData[$0] as? Int == 1
        }
        let noRemovals = shelfData["removed"] == nil || (shelfData["removed"] as? [Any])?.isEmpty == true
        self.isComplete = completeBooks && completeGroups && terminal && full && noRemovals
    }

    static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 64 && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 95 || $0 == 45
        }
    }
}

// MARK: - 数据源协议

/// 书库归属与单次登录的取消令牌分开。旧标识只来自本机曾持有的同一凭据。
struct WeReadLibraryOwner: Sendable {
    let id: UUID?
    var legacyIDs: Set<UUID> = []

    func requiresConfirmation(for candidate: UUID?) -> Bool {
        guard let id, id.uuid.6 >> 4 == 8, !contains(candidate) else { return false }
        // A different verified UUIDv8 is a separate reader. A legacy UUIDv4 or missing owner is ambiguous.
        return candidate.map { $0.uuid.6 >> 4 != 8 } ?? true
    }

    func contains(_ candidate: UUID?) -> Bool {
        candidate == id || candidate.map(legacyIDs.contains) == true
    }
}

/// 微信读书数据源统一协议
/// Web 模式和 Skill 模式各实现一个 Provider
protocol WeReadDataSource: Sendable {
    var authorizationGeneration: UUID? { get }
    var libraryOwner: WeReadLibraryOwner { get }
    func resolveLibraryOwner() async throws -> WeReadLibraryOwner
    var usesBookmarkPolling: Bool { get }

    /// 是否已连接（Web: 有有效 Cookie; Skill: 有 API Key）
    func isConnected() async -> Bool

    /// 获取所有可导入的书籍（合并书架+进度信息）
    func fetchAllBooks() async throws -> [WeReadImportItem]

    func fetchShelfSnapshot() async throws -> WeReadShelfSnapshot

    /// 补全单本书信息（详情+阅读时长）
    func enrichBook(bookId: String) async throws -> WeReadEnrichResult

    /// 获取书籍划线/高亮列表
    func fetchBookmarks(bookId: String) async throws -> [WeReadBookmark]

    /// 获取书籍详情
    func fetchBookInfo(bookId: String) async throws -> WeReadShelfBook

    /// 一次性拉取"每本书的划线数"（bookId → noteCount），用于增量检测划线变化。
    /// 默认实现返回 nil，表示该数据源不支持 notebooks 概览（如 Web Cookie 模式）。
    /// Skill 模式覆盖此方法返回真实数据。
    /// （声明为协议要求 + 扩展默认实现，确保通过 any WeReadDataSource 调用时走动态派发）
    func fetchNotebookCounts() async throws -> [String: Int]?

    /// 断开连接（清除凭证）
    func disconnect() async
}

extension WeReadDataSource {
    /// 编辑页单本读取时核对当前记录和发起请求时的连接。
    func permitsReadingData(for book: Book, remoteID: String, connection: UUID?) -> Bool {
        guard let connection, authorizationGeneration == connection else { return false }
        return !book.isArchived && book.wereadBookId == remoteID && libraryOwner.contains(book.wereadConnectionID)
    }

    var authorizationGeneration: UUID? { nil }
    var libraryOwner: WeReadLibraryOwner { WeReadLibraryOwner(id: authorizationGeneration) }
    func resolveLibraryOwner() async throws -> WeReadLibraryOwner { libraryOwner }
    var usesBookmarkPolling: Bool { false }
    func fetchShelfSnapshot() async throws -> WeReadShelfSnapshot {
        WeReadShelfSnapshot(items: try await fetchAllBooks())
    }

    func fetchNotebookCounts() async throws -> [String: Int]? { nil }
}
