import Foundation

enum BookIdentityMatcher {
    enum TitleMatchPolicy {
        case exact
        case explicitSubtitleWithISBN
    }

    enum Mismatch: String, Sendable {
        case isbn = "ISBN 不一致"
        case unverifiedISBN = "缺少可核验的 ISBN"
        case title = "书名不一致"
        case author = "作者不一致"
        case titleAndAuthor = "书名和作者均不一致"
    }

    struct Comparison: Equatable, Sendable, CustomStringConvertible {
        let kind: Mismatch
        let current: String
        let candidate: String

        // Display values belong only in the local, expanded query details.
        var description: String { kind.rawValue }
    }

    static func matches(
        requestedTitle: String,
        requestedAuthor: String?,
        requestedISBN: String? = nil,
        candidateTitle: String,
        candidateAuthor: String?,
        candidateISBN: String? = nil,
        titleMatchPolicy: TitleMatchPolicy = .exact
    ) -> Bool {
        let normalizedRequestedTitle = BookTextNormalizer.normalizedTitle(requestedTitle)
        let normalizedCandidateTitle = BookTextNormalizer.normalizedTitle(candidateTitle)
        guard !normalizedCandidateTitle.isEmpty else { return false }
        let hasValidRequestedISBN = normalizedISBN(requestedISBN) != nil
        if hasValidRequestedISBN,
           !isbnMatches(requestedISBN, candidateISBN) {
            return false
        }
        if normalizedRequestedTitle.isEmpty && !hasValidRequestedISBN {
            return false
        }
        let requestedNames = normalizedAuthorNames(requestedAuthor ?? "")
        let candidateNames = normalizedAuthorNames(candidateAuthor ?? "")
        let hasKnownAuthor = isKnownAuthor(requestedAuthor)
        let authorsMatch = hasKnownAuthor && !requestedNames.isEmpty
            && !requestedNames.isDisjoint(with: candidateNames)
        if !normalizedRequestedTitle.isEmpty,
           normalizedRequestedTitle != normalizedCandidateTitle {
            let permitsSubtitleVariant = titleMatchPolicy == .explicitSubtitleWithISBN
                && hasValidRequestedISBN
                && (explicitMainTitle(candidateTitle) == normalizedRequestedTitle
                    || explicitMainTitle(requestedTitle) == normalizedCandidateTitle)
            let permitsSourceDecoration = hasValidRequestedISBN && authorsMatch
                && BookTextNormalizer.isbnAnchoredTitlesMatch(requestedTitle, candidateTitle)
            guard permitsSubtitleVariant || permitsSourceDecoration else { return false }
        }

        return !hasKnownAuthor || authorsMatch
    }

    /// Returns nil when `matches` would accept the candidate; otherwise explains which field,
    /// replaced by the requested value, would make the same comparison pass.
    static func mismatchReason(
        requestedTitle: String,
        requestedAuthor: String?,
        requestedISBN: String?,
        candidateTitle: String,
        candidateAuthor: String?,
        candidateISBN: String?,
        titleMatchPolicy: TitleMatchPolicy = .exact
    ) -> Comparison? {
        func clip(_ value: String?) -> String {
            let trimmed = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return "未提供" }
            let bounded = AITextBudget.boundedValue(trimmed, maximumCharacters: 80)
            let line = bounded.components(separatedBy: .newlines).joined(separator: " ")
            return bounded.utf8.count < trimmed.utf8.count ? line + "…" : line
        }
        func passes(title: String, author: String?) -> Bool {
            matches(
                requestedTitle: requestedTitle, requestedAuthor: requestedAuthor, requestedISBN: requestedISBN,
                candidateTitle: title, candidateAuthor: author, candidateISBN: candidateISBN,
                titleMatchPolicy: titleMatchPolicy
            )
        }
        if passes(title: candidateTitle, author: candidateAuthor) { return nil }
        if normalizedISBN(requestedISBN) != nil, !isbnMatches(requestedISBN, candidateISBN) {
            let kind: Mismatch = normalizedISBN(candidateISBN) == nil ? .unverifiedISBN : .isbn
            return Comparison(kind: kind, current: clip(requestedISBN), candidate: clip(candidateISBN))
        }
        if passes(title: requestedTitle, author: candidateAuthor) {
            return Comparison(kind: .title, current: clip(requestedTitle), candidate: clip(candidateTitle))
        }
        if passes(title: candidateTitle, author: requestedAuthor) {
            return Comparison(kind: .author, current: clip(requestedAuthor), candidate: clip(candidateAuthor))
        }
        return Comparison(
            kind: .titleAndAuthor,
            current: "《\(clip(requestedTitle))》 / \(clip(requestedAuthor))",
            candidate: "《\(clip(candidateTitle))》 / \(clip(candidateAuthor))"
        )
    }

    /// Empty and the "未知作者" placeholder carry no identity evidence.
    static func isKnownAuthor(_ author: String?) -> Bool {
        let text = (author ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && text != "未知作者"
    }

    /// Single wording for identity failures in both fact retrieval and AI简介.
    static func identityMismatchMessage(_ mismatch: Mismatch) -> String {
        "身份不匹配：\(mismatch.rawValue)"
    }

    static func isbnMatches(_ requested: String?, _ candidate: String?) -> Bool {
        guard let first = canonicalISBN(requested), let second = canonicalISBN(candidate) else { return false }
        return first == second
    }

    /// Preserve exact comparisons for legacy ten-digit strings with an invalid check digit.
    static func canonicalISBN(_ value: String?) -> String? {
        guard let normalized = normalizedISBN(value) else { return nil }
        guard normalized.count == 10 else { return normalized }
        let check = normalized.enumerated().reduce(0) { sum, entry in
            sum + (10 - entry.offset) * (entry.element.wholeNumberValue ?? 10)
        }
        return check.isMultiple(of: 11) ? isbn13Equivalent(normalized) : normalized
    }

    static func hasValidISBN(_ value: String?) -> Bool {
        normalizedISBN(value) != nil
    }

    private static func explicitMainTitle(_ value: String) -> String? {
        guard let separator = value.firstIndex(where: { $0 == ":" || $0 == "：" }) else {
            return nil
        }
        let mainTitle = String(value[..<separator])
        let subtitle = String(value[value.index(after: separator)...])
        guard !mainTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !subtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              subtitle.range(of: #"^\s*(?:第\s*[0-9０-９一二三四五六七八九十百零〇两兩]+\s*|[上中下])[册冊卷部]"#,
                             options: .regularExpression) == nil else {
            return nil
        }
        let normalizedMainTitle = BookTextNormalizer.normalizedTitle(mainTitle)
        return normalizedMainTitle.isEmpty ? nil : normalizedMainTitle
    }

    private static func normalizedAuthorNames(_ value: String) -> Set<String> {
        let separatedConjunctions = value.replacingOccurrences(
            of: #"\s+and\s+"#,
            with: ",",
            options: [.regularExpression, .caseInsensitive]
        )
        return Set(separatedConjunctions
            .components(separatedBy: CharacterSet(charactersIn: "/、,，;；&＆\n"))
            .flatMap { name -> [String] in
                // Douban writes translated authors as "[美] 艾恺" while AI sources often
                // return "艾恺（Guy S. Alitto）"; strip only these annotations, never the name.
                // A Latin bracket is an original name only after a Chinese name, so
                // "Dumas (père)" and "(Anonymous)" stay intact.
                let withoutRole = name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(
                        of: #"\s+(?:著|编著|主编)$"#, with: "", options: .regularExpression
                    )
                    .replacingOccurrences(
                        of: #"([）)])\s*(?:著|编著|主编)$"#, with: "$1", options: .regularExpression
                    )
                    .replacingOccurrences(
                        of: #"(?<=\p{Han})\s*[（(][^（）()]*\p{Latin}[^（）()]*[）)]$"#, with: "", options: .regularExpression
                    )
                    // A bracketed name with nothing after it ("〔佚名〕") is the name itself.
                    .replacingOccurrences(
                        of: #"^[\[［【〔(（]\s*\p{Han}{1,4}\s*[\]］】〕)）]\s*(?=\S)"#, with: "", options: .regularExpression
                    )
                // Multiple spaces separate coauthors on source pages. A single space
                // may be part of a transliterated full name; English names stay intact.
                if withoutRole.range(
                    of: #"^\p{Han}{2,4}(?:\s{2,}\p{Han}{2,4})+$"#,
                    options: .regularExpression
                ) != nil {
                    return withoutRole.split(whereSeparator: \.isWhitespace).map(String.init)
                }
                return [withoutRole]
            }
            .map(BookTextNormalizer.normalized)
            .filter { !$0.isEmpty })
    }

    static func normalizedISBN(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value
            .replacingOccurrences(of: "[^0-9Xx]", with: "", options: .regularExpression)
            .uppercased()
        if normalized.count == 13 {
            return normalized.allSatisfy(\.isNumber) ? normalized : nil
        }
        if normalized.count == 10 {
            let body = normalized.prefix(9)
            let checkDigit = normalized.last
            return body.allSatisfy(\.isNumber)
                && checkDigit.map { $0.isNumber || $0 == "X" } == true
                ? normalized
                : nil
        }
        return nil
    }

    private static func isbn13Equivalent(_ value: String) -> String? {
        if value.count == 13 {
            return value.allSatisfy(\.isNumber) ? value : nil
        }

        let body = String(value.prefix(9))
        guard body.count == 9, body.allSatisfy(\.isNumber) else { return nil }
        let prefix = "978" + body
        let sum = prefix.enumerated().reduce(0) { partial, entry in
            partial + (Int(String(entry.element)) ?? 0) * (entry.offset.isMultiple(of: 2) ? 1 : 3)
        }
        return prefix + String((10 - sum % 10) % 10)
    }

}
