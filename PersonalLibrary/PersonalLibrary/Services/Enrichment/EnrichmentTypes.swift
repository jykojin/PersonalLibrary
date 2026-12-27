import Foundation

typealias EnrichmentProgressHandler = @MainActor @Sendable (String) -> Void

enum EnrichmentField: String, CaseIterable, Hashable, Sendable {
    case title
    case author
    case translator
    case publisher
    case publishDate
    case totalPages
    case price
    case bookDescription
    case authorDescription
    case aiIntroduction

    var jsonKey: String {
        switch self {
        case .publishDate: return "publish_date"
        case .totalPages: return "total_pages"
        case .bookDescription: return "book_description"
        case .authorDescription: return "author_description"
        case .aiIntroduction: return "ai_introduction"
        default: return rawValue
        }
    }

    var displayName: String {
        switch self {
        case .title: return "书名"
        case .author: return "作者"
        case .translator: return "译者"
        case .publisher: return "出版社"
        case .publishDate: return "出版日期"
        case .totalPages: return "页数"
        case .price: return "定价"
        case .bookDescription: return "图书简介"
        case .authorDescription: return "作者简介"
        case .aiIntroduction: return "AI简介"
        }
    }
}

struct EnrichmentRejectionDetail: Equatable, Identifiable, Sendable {
    let field: EnrichmentField
    let reason: String

    var id: EnrichmentField { field }
    var fieldName: String { field.displayName }
}

enum EnrichmentPreference: String, CaseIterable {
    case traditional, ai, combined

    static let storageKey = "bookEnrichmentPreference"

    func mode(aiScope: EnrichmentMode = .aiOnly) -> EnrichmentMode {
        switch self {
        case .traditional: return .traditionalOnly
        case .ai: return aiScope
        case .combined: return .full
        }
    }

    var title: String {
        switch self {
        case .traditional: return "传统搜索补全"
        case .ai: return "AI智能补全"
        case .combined: return "先传统再AI"
        }
    }
}

enum EnrichmentMode: Hashable, Sendable {
    case full
    case traditionalOnly
    case aiOnly
    case aiBibliographyOnly
    case aiIntroductionOnly

    var usesTraditionalSources: Bool { self == .full || self == .traditionalOnly }

    func aiTargets(in missingFields: Set<EnrichmentField>) -> Set<EnrichmentField> {
        switch self {
        case .traditionalOnly: return []
        case .full, .aiOnly: return missingFields
        case .aiBibliographyOnly: return missingFields.subtracting([.aiIntroduction])
        case .aiIntroductionOnly: return missingFields.intersection([.aiIntroduction])
        }
    }
}

enum EnrichmentTermination: Equatable, Sendable {
    case completed
    case cancelled
}

struct EnrichmentOutcome: Equatable, Sendable {
    let originalDraft: BookDraft
    var draft: BookDraft
    var sourceReports: [MetadataSourceReport]
    var fieldSources: [EnrichmentField: String]
    var aiStatus: LookupSourceStatus
    var aiIssues: [AIEnrichmentIssue]
    var evidence: [EnrichmentField: [URL]]
    var rejections: [EnrichmentField: String]
    var tokenUsage: AITokenUsage
    var termination: EnrichmentTermination

    init(
        originalDraft: BookDraft,
        draft: BookDraft,
        sourceReports: [MetadataSourceReport] = [],
        fieldSources: [EnrichmentField: String] = [:],
        aiStatus: LookupSourceStatus = .notAttempted,
        aiIssues: [AIEnrichmentIssue] = [],
        evidence: [EnrichmentField: [URL]] = [:],
        rejections: [EnrichmentField: String] = [:],
        tokenUsage: AITokenUsage = .unknown,
        termination: EnrichmentTermination = .completed
    ) {
        self.originalDraft = originalDraft
        self.draft = draft
        self.sourceReports = sourceReports
        self.fieldSources = fieldSources
        self.aiStatus = aiStatus
        self.aiIssues = aiIssues
        self.evidence = evidence
        self.rejections = rejections
        self.tokenUsage = tokenUsage
        self.termination = termination
    }

    var changedFields: Set<EnrichmentField> {
        Set(EnrichmentField.allCases.filter { !originalDraft.hasSameValue(as: draft, for: $0) })
    }

    var rejectionDetails: [EnrichmentRejectionDetail] {
        EnrichmentField.allCases.compactMap { field in
            rejections[field].map { EnrichmentRejectionDetail(field: field, reason: $0) }
        }
    }
}
