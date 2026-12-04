import Foundation
import CoreFoundation

/// 搜索只提供候选；采用值来自同商品详情，ISBN 不从请求回填。
struct DangdangLookupService: Sendable {
    let httpClient: any HTTPDataClient

    func lookup(isbn: String? = nil, title: String = "", author: String = "") async throws -> ISBNLookupResult? {
        let cleanISBN = (isbn ?? "").replacingOccurrences(of: "[^0-9Xx]", with: "", options: .regularExpression).uppercased()
        let hasISBN = BookIdentityMatcher.hasValidISBN(cleanISBN)
        let query = hasISBN ? cleanISBN : String((title + " " + author).trimmingCharacters(in: .whitespacesAndNewlines).prefix(512))
        guard !query.isEmpty else { return nil }
        var search = URLComponents(string: "https://search.dangdang.com/")!
        search.queryItems = [URLQueryItem(name: "key", value: query)]
        guard let html = try await fetch(search.url!) else { return nil }
        let ids = DangdangBookPage.captures(#"<li\b[^>]*\bid=["']p([0-9]{1,15})["']"#, in: html)
        var seen = Set<String>()
        var candidates: [(String, DangdangBookPage)] = []
        var lastError: Error?
        for id in ids.filter({ seen.insert($0).inserted }).prefix(5) {
            try Task.checkCancellation()
            do {
                guard let page = try await bookPage(id: id), BookIdentityMatcher.hasValidISBN(page.result.isbn) else { continue }
                if hasISBN && !BookIdentityMatcher.isbnMatches(cleanISBN, page.result.isbn) { continue }
                if !title.isEmpty && !BookIdentityMatcher.matches(
                    requestedTitle: title, requestedAuthor: author, requestedISBN: hasISBN ? cleanISBN : nil,
                    candidateTitle: page.result.title, candidateAuthor: page.result.author,
                    candidateISBN: page.result.isbn, titleMatchPolicy: .explicitSubtitleWithISBN
                ) { continue }
                candidates.append((id, page))
            } catch is CancellationError { throw CancellationError() }
            catch { lastError = error }
        }
        let selfOperated = candidates.filter { $0.1.isSelfOperated }
        let preferred = selfOperated.isEmpty ? candidates : selfOperated
        if let (id, page) = preferred.first {
            var result = page.result
            // 在优先证据级内处理冲突；第三方资料不否决自营原页。
            let dates = Set(preferred.compactMap { $0.1.result.publishDate.flatMap(PublicationDateParser.parse).map { PublicationDateParser.format($0) } })
            let pages = Set(preferred.compactMap { $0.1.result.totalPages })
            if dates.count > 1 { result.publishDate = nil }
            if pages.count > 1 { result.totalPages = nil }
            return try await withDescription(result, id: id)
        }
        if let lastError { throw lastError }
        return nil
    }

    private func bookPage(id: String) async throws -> DangdangBookPage? {
        var desktopError: Error?
        do {
            if let html = try await fetch(URL(string: "https://product.dangdang.com/\(id).html")!),
               let page = DangdangBookPage.parse(html) { return page }
        } catch is CancellationError { throw CancellationError() }
        catch {
            desktopError = error
            // 桌面验证页/连接失败可尝试同商品的移动详情，仍使用固定 HTTPS 目标。
        }
        do {
            if let html = try await fetch(mobileURL(id: id, action: "more")),
               let page = DangdangBookPage.parse(html) { return page }
        } catch is CancellationError { throw CancellationError() }
        catch { throw desktopError ?? error }
        if let desktopError { throw desktopError }
        return nil
    }

    private func withDescription(_ original: ISBNLookupResult, id: String) async throws -> ISBNLookupResult {
        guard original.bookDescription == nil else { return original }
        var result = original
        do {
            if let html = try await fetch(mobileURL(id: id, action: "content")),
               let pageTitle = DangdangBookPage.capture(#"<title>(.*?)</title>"#, in: html)?.cleanedDangdangText,
               let canonicalTitle = DangdangBookPage.cleanTitle(pageTitle.replacingOccurrences(of: "-图书-手机当当网", with: ""), isbn: original.isbn),
               BookTextNormalizer.normalizedTitle(canonicalTitle) == BookTextNormalizer.normalizedTitle(original.title),
               let content = DangdangBookPage.capture(#"<strong>\s*简介\s*</strong>\s*<div[^>]*>(.*?)</div>"#, in: html) {
                result.bookDescription = content.cleanedDangdangText
            }
        } catch is CancellationError { throw CancellationError() }
        catch { /* 简介失败不丢弃已核实的基础字段。 */ }
        return result
    }

    private func mobileURL(id: String, action: String) -> URL {
        var url = URLComponents(string: "https://m.dangdang.com/product.php")!
        url.queryItems = [URLQueryItem(name: "pid", value: id), URLQueryItem(name: "ac", value: action), URLQueryItem(name: "cat", value: "book")]
        return url.url!
    }

    private func fetch(_ url: URL) async throws -> String? {
        try Task.checkCancellation()
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await httpClient.data(for: request)
        try Task.checkCancellation()
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if response.statusCode == 404 { return nil }
        guard response.statusCode == 200 else { throw URLError(.badServerResponse) }
        guard data.count <= 5_000_000 else { throw HTTPDataClientError.responseTooLarge }
        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: gb18030) else { throw URLError(.cannotDecodeContentData) }
        let pageTitle = DangdangBookPage.capture(#"<title>(.*?)</title>"#, in: html)?.cleanedDangdangText
        guard !html.contains("CF_APP_WAF"), pageTitle != "访问验证", pageTitle != "安全验证" else { throw URLError(.cannotParseResponse) }
        return html
    }
}

private struct DangdangBookPage {
    var result: ISBNLookupResult
    let isSelfOperated: Bool

    static func parse(_ html: String) -> DangdangBookPage? {
        let desktopName = capture(#"<div\b[^>]*class=["']name_info["'][^>]*>.*?<h1\b[^>]*>(.*?)</h1>"#, in: html)
        let mobileName = capture(#"<p\b[^>]*>\s*<strong>\s*<a\b[^>]*>(.*?)</a>\s*</strong>"#, in: html)
        guard let rawName = (desktopName ?? mobileName)?.cleanedDangdangText else { return nil }
        let isMobile = desktopName == nil
        let mobileInfo = capture(#"<div\b[^>]*class=["']apmd["'][^>]*>\s*(<p\b[^>]*>\s*作者\s*[:：].*?)</div>"#, in: html) ?? ""
        let desktopInfo = capture(#"<div\b[^>]*class=["']messbox_info["'][^>]*>(.*?)</div>"#, in: html) ?? ""
        let info = isMobile ? mobileInfo : desktopInfo
        let details = isMobile ? mobileInfo : (section("detail_describe", in: html) ?? "")
        let cells = captures(isMobile ? #"<p\b[^>]*>(.*?)</p>"# : #"<li\b[^>]*>(.*?)</li>"#, in: details)
        let fieldISBN = detailValue("国际标准书号ISBN|ISBN", cells: cells)
            .flatMap { BookIdentityMatcher.hasValidISBN($0) ? $0 : nil }
        let titleISBN = isMobile ? capture(#"(?<![0-9Xx])([0-9]{13}|[0-9]{9}[0-9Xx])(?![0-9Xx])"#, in: rawName) : nil
        if let fieldISBN, let titleISBN, !BookIdentityMatcher.isbnMatches(fieldISBN, titleISBN) { return nil }
        guard let isbn = fieldISBN ?? titleISBN,
              BookIdentityMatcher.hasValidISBN(isbn),
              let name = cleanTitle(rawName, isbn: isbn) else { return nil }
        let authorArea = capture(#"<span\b[^>]*id=["']author["'][^>]*>(.*?)</span>"#, in: info)
            ?? capture(#"<p\b[^>]*>\s*作者\s*[:：](.*?)</p>"#, in: info) ?? ""
        let nameRegex = try! NSRegularExpression(pattern: #"<a\b[^>]*>(.*?)</a>\s*([^<]*)"#, options: .dotMatchesLineSeparators)
        var names: [String] = []
        var translators: [String] = []
        for match in nameRegex.matches(in: authorArea, range: NSRange(authorArea.startIndex..., in: authorArea)) {
            guard let nameRange = Range(match.range(at: 1), in: authorArea),
                  let roleRange = Range(match.range(at: 2), in: authorArea),
                  let name = String(authorArea[nameRange]).cleanedDangdangText else { continue }
            if authorArea[roleRange].contains("译") { translators.append(name) }
            else { names.append(name) }
        }
        let plainAuthor = authorArea.cleanedDangdangText?.replacingOccurrences(of: #"^作者\s*[:：]\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\s+(?:著|编著|主编|编)$"#, with: "", options: .regularExpression)
        let author = names.isEmpty ? (plainAuthor ?? "未知作者") : names.joined(separator: ", ")
        let publisherArea = capture(#"<span\b[^>]*dd_name=["']出版社["'][^>]*>(.*?)</span>"#, in: info)
            ?? capture(#"<p\b[^>]*>\s*出版社\s*[:：](.*?)</p>"#, in: info)
        let publisher = publisherArea?.cleanedDangdangText?.replacingOccurrences(of: #"^出版社\s*[:：]\s*"#, with: "", options: .regularExpression)
        let isSelfOperated = capture(#"<span\b[^>]*class=["'][^"']*shop-name[^"']*["'][^>]*>(.*?)</span>"#, in: html)?.cleanedDangdangText == "当当自营"
        let date = capture(#"出版时间\s*[:：]\s*([^<]+)"#, in: info)?.cleanedDangdangText
        let pageCount = detailValue(#"页\s*数"#, cells: cells).flatMap { capture(#"^([0-9]+)(?:页)?$"#, in: $0) }.flatMap(Int.init)
        let priceText = capture(#"<[^>]+\bid=["']original-price["'][^>]*>(.*?)</[^>]+>"#, in: html)?.cleanedDangdangText?
            .replacingOccurrences(of: "[¥￥, ]", with: "", options: .regularExpression)
        var price: String?
        if isSelfOperated, let priceText, let value = Double(priceText), value > 0, value.isFinite {
            price = String(format: "人民币%.2f元", locale: Locale(identifier: "en_US_POSIX"), value)
        }
        let image = capture(#"<img\b[^>]*id=["']largePic["'][^>]*src=["']([^"']+)"#, in: html)
            ?? capture(#"<img\b[^>]*src=["']([^"']+)["'][^>]*id=["']largePic["']"#, in: html)
        var cover: String?
        if let image, var url = URLComponents(string: image.hasPrefix("//") ? "https:" + image : image),
           ["http", "https"].contains(url.scheme ?? ""), let host = url.host?.lowercased(),
           host.hasSuffix(".ddimg.cn") || host.hasSuffix(".dangdang.com") {
            url.scheme = "https"
            cover = url.url?.absoluteString
        }
        return DangdangBookPage(result: ISBNLookupResult(
            title: name, author: author, publisher: publisher,
            publishDate: date.flatMap { PublicationDateParser.parse($0) == nil || $0 == "1970-01-01" ? nil : $0 },
            totalPages: pageCount.flatMap { $0 > 1 && $0 <= 100_000 ? $0 : nil }, price: price,
            bookDescription: section("content", in: html)?.cleanedDangdangText,
            authorDescription: section("authorIntroduction", in: html)?.cleanedDangdangText,
            translator: translators.isEmpty ? nil : translators.joined(separator: ", "),
            coverImageURL: cover, isbn: isbn, isbnIsSourceVerified: true
        ), isSelfOperated: isSelfOperated)
    }

    static func cleanTitle(_ value: String, isbn: String) -> String? {
        var title = value.replacingOccurrences(of: isbn, with: "")
        let regex = try! NSRegularExpression(pattern: #"【([^】]*)】|\[([^\]]*)\]"#)
        let matches = regex.matches(in: title, range: NSRange(title.startIndex..., in: title))
        for match in matches.reversed() {
            guard let range = Range(match.range, in: title) else { continue }
            let text = String(title[range])
            let promotion = text.range(of: "限量|钤印|印签|刷边|藏书票|赠品|正版图书|包邮|现货|独家书签", options: .regularExpression) != nil
            let volume = text.range(of: "上卷|下卷|上册|下册|第[0-9一二三四五六七八九十]+[卷册部]", options: .regularExpression) != nil
            if promotion && !volume { title.removeSubrange(range) }
        }
        return title.cleanedDangdangText
    }

    private static func detailValue(_ labelPattern: String, cells: [String]) -> String? {
        for cell in cells.compactMap(\.cleanedDangdangText) {
            if let value = capture(#"^(?:"# + labelPattern + #")\s*[:：]\s*(.*?)$"#, in: cell)?.cleanedDangdangText {
                return value
            }
        }
        return nil
    }

    private static func section(_ id: String, in html: String) -> String? {
        let pattern = #"<div\b[^>]*id=["']"# + NSRegularExpression.escapedPattern(for: id) + #"["'][^>]*>"#
        guard let opening = try? NSRegularExpression(pattern: pattern),
              let match = opening.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let start = Range(match.range, in: html)?.upperBound else { return nil }
        let tags = try! NSRegularExpression(pattern: #"<div\b[^>]*>|</div\s*>"#, options: .caseInsensitive)
        var depth = 1
        for tag in tags.matches(in: html, range: NSRange(start..<html.endIndex, in: html)) {
            guard let range = Range(tag.range, in: html) else { continue }
            depth += html[range].hasPrefix("</") ? -1 : 1
            if depth == 0 { return String(html[start..<range.lowerBound]) }
        }
        return nil
    }

    static func capture(_ pattern: String, in html: String) -> String? { captures(pattern, in: html).first }

    static func captures(_ pattern: String, in html: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else { return [] }
        return regex.matches(in: html, range: NSRange(html.startIndex..., in: html)).compactMap {
            guard $0.numberOfRanges > 1, let range = Range($0.range(at: 1), in: html) else { return nil }
            return String(html[range])
        }
    }
}

private extension String {
    var cleanedDangdangText: String? {
        var text = replacingOccurrences(of: #"(?s)<script\b[^>]*>.*?</script>|<style\b[^>]*>.*?</style>"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
        for (entity, value) in [("&nbsp;", " "), ("&amp;", "&"), ("&quot;", "\""), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&yen;", "¥")] {
            text = text.replacingOccurrences(of: entity, with: value)
        }
        let regex = try! NSRegularExpression(pattern: #"&#(x[0-9a-fA-F]+|[0-9]+);"#)
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range(at: 1), in: text), let full = Range(match.range, in: text) else { continue }
            let number = String(text[range])
            let code = number.hasPrefix("x") ? UInt32(number.dropFirst(), radix: 16) : UInt32(number)
            if let code, let scalar = UnicodeScalar(code) { text.replaceSubrange(full, with: String(scalar)) }
        }
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty || text.contains("本商品暂无详情") ? nil : text
    }
}
