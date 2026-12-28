import Foundation
import Testing
import UIKit
@testable import PersonalLibrary

extension ExternalBoundaryTests {
    @Test("手选封面只接受不带账号信息的网页图片地址")
    func selectedCoverAddressIsCredentialFree() {
        #expect(!CoverImageBytes.isDownloadable("https://reader@example.com/book.jpg"))
        #expect(CoverImageBytes.isDownloadable("https://images.example/book.jpg"))
    }

    @Test("手选网页图片保留可裁剪的原始数据，每跳都在传输层限量并排除本地地址")
    func selectedCoverUsesBoundedPublicTransport() async throws {
        let first = try #require(URL(string: "https://catalog.example/selected.jpg"))
        let original = Data(repeating: 42, count: 256)
        let wire = CoverFixtureWire(routes: [first.absoluteString: original])
        let payload = await CoverImageBytes.downloadSelected(first, referer: "https://catalog.example/", userAgent: "test",
            hostResolver: CoverFixtureResolver(), transport: NetworkPinnedHTTPTransport(connectionFactory: wire))
        #expect(payload == original)
        #expect(await wire.limits == [CoverImageBytes.maxBytes + 65_536])
        let redirect = CoverFixtureWire(redirect: "https://intranet.example/selected.jpg")
        #expect(await CoverImageBytes.downloadSelected(first, referer: "", userAgent: nil,
            hostResolver: CoverFixtureResolver(), transport: NetworkPinnedHTTPTransport(connectionFactory: redirect)) == nil)
        #expect(await redirect.hosts == ["catalog.example"])
    }
    @Test("微信封面下载丢弃状态正常但没有图片的响应")
    func ignoresNonImageResponse() async {
        let address = "https://images.example/cover.png"
        let wire = CoverFixtureWire(routes: [address: Data(repeating: 65, count: 2048)])
        let data = await BookService.downloadImage(from: address, maximumResponseBytes: 2048,
            hostResolver: CoverFixtureResolver(), transport: NetworkPinnedHTTPTransport(connectionFactory: wire))
        #expect(data == nil)
    }

    @Test("封面下载保留 CDN 查询参数，并验证重定向后的分发域名")
    func coverFollowsPublicCDNWithQuery() async {
        let resolver = CoverFixtureResolver()
        let image = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 16)).pngData { _ in }
        let wire = CoverFixtureWire(redirect: "https://images.example/cover.png?size=200", body: image)
        let data = await BookService.downloadImage(from: "https://catalog.example/cover?id=1",
            maximumResponseBytes: image.count, hostResolver: resolver, transport: NetworkPinnedHTTPTransport(connectionFactory: wire))
        #expect(data == image)
        #expect(await wire.hosts == ["catalog.example", "images.example"])
        #expect(await wire.requestTargets == ["/cover?id=1", "/cover.png?size=200"])
        #expect(await wire.limits.allSatisfy { $0 <= 65_536 + image.count })
    }

    @Test("封面读取限制从传输层生效，到达限制的内容仍可读")
    func coverBoundsWireRead() async {
        let wire = CoverFixtureWire()
        let data = await BookService.downloadImage(from: "https://images.example/cover.png",
            maximumResponseBytes: 3, hostResolver: CoverFixtureResolver(), transport: NetworkPinnedHTTPTransport(connectionFactory: wire))
        #expect(data == nil)
        #expect(await wire.limits == [65_536 + 3])
    }

    @Test("本地网络目标在直连及重定向时都不会收到封面请求")
    func coverSkipsNonpublicDestinations() async {
        let resolver = CoverFixtureResolver()
        let wire = CoverFixtureWire(redirect: "https://intranet.example/cover.png")
        let transport = NetworkPinnedHTTPTransport(connectionFactory: wire)
        #expect(await BookService.downloadImage(from: "https://intranet.example/cover.png",
            maximumResponseBytes: 4, hostResolver: resolver, transport: transport) == nil)
        #expect(await wire.hosts.isEmpty)
        #expect(await BookService.downloadImage(from: "https://catalog.example/cover",
            maximumResponseBytes: 4, hostResolver: resolver, transport: transport) == nil)
        #expect(await wire.hosts == ["catalog.example"])
        #expect(await resolver.queriedHosts == ["intranet.example", "catalog.example", "intranet.example"])
    }
}

private actor CoverFixtureResolver: AIHostAddressResolving {
    private(set) var queriedHosts: [String] = []
    func resolve(_ host: String) async throws -> [String] {
        queriedHosts.append(host)
        return [host == "intranet.example" ? "10.0.0.12" : "93.184.216.34"]
    }
}

private actor RecordedDNS: AIHostAddressResolving {
    let addresses: [String]
    private(set) var hosts: [String] = []
    init(_ addresses: [String]) { self.addresses = addresses }
    func resolve(_ host: String) async throws -> [String] {
        hosts.append(host)
        return addresses
    }
}

@MainActor
@Suite("VPN 下的目录封面")
struct CatalogCoverVPNTests {
    @Test("官方图片在系统仅给出 VPN 虚拟地址时，使用独立核验过的公网地址取图")
    func downloadsOfficialCoverOnSyntheticDNS() async throws {
        let host = "img9.doubanio.com"
        let address = "https://img9.doubanio.com/view/subject/l/public/cover.jpg"
        let alternate = RecordedDNS(["93.184.216.34"])
        let resolver = CatalogCoverHostResolver(system: RecordedDNS(["198.18.0.4", "198.19.2.3"]), publicDNS: alternate)
        let data = UIGraphicsImageRenderer(size: CGSize(width: 18, height: 24)).pngData { _ in }
        let wire = CoverFixtureWire(routes: [address: data])
        let service = CoverFetchService(hostResolver: resolver, transport: NetworkPinnedHTTPTransport(connectionFactory: wire))
        let result = await service.lookupCover(coverImageURL: address, isbn: nil, doubanURL: nil, title: nil, author: nil)
        #expect(result == .found(data))
        #expect(await alternate.hosts == [host])
        #expect(await wire.hosts == [host])
    }

    @Test("常规解析、混合地址、私网地址和任意来源均不触发公共 DNS", arguments: [
        ("book.douban.com", ["93.184.216.34"]),
        ("book.douban.com", ["192.168.1.1"]),
        ("book.douban.com", ["198.18.0.1", "10.0.0.1"]),
        ("book.douban.com", ["198.18.0.1", "93.184.216.34"]),
        ("book.douban.com", []),
        ("custom.doubanio.com", ["198.18.0.12"]),
        ("img9.doubanio.com.example.org", ["198.18.0.12"])
    ])
    func usesSystemAnswersUnlessOnlyOfficialHostIsSynthetic(host: String, answers: [String]) async throws {
        let alternate = RecordedDNS(["93.184.216.34"])
        let resolver = CatalogCoverHostResolver(system: RecordedDNS(answers), publicDNS: alternate)
        #expect(try await resolver.resolve(host) == answers)
        #expect(await alternate.hosts.isEmpty)
    }

    @Test("备用解析结果含非公网地址时，图片下载器不会收到请求")
    func rejectsMixedAlternateAnswers() async {
        let alternate = RecordedDNS(["93.184.216.34", "10.0.0.1"])
        let resolver = CatalogCoverHostResolver(system: RecordedDNS(["198.18.2.1"]), publicDNS: alternate)
        let wire = CoverFixtureWire()
        let service = CoverFetchService(hostResolver: resolver, transport: NetworkPinnedHTTPTransport(connectionFactory: wire))
        let result = await service.lookupCover(coverImageURL: "https://img9.doubanio.com/cover.jpg",
                                               isbn: nil, doubanURL: nil, title: nil, author: nil)
        #expect(result == .unavailable(.blockedAddress))
        #expect(await wire.hosts.isEmpty)
    }
}

private actor CoverFixtureWire: AIPinnedConnectionFactory {
    let redirect: String?
    let body: Data
    let routes: [String: Data]?
    private(set) var hosts: [String] = []
    private(set) var limits: [Int] = []
    private(set) var requestTargets: [String] = []

    init(redirect: String? = nil, routes: [String: Data]? = nil, body: Data = Data([1, 2, 3, 4])) {
        self.body = body
        self.redirect = redirect
        self.routes = routes
    }

    func exchange(requestData: Data, connectingTo address: String, serverName: String, port: UInt16,
                  timeout: TimeInterval, maximumWireBytes: Int) async throws -> Data {
        hosts.append(serverName)
        limits.append(maximumWireBytes)
        let parts = String(decoding: requestData, as: UTF8.self).split(separator: " ", maxSplits: 2)
        requestTargets.append(String(parts[1]))
        if let routes {
            let target = "https://" + serverName + String(parts[1])
            guard let body = routes[target] else {
                return Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".utf8)
            }
            var response = Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
            response.append(body)
            return response
        }
        if serverName == "catalog.example", let redirect {
            return Data(("HTTP/1.1 302 Found\r\nLocation: " + redirect + "\r\nContent-Length: 0\r\n\r\n").utf8)
        }
        var data = Data("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        data.append(body)
        return data
    }
}

@Suite("封面来源和图书版本")
@MainActor
struct CatalogCoverIdentityTests {
    private let isbn = "9780306406157"
    private let wrongISBN = "9780131103627"
    private let rightImage = "https://img3.doubanio.com/right.png"
    private let wrongImage = "https://img3.doubanio.com/wrong.png"
    private let search = "https://book.douban.com/j/subject_suggest?q=Atlas"

    private func cover(width: CGFloat) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: 48), format: format)
        return renderer.pngData { $0.fill(CGRect(x: 0, y: 0, width: width, height: 48)) }
    }

    private func page(isbn: String, image: String) -> Data {
        Data("""
        <meta property="og:image" content="\(image)">
        <span property="v:itemreviewed">Atlas</span><div id="info">
        <span class="pl">作者:</span><a>Chen</a><br>
        <span class="pl">ISBN:</span>\(isbn)<br></div>
        """.utf8)
    }

    private func fixture(_ routes: [String: Data]) -> (CoverFetchService, CoverFixtureWire) {
        let wire = CoverFixtureWire(routes: routes)
        return (CoverFetchService(hostResolver: CoverFixtureResolver(),
                                  transport: NetworkPinnedHTTPTransport(connectionFactory: wire), waitForDouban: {}), wire)
    }

    @Test("解析被拒时告知封面来源无法访问，即使其他来源没有封面")
    func reportsBlockedCoverSource() async {
        let service = CoverFetchService(hostResolver: CatalogStatusResolver(), transport: CatalogStatusTransport(),
                                        waitForDouban: {})
        let result = await service.lookupCover(coverImageURL: rightImage, isbn: isbn, doubanURL: nil,
                                               title: "Atlas", author: "Chen")
        #expect(result == .unavailable(.blockedAddress))
    }

    @Test("目录拒绝访问、网络故障与明确无图分别返回", arguments: [403, 429, 504, 404, 410, -1])
    func explainsCatalogResponse(status: Int) async {
        let service = CoverFetchService(hostResolver: CoverFixtureResolver(),
                                        transport: CatalogStatusTransport(status: status), waitForDouban: {})
        let result = await service.lookupCover(coverImageURL: nil, isbn: isbn, doubanURL: nil,
                                               title: "Atlas", author: "Chen")
        switch status {
        case 403, 429: #expect(result == .unavailable(.sourceRestricted))
        case 404, 410: #expect(result == .noVerifiedCover)
        default: #expect(result == .unavailable(.network))
        }
    }

    @Test("后续目录提供了封面时采用图片，先前的来源失败不遮盖结果")
    func successAfterBlockedCoverSource() async {
        let expected = cover(width: 30)
        let openLibrary = "https://covers.openlibrary.org/b/isbn/\(isbn)-L.jpg?default=false"
        let wire = CoverFixtureWire(routes: [openLibrary: expected])
        let service = CoverFetchService(hostResolver: CatalogStatusResolver(),
                                        transport: NetworkPinnedHTTPTransport(connectionFactory: wire), waitForDouban: {})
        let result = await service.lookupCover(coverImageURL: rightImage, isbn: isbn, doubanURL: nil,
                                               title: "Atlas", author: "Chen")
        #expect(result == .found(expected))
    }

    @Test("已有豆瓣页面是另一版时，改用 ISBN 对应的新页面封面")
    func doubanChecksEdition() async {
        let storedPage = "https://book.douban.com/subject/42/"
        let right = cover(width: 32)
        let (service, wire) = fixture([
            storedPage: page(isbn: wrongISBN, image: wrongImage),
            "https://book.douban.com/isbn/\(isbn)/": page(isbn: isbn, image: rightImage),
            wrongImage: cover(width: 40), rightImage: right
        ])
        let result = await service.fetchCoverThrottled(coverImageURL: nil, isbn: isbn, doubanURL: storedPage,
                                                       title: "Atlas", author: "Chen")
        #expect(result == right)
        #expect(await !wire.requestTargets.contains("/wrong.png"))
    }

    @Test("豆瓣页缺少本版封面且已有直链返回网页时，回退到 Open Library 精确书号")
    func unfinishedPagesFallbackToISBNCover() async {
        let badDirect = "https://img3.doubanio.com/unavailable.jpg"
        let doubanISBN = "https://book.douban.com/isbn/\(isbn)/"
        let html = Data(("<html>" + String(repeating: "catalog unavailable", count: 150) + "</html>").utf8)
        let expected = cover(width: 34)
        let (service, wire) = fixture([
            badDirect: html, doubanISBN: page(isbn: isbn, image: badDirect),
            "https://covers.openlibrary.org/b/isbn/\(isbn)-L.jpg?default=false": expected
        ])
        let result = await service.fetchCoverThrottled(coverImageURL: badDirect, isbn: isbn, doubanURL: doubanISBN,
                                                       title: "Atlas", author: "Chen")
        #expect(result == expected)
        #expect(await wire.requestTargets.filter { $0 == "/unavailable.jpg" }.count == 1)
        #expect(await wire.requestTargets.filter { $0 == "/isbn/\(isbn)/" }.count == 1)
        #expect(await !wire.requestTargets.contains("/j/subject_suggest?q=Atlas"))
    }

    @Test("能取到当当目录已核验的图片 CDN 直链")
    func dangdangCatalogImage() async {
        let imageURL = "https://img3m1.ddimg.cn/1/2/catalog-cover.png"
        let expected = cover(width: 37)
        let (service, wire) = fixture([imageURL: expected])
        let result = await service.fetchCoverThrottled(coverImageURL: imageURL, isbn: isbn, doubanURL: nil,
                                                       title: "Atlas", author: "Chen")
        #expect(result == expected)
        #expect(await wire.hosts == ["img3m1.ddimg.cn"])
        #expect(!CoverImageDomainPolicy.isAllowed("https://ddimg.cn.example/cover"))
    }

    @Test("已有豆瓣页面已证实该版本但封面无效时，直接试下一目录")
    func verifiedPageDoesNotRepeatISBNRedirect() async {
        let subject = "https://book.douban.com/subject/41/"
        let expected = cover(width: 25)
        let (service, wire) = fixture([
            subject: page(isbn: isbn, image: wrongImage),
            wrongImage: cover(width: 1),
            "https://covers.openlibrary.org/b/isbn/\(isbn)-L.jpg?default=false": expected
        ])
        let result = await service.fetchCoverThrottled(coverImageURL: nil, isbn: isbn, doubanURL: subject,
                                                       title: "Atlas", author: "Chen")
        #expect(result == expected)
        #expect(await wire.requestTargets == ["/subject/41/", "/wrong.png", "/b/isbn/\(isbn)-L.jpg?default=false"])
    }

    @Test("同名同作者的不同版封面无法用 ISBN 区分时跳过")
    func ambiguousEdition() async throws {
        let suggestions = [wrongImage, rightImage].map { ["type": "b", "title": "Atlas", "author_name": "Chen", "pic": $0] }
        let (service, wire) = fixture([search: try JSONEncoder().encode(suggestions), wrongImage: cover(width: 36)])
        #expect(await service.fetchCoverFromDoubanSearch(title: "Atlas", author: "Chen") == nil)
        #expect(await wire.requestTargets == ["/j/subject_suggest?q=Atlas"])
    }

    @Test("停止正在排队或请求目录页的补全，无需等其他下载或服务超时", arguments: [true, false])
    func cancelLookup(queued: Bool) async throws {
        let transport = SlowCatalogTransport()
        let service = CoverFetchService(hostResolver: CoverFixtureResolver(), transport: transport, waitForDouban: {})
        let blockers = (0..<(queued ? 3 : 0)).map { index in
            Task { await service.fetchCoverThrottled(coverImageURL: "https://img3.doubanio.com/queue-\(index).png",
                                                     isbn: nil, doubanURL: nil, title: nil, author: nil) }
        }
        defer { blockers.forEach { $0.cancel() } }
        let request = Task {
            if queued {
                for _ in 0..<1000 where await transport.started < 3 { try? await Task.sleep(for: .milliseconds(10)) }
            }
            return await service.lookupCover(coverImageURL: nil, isbn: nil, doubanURL: "https://book.douban.com/subject/41/",
                                             title: "Atlas", author: "Chen")
        }
        let expectedStarts = queued ? 3 : 1
        for _ in 0..<1000 where await transport.started < expectedStarts { try await Task.sleep(for: .milliseconds(10)) }
        try #require(await transport.started == expectedStarts)
        try await Task.sleep(for: .milliseconds(50))
        let stop = ContinuousClock.now
        request.cancel()
        #expect(await request.value == .cancelled)
        #expect(stop.duration(to: .now) < .seconds(1))
        #expect(await transport.started == expectedStarts)
    }

    @Test("无 ISBN 时跳过同名错作者、部分匹配和非书籍建议", arguments: [false, true])
    func titleSearchSkipsOtherBooks(includeMatch: Bool) async throws {
        var suggestions = [
            ["type": "b", "title": "Atlas", "author_name": "Clark", "pic": wrongImage],
            ["type": "b", "title": "Atlas II", "author_name": "Chen", "pic": wrongImage],
            ["type": "a", "title": "Atlas", "author_name": "Chen", "pic": wrongImage]
        ]
        if includeMatch { suggestions.append(["type": "b", "title": "Atlas", "author_name": "Chen", "pic": rightImage]) }
        let expected = cover(width: 27)
        let (service, wire) = fixture([search: try JSONEncoder().encode(suggestions),
                                       wrongImage: cover(width: 38), rightImage: expected])
        let result = await service.fetchCoverThrottled(coverImageURL: nil, isbn: nil, doubanURL: nil,
                                                       title: "Atlas", author: "Chen")
        #expect(result == (includeMatch ? expected : nil))
        #expect(await !wire.requestTargets.contains("/wrong.png"))
    }
}

private actor SlowCatalogTransport: AIPinnedHTTPTransport {
    private(set) var started = 0
    func data(for request: URLRequest, connectingTo address: String, serverName: String,
              port: UInt16, maximumResponseBytes: Int) async throws -> (Data, HTTPURLResponse) {
        started += 1
        // 保持请求挂起，直到测试明确取消；不与真机并行测试争抢超时时间。
        try await Task.sleep(for: .seconds(60))
        throw URLError(.timedOut)
    }
}

private struct CatalogStatusResolver: AIHostAddressResolving {
    func resolve(_ host: String) async throws -> [String] {
        // 第一站解析到文档保留地址，交给正式的 DNS 地址校验决定结果。
        [host == "img3.doubanio.com" ? "192.0.2.14" : "93.184.216.34"]
    }
}

private struct CatalogStatusTransport: AIPinnedHTTPTransport {
    var status = 404

    func data(for request: URLRequest, connectingTo address: String, serverName: String,
              port: UInt16, maximumResponseBytes: Int) async throws -> (Data, HTTPURLResponse) {
        guard status != -1 else { throw URLError(.timedOut) }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data(), response)
    }
}
