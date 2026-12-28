import Foundation

/// Eligibility belongs to one book operation. Child requests and retries inherit it.
enum EnrichmentRequestEligibility {
    @TaskLocal static var current: (@Sendable () async -> Bool)?

    static func check() async throws {
        try Task.checkCancellation()
        if await current?() == false { throw CancellationError() }
        try Task.checkCancellation()
    }
}

protocol BookEnriching: Sendable {
    func enrich(
        _ draft: BookDraft,
        mode: EnrichmentMode,
        localAuthorDescription: String?
    ) async -> EnrichmentOutcome
}

struct EnrichmentCoordinator: BookEnriching, Sendable {
    private let metadataLookup: any BookMetadataLookup
    private let aiEnricher: (any AIEnriching)?
    private let onVerifiedFacts: VerifiedBookFactsHandler?

    init(metadataLookup: any BookMetadataLookup, aiEnricher: (any AIEnriching)?, onVerifiedFacts: VerifiedBookFactsHandler? = nil) {
        self.metadataLookup = metadataLookup
        self.aiEnricher = aiEnricher
        self.onVerifiedFacts = onVerifiedFacts
    }

    static func live(
        configStore: AIConfigStore = .shared,
        aiResolver: any AIHostAddressResolving = SystemAIHostResolver(),
        aiTransport: any AIPinnedHTTPTransport = NetworkPinnedHTTPTransport(),
        onVerifiedFacts: VerifiedBookFactsHandler? = nil,
        onProgress: EnrichmentProgressHandler? = nil
    ) -> EnrichmentCoordinator {
        let (config, revision) = configStore.snapshot()
        let aiEnricher: (any AIEnriching)? = config.isAvailable
            ? AIEnrichmentService(client: OpenAICompatibleAIClient(httpClient: SecureAIHTTPDataClient(
                hostResolver: aiResolver, transport: aiTransport, permitsRequest: { configStore.revision() == revision }
            )), config: config, onVerifiedFacts: onVerifiedFacts, onProgress: onProgress)
            : nil
        return EnrichmentCoordinator(
            metadataLookup: SequentialBookMetadataLookup.live(onProgress: onProgress),
            aiEnricher: aiEnricher,
            onVerifiedFacts: onVerifiedFacts
        )
    }

    func enrich(
        _ draft: BookDraft,
        mode: EnrichmentMode,
        localAuthorDescription: String?
    ) async -> EnrichmentOutcome {
        await enrich(draft, mode: mode) { _ in localAuthorDescription }
    }

    func enrich(
        _ draft: BookDraft,
        mode: EnrichmentMode,
        lookupLocalAuthorDescription: (String) async -> String?
    ) async -> EnrichmentOutcome {
        var current = draft
        var sourceReports: [MetadataSourceReport] = []
        var fieldSources: [EnrichmentField: String] = [:]

        if mode.usesTraditionalSources,
           BookIdentityMatcher.isKnownAuthor(current.author),
           current.missingFields.contains(.authorDescription),
           let localAuthorDescription = await lookupLocalAuthorDescription(current.author)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !localAuthorDescription.isEmpty,
           !localAuthorDescription.contains("展开全部") {
            let candidate = BookDraft(
                title: "",
                author: "",
                authorDescription: localAuthorDescription
            )
            current = current.fillingMissingFields(from: candidate, limitedTo: [.authorDescription])
            fieldSources[.authorDescription] = "本地书库"
        }

        if mode.usesTraditionalSources {
            let metadata = await metadataLookup.lookup(
                draft: current,
                missingFields: current.missingBibliographicFields
            )
            current = metadata.draft
            sourceReports = metadata.sourceReports
            fieldSources.merge(metadata.fieldSources.mapValues(\.rawValue)) { _, latest in latest }
            if metadata.sourceReports.contains(where: { $0.status == .cancelled }) {
                return EnrichmentOutcome(
                    originalDraft: draft,
                    draft: current,
                    sourceReports: sourceReports,
                    fieldSources: fieldSources,
                    termination: .cancelled
                )
            }
        }

        let aiTargets = mode.aiTargets(in: current.missingFields)

        guard !aiTargets.isEmpty, let aiEnricher else {
            return EnrichmentOutcome(
                originalDraft: draft,
                draft: current,
                sourceReports: sourceReports,
                fieldSources: fieldSources
            )
        }

        if current != draft { await onVerifiedFacts?(current) }
        guard (try? await EnrichmentRequestEligibility.check()) != nil else {
            return EnrichmentOutcome(originalDraft: draft, draft: current, sourceReports: sourceReports,
                                     fieldSources: fieldSources, aiStatus: .cancelled, termination: .cancelled)
        }
        let ai = await aiEnricher.enrich(draft: current, targets: aiTargets)
        return EnrichmentOutcome(
            originalDraft: draft,
            draft: ai.draft,
            sourceReports: sourceReports,
            fieldSources: fieldSources,
            aiStatus: ai.status,
            aiIssues: ai.issues,
            evidence: ai.evidence,
            rejections: ai.rejections,
            tokenUsage: ai.tokenUsage,
            termination: ai.status == .cancelled ? .cancelled : .completed
        )
    }
}
