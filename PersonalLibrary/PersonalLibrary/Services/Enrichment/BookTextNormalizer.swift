import Foundation

enum BookTextNormalizer {
    static func titleWithoutEditionDecoration(_ value: String) -> String {
        let withoutParenthesizedEdition = value.replacingOccurrences(
            of: #"[（(\[][^（）()\[\]]*?(新版|版|edition|精装|平装|修订)[^（）()\[\]]*?[）)\]]"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        return withoutParenthesizedEdition.replacingOccurrences(
            of: #"\s*(?:第\s*[0-9一二三四五六七八九十百零〇两]+\s*版|新版|修订版|增订版|精装版?|平装版?|[:：,，\-–—]?\s*(?:(?:first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|\d+(?:st|nd|rd|th)?)\s+edition|revised\s+edition|hardcover|paperback))\s*$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizedTitle(_ value: String) -> String {
        // A catalogue can group “修订版” with a meaningful set size in the same parentheses.
        if let set = completeSetLabel(in: value) {
            let main = titleWithoutEditionDecoration(String(value[..<set.range.lowerBound]))
            return normalized(main + value[set.range])
        }
        return normalized(titleWithoutEditionDecoration(value))
    }

    static func completeSetLabel(in title: String) -> (range: Range<String.Index>, count: Int)? {
        guard title.unicodeScalars.prefix(2_049).count <= 2_048,
              let last = title.last(where: { !$0.isWhitespace }), last == ")" || last == "）" else { return nil }
        if let pair = title.range(of: #"[（(]上下[卷册冊][）)]\s*$"#, options: .regularExpression) {
            return (pair, 2)
        }
        let suffix = /[（(]\s*(?:(?:文[库庫]本|修[订訂]版|增[订訂]版|新版|[精平][装裝]版?)\s*[,，、·]\s*)?(?:全|共)\s*([0-9０-９一二三四五六七八九十百零〇两兩]{1,6})\s*[种種册冊卷]\s*[）)]\s*$/
        guard let set = title.firstMatch(of: suffix) else { return nil }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.numberStyle = .spellOut
        guard let count = formatter.number(from: String(set.1))?.intValue, count > 1 else { return nil }
        return (set.range, count)
    }

    /// Both the ISBN and a known author must already match. The titles may add the size
    /// of the complete set, but two explicit set sizes must agree.
    static func isbnAnchoredTitlesMatch(_ requested: String, _ candidate: String) -> Bool {
        guard let lhs = isbnAnchoredTitle(requested), let rhs = isbnAnchoredTitle(candidate),
              lhs.work == rhs.work else { return false }
        if let lhsCount = lhs.setCount, let rhsCount = rhs.setCount { return lhsCount == rhsCount }
        return true
    }

    private static func isbnAnchoredTitle(_ value: String) -> (work: String, setCount: Int?)? {
        // Reject, never truncate: an oversized suffix must not consume unbounded regex work
        // or turn a clipped unrelated title into a match.
        guard value.unicodeScalars.prefix(2_049).count <= 2_048 else { return nil }
        let withoutPromotion = value.replacingOccurrences(
            of: #"(?:《[^》\r\n]{1,100}》\s*)+作者\s+[\p{Han}\s]{2,40}\s+重磅力作\s*$"#,
            with: "",
            options: .regularExpression
        )
        var title = withoutPromotion.replacingOccurrences(
            of: #"(?:\s*[（(](?:增订版|修订版|新版|精装版?|平装版?|精|平|文[库庫]本)[）)])+\s*$"#,
            with: "",
            options: .regularExpression
        )
        let set = completeSetLabel(in: title)
        if let set { title.removeSubrange(set.range) }
        title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // “文库本研究” can itself be a work's title. Only treat an unmarked prefix as
        // format information on a title that identifies a complete collection.
        if set != nil || title.hasSuffix("全集") {
            title = title.replacingOccurrences(of: #"^文[库庫]本"#, with: "", options: .regularExpression)
        }
        let work = normalized(title)
        return work.isEmpty ? nil : (work, set?.count)
    }

    static func normalized(_ value: String) -> String {
        let simplified = value.applyingTransform(
            StringTransform("Traditional-Simplified"),
            reverse: false
        ) ?? value
        return simplified.folding(
            options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
            locale: .current
        )
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }
}
