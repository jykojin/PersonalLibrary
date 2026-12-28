import Foundation

/// 微信读书 Skill API 模式
/// 通过 Agent Gateway (https://i.weread.qq.com/api/agent/gateway) 访问
/// 认证: Bearer $WEREAD_API_KEY
actor WeReadSkillProvider: WeReadDataSource {

    private let gatewayURL = URL(string: "https://i.weread.qq.com/api/agent/gateway")!
    private let skillVersion = "1.0.3"

    // MARK: - API Key 管理

    private let session: WeReadCredentialSession
    nonisolated var authorizationGeneration: UUID? { session.generation }
    nonisolated var libraryOwner: WeReadLibraryOwner { session.libraryOwner }

    func resolveLibraryOwner() async throws -> WeReadLibraryOwner {
        if session.hasVerifiedOwner { return session.libraryOwner }
        let generation = session.generation
        // /user 的 userVid 由网关按当前 Bearer 凭据提供，请求不接受调用方指定 VID。
        let profile = try await callAPI(apiName: "/user", version: "1.0.7")
        let raw: String?
        if let number = profile["userVid"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            raw = number.stringValue
        } else {
            raw = profile["userVid"] as? String
        }
        guard let vid = WeReadLoginPolicy.validReaderID(raw) else { throw WeReadError.readerIdentityUnavailable }
        try session.bindReader(vid, generation: generation)
        return session.libraryOwner
    }
    private let httpClient: any HTTPDataClient

    init(httpClient: any HTTPDataClient = WeReadCredentialSession.httpClient,
         session: WeReadCredentialSession = .skill) {
        self.httpClient = httpClient
        self.session = session
    }


    /// 设置 API Key（保存到 Keychain）
    func setApiKey(_ key: String) throws {
        let sanitized = key.trimmingCharacters(in: .whitespacesAndNewlines)
        try session.replace(with: sanitized)
    }

    /// 获取当前 API Key
    func getApiKey() -> String {
        session.read()
    }

    // MARK: - WeReadDataSource Protocol

    func isConnected() -> Bool {
        let key = getApiKey()
        return !key.isEmpty && key.hasPrefix("wrk-")
    }

    func disconnect() {
        session.disconnect()
    }

    func fetchAllBooks() async throws -> [WeReadImportItem] {
        try await fetchShelfSnapshot().items
    }

    func fetchShelfSnapshot() async throws -> WeReadShelfSnapshot {
        let response = try await callAPI(apiName: "/shelf/sync")
        return try WeReadShelfSnapshot(response: response)
    }

    func enrichBook(bookId: String) async throws -> WeReadEnrichResult {
        var result = WeReadEnrichResult()

        // CB_ 前缀是用户导入书的固定标识，最可靠
        if bookId.hasPrefix("CB_") {
            result.isUserImported = true
        }

        // 1. 获取书籍详情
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
            AppLogger.warning("Skill enrichBook[\(bookId)] fetchBookInfo failed: \(error)", category: "WeRead")
        }

        // 2. 获取阅读进度（含时长 + 开始阅读时间 + 完成时间）
        do {
            let progressData = try await callAPI(apiName: "/book/getprogress", params: ["bookId": bookId])
            guard let book = progressData["book"] as? [String: Any] else { throw WeReadError.noData }
            // readingTime / recordReadingTime：累积阅读秒数（尝试两种字段名）
            let readingTime = book["readingTime"] as? Int
                ?? book["recordReadingTime"] as? Int ?? 0
            // ttsTime：听书/TTS时长（秒）
            let ttsTime = book["ttsTime"] as? Int ?? 0
            let totalSeconds = WeReadBookProgress.totalReadingSeconds(readingTime, ttsTime)
            if totalSeconds > 0 {
                result.readingHours = totalSeconds / 3600
            }
            // progress: 阅读进度百分比
            if let prog = book["progress"] as? Int {
                result.progress = prog
            }
            // startReadingTime: 开始阅读时间（也作为加入书架时间）
            if let startTime = book["startReadingTime"] as? Int, startTime > 0 {
                result.startedReadingTime = Date(timeIntervalSince1970: TimeInterval(startTime))
                result.addedTime = Date(timeIntervalSince1970: TimeInterval(startTime))
                result.isStartedReadingTimeEstimated = false
            } else if totalSeconds > 0, let updateTime = book["updateTime"] as? Int, updateTime > 0 {
                // 回退策略：API 未返回 startReadingTime 但有阅读记录时，
                // 用 updateTime - totalSeconds 估算首次阅读时间
                let estimatedStart = max(0, TimeInterval(updateTime) - totalSeconds)
                result.startedReadingTime = Date(timeIntervalSince1970: TimeInterval(estimatedStart))
                result.addedTime = Date(timeIntervalSince1970: TimeInterval(estimatedStart))
                result.isStartedReadingTimeEstimated = true
            }
            // finishTime 仅 progress=100 时存在
            if let finishTime = book["finishTime"] as? Int, finishTime > 0 {
                result.finishedTime = Date(timeIntervalSince1970: TimeInterval(finishTime))
            }
        } catch {
            result.failedRequests.insert(.readingDetail)
            AppLogger.warning("Skill enrichBook[\(bookId)] getprogress failed: \(error)", category: "WeRead")
        }
        return result
    }

    func fetchBookmarks(bookId: String) async throws -> [WeReadBookmark] {
        let data = try await callAPI(apiName: "/book/bookmarklist", params: ["bookId": bookId])

        let payload = try JSONSerialization.data(withJSONObject: data)
        return try JSONDecoder().decode(WeReadBookmarkListResponse.self, from: payload).highlights
    }

    func fetchBookInfo(bookId: String) async throws -> WeReadShelfBook {
        let data = try await callAPI(apiName: "/book/info", params: ["bookId": bookId])
        // Some Skill responses omit the ID but still contain book information.
        let metadataFields: Set<String> = ["title", "author", "cover", "translator", "category", "publisher",
                                            "publishTime", "intro", "isbn", "price", "type"]
        guard data["bookId"] as? String == bookId ||
                (data["bookId"] == nil && !metadataFields.isDisjoint(with: data.keys)) else {
            throw WeReadError.noData
        }

        return WeReadShelfBook(
            bookId: data["bookId"] as? String ?? bookId,
            title: data["title"] as? String,
            author: data["author"] as? String,
            cover: data["cover"] as? String,
            translator: data["translator"] as? String,
            category: data["category"] as? String,
            publisher: data["publisher"] as? String,
            publishTime: data["publishTime"] as? String,
            intro: data["intro"] as? String,
            isbn: data["isbn"] as? String,
            price: data["price"] as? Double,
            finished: nil,
            format: nil,
            type: data["type"] as? Int,
            readUpdateTime: nil,
            finishReadingTime: nil
        )
    }

    // MARK: - Skill-Only Extra APIs

    /// 搜索书城
    func searchBooks(keyword: String, count: Int = 10) async throws -> [[String: Any]] {
        let data = try await callAPI(apiName: "/store/search", params: [
            "keyword": keyword,
            "scope": 10,
            "count": count
        ])
        guard let results = data["results"] as? [[String: Any]],
              let first = results.first,
              let books = first["books"] as? [[String: Any]] else {
            return []
        }
        return books
    }

    /// 获取个性化推荐
    func getRecommendations(count: Int = 12) async throws -> [[String: Any]] {
        let data = try await callAPI(apiName: "/book/recommend", params: ["count": count])
        return data["books"] as? [[String: Any]] ?? []
    }

    /// 获取阅读统计
    func getReadingStats(mode: String = "monthly") async throws -> [String: Any] {
        return try await callAPI(apiName: "/readdata/detail", params: ["mode": mode])
    }

    /// 一次性拉取每本书的划线数（bookId → noteCount），用于增量检测划线变化。
    /// /user/notebooks 用 lastSort 游标分页，循环拉取直到 hasMore != 1。
    func fetchNotebookCounts() async throws -> [String: Int]? {
        var counts: [String: Int] = [:]
        var lastSort: Int?
        // 防御性上限：极端情况下避免无限翻页（每页 100 本，100 页 = 1 万本有笔记的书）
        for _ in 0..<100 {
            var params: [String: Any] = ["count": 100]
            if let lastSort { params["lastSort"] = lastSort }
            let data = try await callAPI(apiName: "/user/notebooks", params: params)

            counts.merge(Self.parseNotebookCounts(from: data)) { _, new in new }

            // 翻页：hasMore=1 时取本页末条的 sort 作为下页游标
            guard let hasMore = data["hasMore"] as? Int, hasMore == 1,
                  let books = data["books"] as? [[String: Any]],
                  let nextCursor = books.last?["sort"] as? Int else {
                break
            }
            lastSort = nextCursor
        }
        return counts
    }

    /// 从 /user/notebooks 单页回包解析出 [bookId: 划线数]。
    /// ⚠️ 微信读书字段坑：noteCount 才是"划线/高亮条数"（对应 /book/bookmarklist 的可导出内容）；
    /// bookmarkCount 是"书签"（阅读位置标记，内容不可导出），不要用它当签名。
    static func parseNotebookCounts(from response: [String: Any]) -> [String: Int] {
        guard let books = response["books"] as? [[String: Any]] else { return [:] }
        var map: [String: Int] = [:]
        for book in books {
            guard let bookId = book["bookId"] as? String else { continue }
            map[bookId] = book["noteCount"] as? Int ?? 0
        }
        return map
    }

    /// 调用网关验证当前凭据。网络或取消错误保留原有类型。
    func validateApiKey() async throws -> Bool {
        try await validate(nil)
    }

    /// 候选凭据只用于这一次验证，只有发起验证的会话仍有效时才落入 Keychain。
    func connect(apiKey: String) async throws -> Bool {
        let value = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("wrk-"), !value.contains(where: { $0.isWhitespace }) else { return false }
        let candidate = WeReadCredentialSession.CandidateAPIKey(value: value, generation: session.generation)
        guard try await validate(candidate) else { return false }
        try Task.checkCancellation()
        try session.replace(with: value, ifCurrent: candidate.generation)
        return true
    }

    private func validate(_ candidate: WeReadCredentialSession.CandidateAPIKey?) async throws -> Bool {
        do {
            let response = try await callAPI(apiName: "/shelf/sync", validating: candidate)
            _ = try WeReadShelfSnapshot(response: response)
            return true
        } catch WeReadError.authFailed {
            return false
        }
    }

    // MARK: - Network

    private func callAPI(apiName: String, params: [String: Any] = [:], version: String? = nil,
                         validating candidate: WeReadCredentialSession.CandidateAPIKey? = nil) async throws -> [String: Any] {
        var body: [String: Any] = [
            "api_name": apiName,
            "skill_version": version ?? skillVersion
        ]
        for (k, v) in params {
            body[k] = v
        }

        var request = URLRequest(url: gatewayURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.timeoutInterval = 30

        let (data, response, _) = try await session.send(request, using: httpClient, validating: candidate)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw WeReadError.networkError
        }

        switch httpResponse.statusCode {
        case 200:
            break
        case 401, 403:
            throw WeReadError.authFailed
        default:
            throw WeReadError.httpError(statusCode: httpResponse.statusCode)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WeReadError.noData
        }

        if let errcode = json["errcode"] as? Int, errcode != 0 {
            let message = json["errmsg"] as? String ?? "未知错误"
            throw WeReadError.apiError(code: errcode, message: message)
        }

        return json
    }
}
