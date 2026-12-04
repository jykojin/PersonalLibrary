import Foundation
import CoreFoundation
import Testing
@testable import PersonalLibrary

@Suite("Dangdang Lookup Tests")
struct DangdangLookupTests {
    @Test("豆瓣未收录时扫码查询从当当取得来源 ISBN 和书名作者")
    func scanLookupFallsBackToDangdang() async throws {
        let service = ISBNLookupService(httpClient: DangdangFixtureHTTPClient())
        let result = try await service.lookup(isbn: "9787503946882")

        #expect(result?.title == "一百个人的十年")
        #expect(result?.author == "冯骥才")
        #expect(result?.isbn == "9787503946882")
        #expect(result?.isbnIsSourceVerified == true)
        #expect(result?.price == "人民币49.80元")
    }

    @Test("普通补全复用当当结果且不覆盖用户已有出版社")
    func enrichmentUsesDangdangWithoutOverwritingExistingFields() async {
        let coordinator = EnrichmentCoordinator(
            metadataLookup: SequentialBookMetadataLookup.live(service: ISBNLookupService(httpClient: DangdangFixtureHTTPClient())),
            aiEnricher: nil
        )
        let draft = BookDraft(title: "一百个人的十年", author: "冯骥才", isbn: "9787503946882", publisher: "用户填写的出版社")
        let outcome = await coordinator.enrich(draft, mode: .full, localAuthorDescription: nil)

        #expect(outcome.draft.publisher == "用户填写的出版社")
        #expect(outcome.draft.totalPages == 339)
        #expect(outcome.draft.price == "人民币49.80元")
        #expect(outcome.sourceReports.contains { $0.source.rawValue == "当当" && $0.status == .found })
    }

    @Test("解球II桌面访问失败时使用移动原页并过滤默认出版字段")
    func scanLookupUsesMobileDetails() async throws {
        let result = try await ISBNLookupService(httpClient: DangdangMobileFixtureHTTPClient())
            .lookup(isbn: "9787547878620")

        #expect(result?.title == "解球II：伊斯灵顿战术室")
        #expect(result?.author == "蔡惠强")
        #expect(result?.isbn == "9787547878620")
        #expect(result?.isbnIsSourceVerified == true)
        #expect(result?.publishDate == nil)
        #expect(result?.totalPages == nil)
        #expect(result?.bookDescription?.contains("阿森纳") == true)
    }

    @Test("当当来源 ISBN 冲突或缺失时不能用查询号码自证", arguments: ["9787547878620", ""])
    func rejectsUnverifiedISBN(sourceISBN: String) async throws {
        var client = DangdangFixtureHTTPClient()
        client.productOverride = DangdangFixtureHTTPClient.productHTML.replacingOccurrences(of: "9787503946882", with: sourceISBN)
        let result = try await ISBNLookupService(httpClient: client).lookup(isbn: "9787503946882")
        #expect(result == nil)
    }

    @Test("当当 GB18030 原页正确解码中文字段")
    func decodesGB18030() async throws {
        var client = DangdangFixtureHTTPClient()
        client.useGB18030 = true
        let result = try await ISBNLookupService(httpClient: client).lookup(isbn: "9787503946882")
        #expect(result?.title == "一百个人的十年")
        #expect(result?.publisher == "文化艺术出版社")
    }

    @Test("当当优先采用自营资料且不把第三方价格或促售价当定价")
    func prefersSelfOperatedProduct() async throws {
        var client = DangdangFixtureHTTPClient()
        client.searchOverride = #"<li id="p12345678901"></li><li id="p29326514"></li>"#
        client.thirdPartyHTML = DangdangFixtureHTTPClient.productHTML
            .replacingOccurrences(of: "当当自营", with: "第三方店铺")
            .replacingOccurrences(of: "49.80", with: "68.00")
        let result = try await ISBNLookupService(httpClient: client).lookup(isbn: "9787503946882")
        #expect(result?.price == "人民币49.80元")
    }

    @Test("没有 ISBN 时可按书名作者从当当补空值")
    func searchesByTitleAndAuthor() async {
        let draft = BookDraft(title: "一百个人的十年", author: "冯骥才")
        let result = await ISBNMetadataSourceAdapter(source: .dangdang, service: ISBNLookupService(httpClient: DangdangFixtureHTTPClient()))
            .lookup(draft: draft, missingFields: [.publisher, .price])
        #expect(result.status == .found)
        #expect(result.candidate?.publisher == "文化艺术出版社")
    }

    @Test("豆瓣临时网络失败后扫码仍可从当当取得书目")
    func sourceFailureDoesNotStopFallback() async throws {
        var client = DangdangFixtureHTTPClient()
        client.doubanError = URLError(.timedOut)
        let result = try await ISBNLookupService(httpClient: client).lookup(isbn: "9787503946882")
        #expect(result?.title == "一百个人的十年")
    }

    @Test("当当身份校验不接受同 ISBN 的冲突书名或作者", arguments: [true, false])
    func rejectsConflictingIdentity(wrongTitle: Bool) async {
        var client = DangdangFixtureHTTPClient()
        client.productOverride = DangdangFixtureHTTPClient.productHTML.replacingOccurrences(
            of: wrongTitle ? "一百个人的十年" : "冯骥才", with: "其他书籍或作者"
        )
        let draft = BookDraft(title: "一百个人的十年", author: "冯骥才", isbn: "9787503946882")
        let result = await ISBNMetadataSourceAdapter(source: .dangdang, service: ISBNLookupService(httpClient: client))
            .lookup(draft: draft, missingFields: [.publisher])
        #expect(result.candidate == nil)
    }

    @Test("当当默认日期页数及非法定价留空，仍保留合法书目")
    func rejectsPlaceholderFields() async throws {
        var client = DangdangFixtureHTTPClient()
        client.productOverride = DangdangFixtureHTTPClient.productHTML
            .replacingOccurrences(of: "2014年06月", with: "1970-01-01")
            .replacingOccurrences(of: "页数：339", with: "页数：1")
            .replacingOccurrences(of: "49.80", with: "NaN")
        let result = try await ISBNLookupService(httpClient: client).lookup(isbn: "9787503946882")
        #expect(result?.title == "一百个人的十年")
        #expect(result?.publishDate == nil)
        #expect(result?.totalPages == nil)
        #expect(result?.price == nil)
    }

    @Test("译者角色不混入作者，实体编码可正确读取")
    func extractsTranslatorSeparately() async throws {
        var client = DangdangFixtureHTTPClient()
        client.productOverride = DangdangFixtureHTTPClient.productHTML.replacingOccurrences(
            of: "作者:<a>冯骥才</a>", with: "作者:<a>&#20911;骥才</a> 著；<a>译者甲</a> 译"
        )
        let result = try await ISBNLookupService(httpClient: client).lookup(isbn: "9787503946882")
        #expect(result?.author == "冯骥才")
        #expect(result?.translator == "译者甲")
    }

    @Test("取消扫码查询不会继续向其他来源请求")
    func propagatesCancellation() async {
        do {
            _ = try await ISBNLookupService(httpClient: CancellingDangdangHTTPClient()).lookup(isbn: "9787503946882")
            Issue.record("取消应传播到调用者")
        } catch is CancellationError {
        } catch { Issue.record("应返回取消，而非 \(error)") }
    }

    @Test("多个自营商品的出版日期和页数冲突时留空")
    func clearsConflictingSelfOperatedFields() async throws {
        var client = DangdangFixtureHTTPClient()
        client.searchOverride = #"<li id="p29326514"></li><li id="p30109320"></li>"#
        client.productPages["/30109320.html"] = DangdangFixtureHTTPClient.productHTML
            .replacingOccurrences(of: "2014年06月", with: "2021年07月")
            .replacingOccurrences(of: "页数：339", with: "页数：356")
        let result = try await ISBNLookupService(httpClient: client).lookup(isbn: "9787503946882")
        #expect(result?.title == "一百个人的十年")
        #expect(result?.publishDate == nil)
        #expect(result?.totalPages == nil)
        #expect(result?.price == "人民币49.80元")
    }

    @Test("桌面访问失败且移动回退无有效书目时保留访问错误", arguments: [404, 200])
    func preservesDesktopFailureWhenMobileFallbackFails(mobileStatus: Int) async {
        var client = DangdangFixtureHTTPClient()
        client.productOverride = "CF_APP_WAF"
        client.mobileStatus = mobileStatus
        client.mobileOverride = "<html>没有有效商品详情</html>"
        let draft = BookDraft(title: "", author: "", isbn: "9787503946882")
        let result = await ISBNMetadataSourceAdapter(source: .dangdang, service: ISBNLookupService(httpClient: client))
            .lookup(draft: draft, missingFields: [.title])
        if case .retryableFailure = result.status {} else {
            Issue.record("访问失败不应被显示为 \(result.status)")
        }
    }

    @Test("商品简介中推荐的其他书籍 ISBN 不能成为当前商品凭据")
    func ignoresISBNOfRecommendedBook() async throws {
        var client = DangdangFixtureHTTPClient()
        client.productOverride = "<html>无桌面商品详情</html>"
        client.mobileOverride = """
        <p class="apmd"><strong><a>解球II：伊斯灵顿战术室 9787547878620</a></strong></p>
        <div class="apmd"><p>作者: 蔡惠强</p><p>出版社: 上海科学技术出版社</p><p>ISBN: </p></div>
        <div class="apmd"><strong>简介</strong><p>推荐第一册：ISBN: 9787547844953</p></div>
        """
        let result = try await ISBNLookupService(httpClient: client).lookup(isbn: "9787547844953")
        #expect(result == nil)
    }

    @Test("合法商品正文包含安全验证字样时不误判为验证页")
    func verificationWordsInBookContentAreAllowed() async throws {
        var client = DangdangFixtureHTTPClient()
        client.productOverride = DangdangFixtureHTTPClient.productHTML + "<div id=\"content\"><p>这是合法正文，提到安全验证。</p></div>"
        let result = try await ISBNLookupService(httpClient: client).lookup(isbn: "9787503946882")
        #expect(result?.title == "一百个人的十年")
        #expect(result?.bookDescription?.contains("安全验证") == true)
    }

    @Test("移动详情 ISBN 为无时不能抹去桌面访问失败")
    func invalidMobileISBNDoesNotClearDesktopFailure() async {
        var client = DangdangFixtureHTTPClient()
        client.productOverride = "CF_APP_WAF"
        client.mobileOverride = """
        <p class="apmd"><strong><a>一百个人的十年</a></strong></p>
        <div class="apmd"><p>作者: 冯骥才</p><p>出版社: 文化艺术出版社</p><p>ISBN: 无</p></div>
        """
        let draft = BookDraft(title: "", author: "", isbn: "9787503946882")
        let result = await ISBNMetadataSourceAdapter(source: .dangdang, service: ISBNLookupService(httpClient: client))
            .lookup(draft: draft, missingFields: [.title])
        if case .retryableFailure = result.status {} else { Issue.record("应保留桌面访问错误，实际为 \(result.status)") }
    }
}

private struct DangdangFixtureHTTPClient: HTTPDataClient {
    var productOverride: String?
    var searchOverride: String?
    var thirdPartyHTML: String?
    var doubanError: URLError?
    var useGB18030 = false
    var productPages: [String: String] = [:]
    var mobileOverride: String?
    var mobileStatus = 200

    static let productHTML = """
    <div class="name_info"><h1 title="一百个人的十年">一百个人的十年</h1></div>
    <div class="messbox_info">
    <span id="author">作者:<a>冯骥才</a></span>
    <span dd_name="出版社">出版社:<a>文化艺术出版社</a></span>
    <span>出版时间:2014年06月</span></div>
    <div id="detail_describe"><ul class="key clearfix">
    <li>国际标准书号ISBN：9787503946882</li><li>页数：339</li></ul></div>
    <span class="shop-name dang_red">当当自营</span>
    <span id="original-price-text">定价</span><p id="original-price">¥49.80</p>
    <p id="dd-price">¥12.00</p>
    """

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        if url.host == "book.douban.com", let doubanError { throw doubanError }
        let body: String
        let status: Int
        switch url.host {
        case "search.dangdang.com":
            status = 200
            body = searchOverride ?? """
            <li ddt-pit="1" class="line1" id="p29326514">
            <a class="pic" href="//product.dangdang.com/29326514.html">一百个人的十年</a>
            </li>
            """
        case "product.dangdang.com":
            status = 200
            body = productPages[url.path] ?? (url.path == "/12345678901.html" ? (thirdPartyHTML ?? Self.productHTML) : (productOverride ?? Self.productHTML))
        case "m.dangdang.com":
            status = mobileOverride == nil ? 404 : mobileStatus
            body = mobileOverride ?? ""
        case "openlibrary.org": status = 200; body = "{}"
        case "www.googleapis.com": status = 200; body = #"{"items":[]}"#
        default: status = 404; body = ""
        }
        let encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        let data = useGB18030 ? body.data(using: encoding)! : Data(body.utf8)
        return (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

private struct DangdangMobileFixtureHTTPClient: HTTPDataClient {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url!
        let body: String
        switch url.host {
        case "search.dangdang.com":
            body = #"<li id="p12396432034"><a href="//product.dangdang.com/12396432034.html">解球II</a></li>"#
        case "product.dangdang.com": body = "CF_APP_WAF"
        case "m.dangdang.com":
            if URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "ac" && $0.value == "content" }) == true {
                body = """
                <title>解球II：伊斯灵顿战术室【正版图书】 9787547878620-图书-手机当当网</title>
                <strong>简介</strong><div>本书以阿森纳2022—2026赛季的争冠征程为线索，解析球队的战术演进。</div>
                """
            } else {
                body = """
                <p class="apmd"><strong><a>解球II：伊斯灵顿战术室【正版图书】 9787547878620</a></strong></p>
                <div class="apmd"><p>作者: 蔡惠强</p><p>出版社: <a>上海科学技术出版社</a></p>
                <p>出版时间: 1970-01-01</p><p>ISBN: </p><p>页数: 1</p>
                <p>定价: <span class="fcdelete">88.00</span> 当当价:88.00</p></div>
                """
            }
        case "openlibrary.org": body = "{}"
        case "www.googleapis.com": body = #"{"items":[]}"#
        default: body = ""
        }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: body.isEmpty ? 404 : 200, httpVersion: nil, headerFields: nil)!)
    }
}

private struct CancellingDangdangHTTPClient: HTTPDataClient {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        throw CancellationError()
    }
}
