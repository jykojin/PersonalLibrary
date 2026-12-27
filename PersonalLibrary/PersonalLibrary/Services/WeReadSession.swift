import Foundation

/// 同一登录方式的所有提供器共享凭据。Keychain 操作和缓存更新在同一个临界区。
final class WeReadCredentialSession: @unchecked Sendable {
    static let web = WeReadCredentialSession(key: KeychainService.wereadCookieKey)
    static let skill = WeReadCredentialSession(key: KeychainService.wereadApiKey)

    private let key: String
    private let lock = NSLock()
    private var cached: String?
    private var currentGeneration = UUID()
    private typealias RequestTask = Task<(Data, URLResponse), Error>
    private var activeRequests: [UUID: RequestTask] = [:]

    private let revocations: UserDefaults
    private let readStored: @Sendable (String) -> String?
    private let writeStored: @Sendable (String, String?) -> Bool

    init(key: String, revocations: UserDefaults = .standard,
         readStored: @escaping @Sendable (String) -> String? = { KeychainService.loadString(key: $0) },
         writeStored: @escaping @Sendable (String, String?) -> Bool = { key, value in
             if let value { return KeychainService.save(key: key, string: value) }
             else { return KeychainService.delete(key: key) }
         }) {
        self.key = key
        self.revocations = revocations
        self.readStored = readStored
        self.writeStored = writeStored
    }

    private struct StoredCredential: Codable {
        let connectionID: UUID
        let credential: String
    }

    var generation: UUID {
        lock.withLock {
            _ = credential()
            return currentGeneration
        }
    }

    private var revocationKey: String { key + ".pendingRemoval" }

    // 首次读取时将旧版纯字符串升级。凭据与随机连接标识由同一条 Keychain 写入保存。
    private func credential() -> String {
        if revocations.bool(forKey: revocationKey) {
            // 钥匙串上次无法删除时，先重试清理；即使仍然失败也不读取旧凭据。
            cached = ""
            removeRevokedCredential()
            return ""
        }
        if let cached { return cached }
        guard let stored = readStored(key) else { return "" }
        let record = try? JSONDecoder().decode(StoredCredential.self, from: Data(stored.utf8))
        let raw = record?.credential ?? stored
        let value = key == KeychainService.wereadCookieKey
            ? WeReadLoginPolicy.normalize(raw)
            : (raw.hasPrefix("wrk-") ? raw : "")
        guard !value.isEmpty else { return "" }
        let scope = record?.connectionID ?? currentGeneration
        if record == nil || value != raw {
            // 首次迁移只有在连接标识也落盘后才允许授权。
            guard (try? write(value, connection: scope)) != nil else { return "" }
        }
        currentGeneration = scope
        cached = value
        return value
    }

    func read() -> String { lock.withLock { credential() } }

    private func write(_ value: String, connection: UUID) throws {
        let record = StoredCredential(connectionID: connection, credential: value)
        let data = try JSONEncoder().encode(record)
        guard writeStored(key, String(decoding: data, as: UTF8.self)) else {
            throw WeReadError.credentialStorageFailed
        }
    }

    func replace(with value: String, ifCurrent generation: UUID? = nil) throws {
        guard !value.isEmpty else { throw WeReadError.authFailed }
        let requests = try lock.withLock {
            _ = credential()
            if let generation, currentGeneration != generation { throw CancellationError() }
            let next = UUID()
            try write(value, connection: next)
            cached = value
            currentGeneration = next
            clearRevocation()
            return takeActiveRequests()
        }
        for task in requests { task.cancel() }
    }

    func disconnect() {
        let requests = lock.withLock { revoke() }
        for task in requests { task.cancel() }
    }

    private func takeActiveRequests() -> [RequestTask] {
        let requests = Array(activeRequests.values)
        activeRequests.removeAll()
        return requests
    }

    private func clearRevocation() {
        revocations.removeObject(forKey: revocationKey)
    }

    private func removeRevokedCredential() {
        if writeStored(key, nil) { clearRevocation() }
    }

    // 先记录撤销意图，再删除钥匙串。此标记只包含连接方式，不含账号或凭据。
    private func revoke() -> [RequestTask] {
        revocations.set(true, forKey: revocationKey)
        revocations.synchronize()
        cached = ""
        currentGeneration = UUID()
        removeRevokedCredential()
        return takeActiveRequests()
    }

    func update(for generation: UUID, _ transform: (String) -> String) throws {
        let revoked: [RequestTask]? = try lock.withLock {
            guard currentGeneration == generation else { throw CancellationError() }
            let current = credential()
            let updated = transform(current)
            guard updated != current else { return nil }
            guard WeReadLoginPolicy.hasSameReader(current, updated) else { return revoke() }
            try write(updated, connection: generation)
            cached = updated
            return nil
        }
        if let revoked {
            for task in revoked { task.cancel() }
            throw WeReadError.authFailed
        }
    }

    static let httpClient: any HTTPDataClient = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        return URLSessionHTTPDataClient(configuration: config, maximumResponseBytes: 32 * 1024 * 1024)
    }()

    struct CandidateAPIKey {
        let value: String
        let generation: UUID
    }

    func send(_ request: URLRequest, using client: any HTTPDataClient,
              validating candidate: CandidateAPIKey? = nil) async throws -> (Data, URLResponse, UUID) {
        try Task.checkCancellation()
        let id = UUID()
        let (generation, task): (UUID, RequestTask) = try lock.withLock {
            if let candidate, candidate.generation != currentGeneration { throw CancellationError() }
            let value = candidate?.value ?? credential()
            guard !value.isEmpty else { throw WeReadError.authFailed }
            var authorized = request
            if key == KeychainService.wereadCookieKey {
                authorized.setValue(value, forHTTPHeaderField: "Cookie")
            } else {
                authorized.setValue("Bearer " + value, forHTTPHeaderField: "Authorization")
            }
            let task = Task { [authorized] in
                try Task.checkCancellation()
                return try await client.data(for: authorized)
            }
            activeRequests[id] = task
            return (currentGeneration, task)
        }
        defer { _ = lock.withLock { activeRequests.removeValue(forKey: id) } }
        let (data, response) = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: { task.cancel() }
        try Task.checkCancellation()
        guard self.generation == generation else { throw CancellationError() }
        return (data, response, generation)
    }
}

enum WeReadLoginPolicy {
    private static let hosts = ["weread.qq.com", "open.weixin.qq.com", "wx.qq.com"]
    private static let names = ["wr_vid", "wr_skey"]

    static func allows(scheme: String?, host: String?, port: Int? = nil) -> Bool {
        guard scheme?.lowercased() == "https", port == nil || port == 443,
              let host = host?.lowercased() else { return false }
        return hosts.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    static func allowsNavigation(_ url: URL?) -> Bool {
        guard let url, url.user == nil, url.password == nil else { return false }
        return url.absoluteString == "about:blank" || allows(scheme: url.scheme, host: url.host, port: url.port)
    }

    static func sessionHeader(from cookies: [HTTPCookie]) -> String? {
        let valid = applying(cookies, to: "")
        return valid.isEmpty ? nil : valid
    }

    static func normalize(_ header: String) -> String {
        serialize(fields(in: header))
    }

    static func applying(_ cookies: [HTTPCookie], to header: String) -> String {
        var fields = fields(in: header)
        var received: [String: String] = [:]
        for cookie in cookies {
            let domain = cookie.domain.lowercased()
            guard domain == "weread.qq.com" || domain == ".weread.qq.com",
                  names.contains(cookie.name) else { continue }
            let value = cookie.expiresDate.map { $0 <= Date() } == true ? "" : cookie.value
            if let prior = received[cookie.name], prior != value { return "" }
            received[cookie.name] = value
            fields[cookie.name] = value
        }
        return serialize(fields)
    }

    fileprivate static func hasSameReader(_ original: String, _ updated: String) -> Bool {
        guard let vid = fields(in: original)["wr_vid"] else { return false }
        return fields(in: updated)["wr_vid"] == vid
    }

    private static func fields(in header: String) -> [String: String] {
        var fields: [String: String] = [:]
        for pair in header.split(separator: ";") {
            let pieces = pair.trimmingCharacters(in: .whitespaces)
                .split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pieces.count == 2, names.contains(String(pieces[0])) else { continue }
            fields[String(pieces[0])] = String(pieces[1])
        }
        return fields
    }

    private static func serialize(_ fields: [String: String]) -> String {
        var pairs: [String] = []
        for name in names {
            guard let value = fields[name], !value.isEmpty,
                  value.utf8.allSatisfy({ (33...126).contains($0) && ![34, 44, 59, 92].contains($0) })
            else { return "" }
            pairs.append(name + "=" + value)
        }
        return pairs.joined(separator: "; ")
    }
}
