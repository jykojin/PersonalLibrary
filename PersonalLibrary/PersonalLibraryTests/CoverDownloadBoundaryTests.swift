import Foundation
import Testing
@testable import PersonalLibrary

extension ExternalBoundaryTests {
    @Test("封面下载保留 CDN 查询参数，并验证重定向后的分发域名")
    func coverFollowsPublicCDNWithQuery() async {
        let resolver = CoverFixtureResolver()
        let wire = CoverFixtureWire(redirect: "https://images.example/cover.png?size=200")
        let data = await BookService.downloadImage(from: "https://catalog.example/cover?id=1",
            maximumResponseBytes: 4, hostResolver: resolver, transport: NetworkPinnedHTTPTransport(connectionFactory: wire))
        #expect(data == Data([1, 2, 3, 4]))
        #expect(await wire.hosts == ["catalog.example", "images.example"])
        #expect(await wire.requestTargets == ["/cover?id=1", "/cover.png?size=200"])
        #expect(await wire.limits.allSatisfy { $0 <= 65_536 + 4 })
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

private actor CoverFixtureWire: AIPinnedConnectionFactory {
    let redirect: String?
    private(set) var hosts: [String] = []
    private(set) var limits: [Int] = []
    private(set) var requestTargets: [String] = []

    init(redirect: String? = nil) { self.redirect = redirect }

    func exchange(requestData: Data, connectingTo address: String, serverName: String, port: UInt16,
                  timeout: TimeInterval, maximumWireBytes: Int) async throws -> Data {
        hosts.append(serverName)
        limits.append(maximumWireBytes)
        let parts = String(decoding: requestData, as: UTF8.self).split(separator: " ", maxSplits: 2)
        requestTargets.append(String(parts[1]))
        if serverName == "catalog.example", let redirect {
            return Data(("HTTP/1.1 302 Found\r\nLocation: " + redirect + "\r\nContent-Length: 0\r\n\r\n").utf8)
        }
        var data = Data("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n".utf8)
        data.append(contentsOf: [1, 2, 3, 4])
        return data
    }
}
