import Foundation
import Observation

struct ISBNLookupFields {
    var isbn = ""
    var bookType: BookType = .paper
    var title = ""
    var author = ""
    var translator = ""
    var publisher = ""
    var publishDateText = ""
    var totalPages = ""
    var price = ""
    var bookDescription = ""
    var authorDescription = ""
    var bookIntroduction = ""
    var coverImageURL: String?
    var coverImageData: Data?
    var doubanURL: String?
}

@MainActor @Observable
final class AddBookISBNForm {
    var fields = ISBNLookupFields() {
        didSet {
            if fields.isbn != oldValue.isbn {
                invalidate()
                var next = fields
                for (key, value) in automaticText where next[keyPath: key] == value {
                    next[keyPath: key] = ""
                }
                automaticText.removeAll()
                if let automaticDoubanURL, next.doubanURL == automaticDoubanURL { next.doubanURL = nil }
                automaticDoubanURL = nil
                if hasAutomaticCover {
                    next.coverImageURL = nil
                    next.coverImageData = nil
                    hasAutomaticCover = false
                }
                fields = next
            } else {
                if fields.bookType != oldValue.bookType { invalidate() }
                automaticText = automaticText.filter { fields[keyPath: $0.key] == $0.value }
            }
        }
    }
    private var automaticText: [WritableKeyPath<ISBNLookupFields, String>: String] = [:]
    private var automaticDoubanURL: String?
    private var hasAutomaticCover = false
    private var activeRequest: UUID?
    private var coverSelection = UUID()
    private(set) var lookupError: String?
    var isLookingUp: Bool { activeRequest != nil }

    func invalidate() {
        activeRequest = nil
        lookupError = nil
    }

    func selectCover(_ data: Data) {
        coverSelection = UUID()
        hasAutomaticCover = false
        fields.coverImageData = data
        fields.coverImageURL = nil
    }

    func applyEnrichedDraft(_ outcome: EnrichmentOutcome) {
        let draft = outcome.draft
        func fill(_ key: WritableKeyPath<ISBNLookupFields, String>, _ value: String) {
            fields[keyPath: key] = value
            automaticText[key] = value
        }
        for field in outcome.changedFields {
            switch field {
            case .title: fill(\.title, draft.title)
            case .author: fill(\.author, draft.author)
            case .translator: fill(\.translator, draft.translator ?? "")
            case .publisher: fill(\.publisher, draft.publisher ?? "")
            case .publishDate: fill(\.publishDateText, PublicationDateParser.format(draft.publishDate))
            case .totalPages: fill(\.totalPages, String(draft.totalPages))
            case .price: fill(\.price, draft.price ?? "")
            case .bookDescription: fill(\.bookDescription, draft.bookDescription ?? "")
            case .authorDescription: fill(\.authorDescription, draft.authorDescription ?? "")
            case .aiIntroduction: fill(\.bookIntroduction, draft.aiIntroduction ?? "")
            }
        }
    }

    func lookup(
        isbn: String,
        fetch: (String) async throws -> ISBNLookupResult?,
        download: (String) async -> Data?,
        localAuthorDescription: (String) -> String?
    ) async {
        guard !isbn.isEmpty, fields.isbn == isbn, !Task.isCancelled else { return }
        let initial = fields
        let selectedCover = coverSelection
        let request = UUID()
        activeRequest = request
        lookupError = nil
        defer { if activeRequest == request { activeRequest = nil } }

        func current(_ expected: ISBNLookupFields) -> Bool {
            activeRequest == request && !Task.isCancelled && fields.isbn == isbn &&
                fields.bookType == expected.bookType && fields.title == expected.title && fields.author == expected.author
        }
        func hasOriginalCover() -> Bool {
            coverSelection == selectedCover && fields.coverImageData == initial.coverImageData &&
                fields.coverImageURL == initial.coverImageURL
        }

        do {
            let result = try await fetch(isbn)
            guard current(initial) else { return }
            guard let result else {
                lookupError = "未找到该 ISBN 对应的书籍信息。ISBN 已保留，请填写书名和作者后保存，或尝试智能补全。"
                return
            }

            var next = fields
            var supplied: [WritableKeyPath<ISBNLookupFields, String>: String] = [:]
            func merge(_ field: WritableKeyPath<ISBNLookupFields, String>, _ value: String?) {
                if let value, !value.isEmpty, fields[keyPath: field] == initial[keyPath: field],
                   fields[keyPath: field].isEmpty || automaticText[field] != nil {
                    next[keyPath: field] = value
                    supplied[field] = value
                }
            }
            merge(\.title, result.title)
            merge(\.author, result.author)
            merge(\.publisher, result.publisher)
            merge(\.translator, result.translator)
            merge(\.publishDateText, result.publishDate)
            merge(\.totalPages, result.totalPages.map(String.init))
            merge(\.price, result.price)
            merge(\.bookDescription, result.bookDescription)
            if let description = result.authorDescription, !description.isEmpty {
                merge(\.authorDescription, description)
            } else if fields.authorDescription.isEmpty && fields.authorDescription == initial.authorDescription {
                merge(\.authorDescription, localAuthorDescription(next.author))
            }
            if fields.doubanURL == initial.doubanURL, let url = result.doubanURL {
                next.doubanURL = url
                automaticDoubanURL = url
            }
            fields = next
            automaticText.merge(supplied) { _, new in new }

            // A cover chosen by the reader has data and no source URL.
            guard hasOriginalCover(), (initial.coverImageData == nil || initial.coverImageURL != nil),
                  let url = result.coverImageURL, !url.isEmpty else { return }
            let data = await download(url)
            guard current(next), hasOriginalCover() else { return }
            if let data {
                fields.coverImageData = data
                fields.coverImageURL = url
                hasAutomaticCover = true
            } else if fields.coverImageData == nil {
                fields.coverImageURL = url
                hasAutomaticCover = true
            }
        } catch {
            if current(initial) { lookupError = "查询失败：\(error.localizedDescription)" }
        }
    }
}
