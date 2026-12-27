import Foundation
import os
import SwiftData
import Testing
@testable import PersonalLibrary

@Suite("外部服务与文件边界", .serialized)
struct ExternalBoundaryTests {
    @Test("从设置断开连接后，已创建的 Web 和 Skill 提供器都能立即看到退出状态")
    func disconnectIsVisibleToExistingProviders() async throws {
        let webSession = CredentialStorageFixture().launch(key: KeychainService.wereadCookieKey)
        let web = WeReadService(session: webSession)
        try await web.setCookies("wr_skey=fixture-session; wr_vid=100")
        #expect(await web.isConnected())
        await WeReadService(session: webSession).disconnect()
        #expect(await !web.isConnected())

        let skillSession = CredentialStorageFixture().launch()
        let skill = WeReadSkillProvider(session: skillSession)
        try await skill.setApiKey("wrk-fixture-session")
        #expect(await skill.isConnected())
        await WeReadSkillProvider(session: skillSession).disconnect()
        #expect(await !skill.isConnected())
    }
}

extension ExternalBoundaryTests {
    @Test("重登后迟到的续期响应不能替换新会话")
    func renewalCannotReplaceNextLogin() async throws {
        let transport = PausedWeReadResponse()
        let webSession = CredentialStorageFixture().launch(key: KeychainService.wereadCookieKey)
        let web = WeReadService(httpClient: transport, session: webSession)
        try await web.setCookies("wr_vid=100; wr_skey=first")
        let operation = Task { try await web.renewCookie() }
        await transport.waitForRequest()
        let settings = WeReadService(session: webSession)
        await settings.disconnect()
        try await settings.setCookies("wr_vid=200; wr_skey=second")
        await transport.finish()
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(await transport.wasCancelled)
        #expect(await settings.getCookies().contains("wr_skey=second"))
        await settings.disconnect()
    }

    @Test("断开 Skill 后，未完成的读取被取消")
    func disconnectCancelsSkillRequest() async throws {
        let transport = PausedWeReadResponse()
        let skillSession = CredentialStorageFixture().launch()
        let skill = WeReadSkillProvider(httpClient: transport, session: skillSession)
        try await skill.setApiKey("wrk-fixture")
        let operation = Task { try await skill.fetchAllBooks() }
        await transport.waitForRequest()
        await WeReadSkillProvider(session: skillSession).disconnect()
        await transport.finish()
        await #expect(throws: CancellationError.self) { try await operation.value }
        #expect(await transport.wasCancelled)
    }
}

private actor PausedWeReadResponse: HTTPDataClient {
    private var waiter: CheckedContinuation<Void, Never>?
    private var response: CheckedContinuation<Void, Never>?
    private(set) var wasCancelled = false
    private let cookie: String
    private let body: String

    init(cookie: String = "wr_skey=rotated; Path=/; Secure", body: String = "{}") {
        self.cookie = cookie
        self.body = body
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        await withCheckedContinuation { continuation in
            response = continuation
            waiter?.resume()
            waiter = nil
        }
        wasCancelled = Task.isCancelled
        let headers = ["Set-Cookie": cookie]
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200,
                    httpVersion: nil, headerFields: headers)!)
    }

    func waitForRequest() async {
        if response == nil { await withCheckedContinuation { waiter = $0 } }
    }

    func finish() {
        response?.resume()
        response = nil
    }
}

extension ExternalBoundaryTests {
    @Test("扫码导航与认证仅接受 HTTPS 的微信域名，空白页只用于导航")
    func loginOrigins() {
        #expect(WeReadLoginPolicy.allowsNavigation(URL(string: "https://open.weixin.qq.com/connect")))
        #expect(WeReadLoginPolicy.allowsNavigation(URL(string: "https://reader.weread.qq.com/")))
        #expect(WeReadLoginPolicy.allowsNavigation(URL(string: "about:blank")))
        #expect(!WeReadLoginPolicy.allowsNavigation(URL(string: "http://weread.qq.com/")))
        #expect(!WeReadLoginPolicy.allowsNavigation(URL(string: "about:settings")))
        #expect(!WeReadLoginPolicy.allows(scheme: "http", host: "wx.qq.com"))
        #expect(!WeReadLoginPolicy.allows(scheme: "https", host: "previewweread.qq.com"))
    }

    @Test("扫码后仅持久化阅读域名的两个非空会话字段")
    func loginCookieSelection() throws {
        func make(_ name: String, _ value: String, domain: String = ".weread.qq.com") throws -> HTTPCookie {
            try #require(HTTPCookie(properties: [.name: name, .value: value, .domain: domain, .path: "/"]))
        }
        let vid = try make("wr_vid", "100")
        let key = try make("wr_skey", "fixture")
        let extra = try make("preference", "light")
        let elsewhere = try make("wr_skey", "other", domain: "previewweread.qq.com")
        let header = try #require(WeReadLoginPolicy.sessionHeader(from: [vid, key, extra, elsewhere]))
        #expect(Set(header.components(separatedBy: "; ")) == ["wr_vid=100", "wr_skey=fixture"])
        #expect(WeReadLoginPolicy.sessionHeader(from: [vid, elsewhere]) == nil)
        #expect(WeReadLoginPolicy.sessionHeader(from: [vid, try make("wr_skey", "")]) == nil)
    }
}

extension ExternalBoundaryTests {
    @Test("旧格式登录信息和后续 Set-Cookie 只保留两个会话字段")
    func rotationKeepsOnlySessionFields() async throws {
        let transport = PausedWeReadResponse(cookie: "reader_theme=light; Path=/; Secure")
        let webSession = CredentialStorageFixture().launch(key: KeychainService.wereadCookieKey)
        let web = WeReadService(httpClient: transport, session: webSession)
        try await web.setCookies("wr_vid=100; wr_skey=valid; reader_theme=dark")
        let valid = Set(["wr_vid=100", "wr_skey=valid"])
        #expect(Set(await web.getCookies().components(separatedBy: "; ")) == valid)
        let request = Task { try await web.renewCookie() }
        await transport.waitForRequest()
        await transport.finish()
        #expect(try await request.value)
        #expect(Set(await web.getCookies().components(separatedBy: "; ")) == valid)
        await web.disconnect()
    }
}

extension ExternalBoundaryTests {
    @Test("旧 Skill 验证返回时保留已经登录的新账户")
    func staleSkillValidationPreservesNextLogin() async throws {
        let transport = PausedWeReadResponse()
        let skillSession = CredentialStorageFixture().launch()
        let setup = WeReadSkillProvider(httpClient: transport, session: skillSession)
        let validation = Task { try await setup.connect(apiKey: "wrk-first") }
        await transport.waitForRequest()
        let settings = WeReadSkillProvider(session: skillSession)
        try await settings.setApiKey("wrk-second")
        await transport.finish()
        await #expect(throws: CancellationError.self) { try await validation.value }
        #expect(await settings.getApiKey() == "wrk-second")
        await settings.disconnect()
    }
}

extension ExternalBoundaryTests {
    @Test("没有书架数据的成功响应不会替换原有 Skill 凭据")
    func malformedShelfCannotAuthorizeCandidateKey() async throws {
        let transport = PausedWeReadResponse()
        let setup = WeReadSkillProvider(httpClient: transport, session: CredentialStorageFixture().launch())
        try await setup.setApiKey("wrk-existing")
        let previous = setup.authorizationGeneration
        let validation = Task { try await setup.connect(apiKey: "wrk-candidate") }
        await transport.waitForRequest()
        await transport.finish()
        await #expect(throws: WeReadError.self) { try await validation.value }
        #expect(await setup.getApiKey() == "wrk-existing")
        #expect(setup.authorizationGeneration == previous)
    }

    @Test("输入的 Skill Key 只在验证成功后成为当前凭据")
    func candidateKeyIsCommittedAfterValidation() async throws {
        let transport = PausedWeReadResponse(body: #"{"books":[]}"#)
        let skillSession = CredentialStorageFixture().launch()
        let setup = WeReadSkillProvider(httpClient: transport, session: skillSession)
        await setup.disconnect()
        let validation = Task { try await setup.connect(apiKey: "wrk-verified") }
        await transport.waitForRequest()
        #expect(await !setup.isConnected())
        await transport.finish()
        #expect(try await validation.value)
        #expect(await setup.getApiKey() == "wrk-verified")
        await setup.disconnect()
    }
}

extension ExternalBoundaryTests {
    @Test("升级旧凭据或重启保留连接归属，重新登录使用新的随机归属")
    func connectionSurvivesRestart() throws {
        let fixture = CredentialStorageFixture()
        fixture.stored.withLock { $0 = "wrk-legacy" }
        func launch() -> WeReadCredentialSession { fixture.launch() }
        let first = launch()
        let legacy = first.generation
        #expect(first.read() == "wrk-legacy")
        let reopened = launch()
        #expect(reopened.generation == legacy)
        #expect(reopened.read() == "wrk-legacy")
        try reopened.replace(with: "wrk-second")
        let next = reopened.generation
        #expect(next != legacy)
        #expect(launch().generation == next)
    }
}

extension ExternalBoundaryTests {
    @Test("续期响应切换读者身份时需重新连接")
    func webRenewalCannotSwitchReaders() async throws {
        let transport = PausedWeReadResponse(cookie: "wr_vid=200; Path=/; Secure")
        let webSession = CredentialStorageFixture().launch(key: KeychainService.wereadCookieKey)
        let web = WeReadService(httpClient: transport, session: webSession)
        try await web.setCookies("wr_vid=100; wr_skey=fixture")
        let previous = web.authorizationGeneration
        let response = Task { try await web.renewCookie() }
        await transport.waitForRequest()
        await transport.finish()
        await #expect(throws: WeReadError.self) { try await response.value }
        #expect(await !web.isConnected())
        #expect(web.authorizationGeneration != previous)
        await web.disconnect()
    }
}

extension ExternalBoundaryTests {
    @Test("存储拒绝替换凭据时不会报告成功或更改当前身份")
    func failedCredentialWritePreservesPreviousLogin() throws {
        let fixture = CredentialStorageFixture()
        let session = fixture.launch()
        try session.replace(with: "wrk-first")
        let previous = session.generation
        fixture.writable.withLock { $0 = false }
        #expect(throws: WeReadError.self) { try session.replace(with: "wrk-second") }
        #expect(session.read() == "wrk-first")
        #expect(session.generation == previous)
        #expect(fixture.launch().read() == "wrk-first")
    }
}

struct CredentialStorageFixture: Sendable {
    let key = "test.weread." + UUID().uuidString
    let stored = OSAllocatedUnfairLock(initialState: Optional<String>.none)
    let writable = OSAllocatedUnfairLock(initialState: true)
    let deletable = OSAllocatedUnfairLock(initialState: true)

    func launch(key storageKey: String = KeychainService.wereadApiKey) -> WeReadCredentialSession {
        WeReadCredentialSession(key: storageKey, revocations: UserDefaults(suiteName: key)!,
                                readStored: { _ in stored.withLock { $0 } }, writeStored: { _, value in
            let allowed = value == nil ? deletable.withLock { $0 } : writable.withLock { $0 }
            guard allowed else { return false }
            stored.withLock { $0 = value }
            return true
        })
    }
}

extension ExternalBoundaryTests {
    @Test("无法删除钥匙串时退出立即生效，重启后直到成功授权仍保持断开")
    func failedDeletionCannotRestoreOldCredential() throws {
        let fixture = CredentialStorageFixture()
        let first = fixture.launch()
        try first.replace(with: "wrk-old")
        fixture.deletable.withLock { $0 = false }
        fixture.writable.withLock { $0 = false }
        first.disconnect()
        #expect(first.read().isEmpty)
        let restarted = fixture.launch()
        #expect(restarted.read().isEmpty)
        #expect(throws: WeReadError.self) { try restarted.replace(with: "wrk-unsaved") }
        #expect(fixture.launch().read().isEmpty)
        fixture.writable.withLock { $0 = true }
        try restarted.replace(with: "wrk-authorized")
        #expect(fixture.launch().read() == "wrk-authorized")

        restarted.disconnect()
        fixture.deletable.withLock { $0 = true }
        #expect(fixture.launch().read().isEmpty)
        #expect(fixture.stored.withLock { $0 } == nil)
    }
}

@Suite("书目公共 DNS")
struct CatalogPublicDNSTests {
    @Test("向固定服务仅查询域名，即使 CNAME 和 A 记录乱序也能确认归属")
    func resolvesPublicAddressForRequestedName() async throws {
        let records = """
        [{"name":"edge.example.","type":1,"data":"8.8.8.8"},
         {"name":"other.example.","type":1,"data":"1.1.1.1"},
         {"name":"mid.example.","type":5,"data":"edge.example."},
         {"name":"BOOK.DOUBAN.COM.","type":5,"data":"mid.example."}]
        """
        let transport = PublicDNSFixture(records: records)
        let addresses = try await CatalogPublicDNSResolver(transport: transport).resolve("book.douban.com")
        #expect(addresses == ["8.8.8.8"])
    }

    @Test("书目 DNS 拒绝错题、重定向、错误状态、截断或超量的答复")
    func rejectsInvalidReply() async {
        let replies = [
            PublicDNSFixture(question: #"{"name":"other.example.","type":1}"#),
            PublicDNSFixture(question: #"{"name":"book.douban.com.","type":28}"#),
            PublicDNSFixture(status: 3),
            PublicDNSFixture(httpStatus: 302),
            PublicDNSFixture(truncated: true),
            PublicDNSFixture(records: "[]" + String(repeating: " ", count: 16_384))
        ]
        for reply in replies {
            await #expect(throws: AIEndpointPolicyError.dnsResolutionFailed) {
                try await CatalogPublicDNSResolver(transport: reply).resolve("book.douban.com")
            }
        }
    }

    @Test("A 答复不得混入保留地址、仅提供别的域名、形成循环或超过八跳")
    func rejectsUnusableAddressChains() async {
        let aliases = (0..<9).map { index in
            let owner = index == 0 ? "book.douban.com" : "node\(index).example"
            return #"{"name":"\#(owner)","type":5,"data":"node\#(index + 1).example"}"#
        }
        let tooDeep = "[" + (aliases + [#"{"name":"node9.example","type":1,"data":"8.8.8.8"}"#]).joined(separator: ",") + "]"
        let answers = [
            #"[{"name":"book.douban.com","type":1,"data":"8.8.8.8"},{"name":"book.douban.com","type":1,"data":"127.0.0.1"}]"#,
            #"[{"name":"book.douban.com","type":1,"data":"not-an-address"}]"#,
            #"[{"name":"unrelated.example","type":1,"data":"8.8.8.8"}]"#,
            #"[{"name":"book.douban.com","type":5,"data":"BOOK.DOUBAN.COM."}]"#,
            tooDeep
        ]
        for answer in answers {
            await #expect(throws: AIEndpointPolicyError.self) {
                try await CatalogPublicDNSResolver(transport: PublicDNSFixture(records: answer)).resolve("book.douban.com")
            }
        }
    }
}

private struct PublicDNSFixture: AIPinnedHTTPTransport {
    var records = #"[{"name":"book.douban.com","type":1,"data":"8.8.8.8"}]"#
    var question = #"{"name":"book.douban.com.","type":1}"#
    var status = 0
    var httpStatus = 200
    var truncated = false

    func data(for request: URLRequest, connectingTo address: String, serverName: String, port: UInt16,
              maximumResponseBytes: Int) async throws -> (Data, HTTPURLResponse) {
        #expect(address == "223.5.5.5")
        #expect(serverName == "dns.alidns.com" && port == 443)
        let url = try #require(request.url)
        #expect(url.absoluteString == "https://dns.alidns.com/resolve?name=book.douban.com&type=A")
        #expect(request.httpMethod == "GET" && request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(maximumResponseBytes > 0 && maximumResponseBytes <= 16_384)
        let body = #"{"Status":\#(status),"TC":\#(truncated),"Question":\#(question),"Answer":\#(records)}"#
        let headers = httpStatus == 302 ? ["Location": "https://other.example/"] : nil
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: httpStatus, httpVersion: nil, headerFields: headers)!)
    }
}
