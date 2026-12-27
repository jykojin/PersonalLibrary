import Foundation
import Network

enum AIEnrichmentStage: String, Sendable {
    case facts = "核实书目"
    case publication = "补查出版资料"
    case introduction = "生成 AI 简介"
}

enum AIEnrichmentTimingLog {
    static func attempt(_ stage: AIEnrichmentStage, number: Int) -> AppLogger.Message {
        switch stage {
        case .facts: "[核实书目 #\(count: number)]"
        case .publication: "[补查出版资料 #\(count: number)]"
        case .introduction: "[生成 AI 简介 #\(count: number)]"
        }
    }

    static func elapsed(_ duration: Duration) -> AppLogger.Message {
        "\(count: Int(duration / .milliseconds(1)))ms"
    }

    static func total(_ duration: Duration) -> AppLogger.Message {
        "AI补全结束 总耗时=" + elapsed(duration)
    }
}

enum AIEnrichmentRecovery: Equatable, Sendable {
    case retry, retryContent, checkBookIdentity, checkConfiguration
}

struct AIEnrichmentIssue: Equatable, Sendable {
    let stage: AIEnrichmentStage
    let reason: String
    var recovery: AIEnrichmentRecovery = .retry
    var comparison: BookIdentityMatcher.Comparison?
    var readerExplanation: String? = nil
}

struct AIEnrichmentOutcome: Sendable {
    let draft: BookDraft
    let status: LookupSourceStatus
    let evidence: [EnrichmentField: [URL]]
    let rejections: [EnrichmentField: String]
    let tokenUsage: AITokenUsage
    var issues: [AIEnrichmentIssue] = []
}

protocol AIEnriching: Sendable {
    func enrich(draft: BookDraft, targets: Set<EnrichmentField>) async -> AIEnrichmentOutcome
}

typealias VerifiedBookFactsHandler = @MainActor @Sendable (BookDraft) -> Void

struct AIEnrichmentService: AIEnriching, Sendable {
    private let client: any AICompletionClient
    private let config: AIConfig
    private let factTimeout: Duration
    private let introductionTimeout: Duration
    private let onVerifiedFacts: VerifiedBookFactsHandler?
    private let onProgress: EnrichmentProgressHandler?

    init(
        client: any AICompletionClient,
        config: AIConfig,
        factTimeout: Duration = .seconds(60),
        introductionTimeout: Duration = .seconds(600),
        onVerifiedFacts: VerifiedBookFactsHandler? = nil,
        onProgress: EnrichmentProgressHandler? = nil
    ) {
        self.client = client
        self.config = config
        self.factTimeout = factTimeout
        self.introductionTimeout = introductionTimeout
        self.onVerifiedFacts = onVerifiedFacts
        self.onProgress = onProgress
    }

    func enrich(draft: BookDraft, targets: Set<EnrichmentField>) async -> AIEnrichmentOutcome {
        guard config.isAvailable else {
            return AIEnrichmentOutcome(
                draft: draft,
                status: .notAttempted,
                evidence: [:],
                rejections: [:],
                tokenUsage: .unknown
            )
        }

        var current = draft
        var evidence: [EnrichmentField: [URL]] = [:]
        var rejections: [EnrichmentField: String] = [:]
        var usage = AITokenUsage.accumulator
        var finalStatus: LookupSourceStatus = .notFound
        var issues: [AIEnrichmentIssue] = []

        func recordIssue(at stage: AIEnrichmentStage, recovery: AIEnrichmentRecovery,
                         comparison: BookIdentityMatcher.Comparison?, readerExplanation: String? = nil) {
            switch finalStatus {
            case .retryableFailure(let reason), .fatalFailure(let reason), .validationRejected(let reason), .error(let reason):
                issues.append(AIEnrichmentIssue(stage: stage, reason: reason, recovery: recovery,
                                                comparison: comparison, readerExplanation: readerExplanation))
            default:
                break
            }
        }

        func outcome() -> AIEnrichmentOutcome {
            // Batch and sync consumers use the status; the form renders the same issues separately.
            let detail = issues.map { "\($0.stage.rawValue)：\($0.reason)" }.joined(separator: "\n")
            let status: LookupSourceStatus
            switch finalStatus {
            case .retryableFailure: status = .retryableFailure(detail)
            case .fatalFailure: status = .fatalFailure(detail)
            case .validationRejected: status = .validationRejected(detail)
            case .error: status = .error(detail)
            default: status = finalStatus
            }
            return AIEnrichmentOutcome(
                draft: current, status: status, evidence: evidence, rejections: rejections, tokenUsage: usage, issues: issues
            )
        }

        let totalClock = ContinuousClock()
        let totalStart = totalClock.now
        AppLogger.info(
            "AI补全开始 目标=\(targets.map(\.jsonKey).sorted())",
            category: "AIEnrichment"
        )
        defer {
            if !evidence.isEmpty {
                AppLogger.info(AIResearchSourceValidator.verificationLog, category: "AIEnrichment")
            }
            let summary = AIEnrichmentTimingLog.total(totalClock.now - totalStart)
            switch finalStatus {
            case .found, .noNewFields, .notFound, .notAttempted:
                AppLogger.info(summary, category: "AIEnrichment")
            case .validationRejected, .retryableFailure, .fatalFailure, .error, .cancelled:
                AppLogger.warning(summary, category: "AIEnrichment")
            }
        }

        let factTargets = targets
            .intersection(current.missingFields)
            .subtracting([.aiIntroduction])
        if !factTargets.isEmpty {
            let factClock = ContinuousClock()
            let factDeadline = factClock.now.advanced(by: factTimeout)
            let outputTokenBudgets = [4_096, 8_192]
            var requestedFacts = factTargets
            var isPublicationFollowUp = false
            var previousFailure: String?
            var factStage = AIEnrichmentStage.facts
            var recovery = AIEnrichmentRecovery.retry
            var comparison: BookIdentityMatcher.Comparison?
            var validatedFacts = false
            for (attempt, outputTokenBudget) in outputTokenBudgets.enumerated() {
                factStage = isPublicationFollowUp ? .publication : .facts
                recovery = .retry
                validatedFacts = false
                await onProgress?(isPublicationFollowUp ? "AI 正在补查出版资料…" : "AI 正在联网查找缺失的书目信息…")
                do {
                    let remainingTimeout = factClock.now.duration(to: factDeadline)
                    guard remainingTimeout > .zero else {
                        throw AIEnrichmentTimeoutError.timedOut
                    }
                    let response = try await complete(
                        stage: factStage,
                        attempt: attempt + 1,
                        request: AICompletionRequest(
                            messages: [
                                AIChatMessage(
                                    role: "system",
                                    content: AIEnrichmentContract.retrievalPrompt(
                                        for: current,
                                        targets: requestedFacts,
                                        isPublicationFollowUp: isPublicationFollowUp,
                                        usesSearchReferences: config.supportsBailianSearchReferences,
                                        usesStrictSchema: config.usesBailianMultimodalSearchReferences,
                                        previousFailure: previousFailure
                                    )
                                ),
                                AIChatMessage(
                                    role: "user",
                                    content: AIEnrichmentContract.retrievalQuery(for: current, targets: requestedFacts)
                                )
                            ],
                            temperature: 0,
                            maximumOutputTokens: outputTokenBudget,
                            enableThinking: false,
                            timeoutInterval: Self.timeInterval(from: remainingTimeout),
                            requiresSearchReferences: config.supportsBailianSearchReferences,
                            retrievalFields: requestedFacts
                        ),
                        timeout: remainingTimeout
                    )
                    guard factClock.now < factDeadline else {
                        throw AIEnrichmentTimeoutError.timedOut
                    }
                    usage.add(response.usage)
                    if response.reachedOutputLimit {
                        previousFailure = Self.outputLimitMessage
                        recovery = .retryContent
                        finalStatus = .validationRejected(Self.outputLimitMessage)
                        if attempt + 1 < outputTokenBudgets.count {
                            continue
                        }
                        break
                    }
                    let validated = try AIEnrichmentContract.validateRetrievalResponse(
                        response.content,
                        for: current,
                        endpoint: config.endpoint,
                        requestedFields: requestedFacts,
                        searchReferences: response.searchReferences
                    )
                    let merged = current.fillingMissingFields(from: validated.candidate, limitedTo: requestedFacts)
                    validatedFacts = true
                    if !validated.rejections.isEmpty {
                        let reasons = Set(validated.rejections.values)
                        let explanation = reasons.count == 1 ? reasons.first! : "未通过来源或格式核验"
                        issues.append(AIEnrichmentIssue(stage: factStage, reason: "\(validated.rejections.count) 项资料\(explanation)", recovery: .retryContent))
                    }
                    if merged != draft {
                        finalStatus = .found
                    } else if !validated.rejections.isEmpty || !rejections.isEmpty {
                        finalStatus = .validationRejected("AI 返回字段未通过证据或格式验证")
                    } else {
                        finalStatus = .noNewFields
                    }
                    let hasNewFacts = merged != current
                    current = merged
                    evidence.merge(validated.evidence) { _, new in new }
                    rejections.merge(validated.rejections) { _, new in new }
                    if hasNewFacts { await onVerifiedFacts?(current) }
                    AppLogger.info(
                        "事实检索 #\(attempt + 1) 校验结果=\(finalStatus) "
                            + "已补=\(validated.evidence.keys.map(\.jsonKey).sorted()) "
                            + "拒绝=\(validated.rejections.map { "\($0.key.jsonKey):\($0.value)" }.sorted())",
                        category: "AIEnrichment"
                    )
                    let missingPublicationFacts = factTargets
                        .intersection(current.missingFields)
                        .intersection([.publishDate, .totalPages, .price])
                        .subtracting(rejections.keys)
                    if !missingPublicationFacts.isEmpty, attempt + 1 < outputTokenBudgets.count {
                        requestedFacts = missingPublicationFacts
                        isPublicationFollowUp = true
                        continue
                    }
                    break
                } catch let error as AIEnrichmentContractError {
                    recovery = .retryContent
                    let reason = error.localizedDescription
                    let diagnostic: AppLogger.Message
                    switch error {
                    case .invalidJSON: diagnostic = " 书目回复 JSON 语法无效"
                    case .invalidSchema: diagnostic = " 书目回复 JSON 结构无效"
                    case .unsuccessfulStatus: diagnostic = " 未返回已核实的状态"
                    case .identityMismatch: diagnostic = " 图书身份未匹配"
                    }
                    AppLogger.warning(AIEnrichmentTimingLog.attempt(factStage, number: attempt + 1) + diagnostic, category: "AIEnrichment")
                    finalStatus = .validationRejected(reason)
                    if case .identityMismatch(let detail) = error {
                        comparison = detail
                        recovery = .checkBookIdentity
                        // The full reason is in the status; fields only note why they were not used.
                        for field in requestedFacts where rejections[field] == nil {
                            rejections[field] = Self.identityRejectedFieldMessage
                        }
                        break
                    }
                    previousFailure = reason
                } catch {
                    usage.add(.unknown)
                    finalStatus = Self.status(for: error)
                    recovery = Self.recovery(for: error)
                    break
                }
            }

            if !validatedFacts { recordIssue(at: factStage, recovery: recovery, comparison: comparison) }
            switch finalStatus {
            case .retryableFailure, .fatalFailure, .cancelled, .error:
                return outcome()
            case .notAttempted, .found, .noNewFields, .notFound, .validationRejected:
                break
            }
        }

        if targets.contains(.aiIntroduction), current.missingFields.contains(.aiIntroduction) {
            let factStatus = finalStatus
            let requiresSearchReferences = config.usesBailianMultimodalSearchReferences
            let completionTokenBudgets = [12_288, 16_384]
            let thinkingBudget = 4_096
            var previousFailure: String?
            var introductionAccepted = false
            var recovery = AIEnrichmentRecovery.retry
            var comparison: BookIdentityMatcher.Comparison?
            var readerExplanation: String?
            for (attempt, completionTokenBudget) in completionTokenBudgets.enumerated() {
                readerExplanation = nil
                rejections.removeValue(forKey: .aiIntroduction)
                await onProgress?(attempt == 0 ? "AI 正在撰写简介，可能需要几分钟…" : "AI 正在根据核验结果重新撰写简介…")
                do {
                    let response = try await complete(
                        stage: .introduction,
                        attempt: attempt + 1,
                        request: AICompletionRequest(
                            messages: AIIntroductionContract.messages(
                                for: current, previousFailure: previousFailure,
                                requiresSearchReferences: requiresSearchReferences
                            ),
                            maximumCompletionTokens: completionTokenBudget,
                            enableThinking: true,
                            thinkingBudget: thinkingBudget,
                            timeoutInterval: Self.timeInterval(from: introductionTimeout),
                            requiresSearchReferences: requiresSearchReferences
                        ),
                        timeout: introductionTimeout
                    )
                    usage.add(response.usage)
                    if response.reachedOutputLimit {
                        recovery = .retryContent
                        previousFailure = Self.outputLimitMessage
                        rejections[.aiIntroduction] = Self.outputLimitMessage
                        finalStatus = .validationRejected(Self.outputLimitMessage)
                        if attempt + 1 < completionTokenBudgets.count {
                            continue
                        }
                        break
                    }
                    let validated = try AIIntroductionContract.validateResponse(
                        response.content,
                        for: current,
                        endpoint: config.endpoint,
                        searchReferences: requiresSearchReferences ? response.searchReferences ?? [:] : nil
                    )
                    let candidate = BookDraft(
                        title: "",
                        author: "",
                        aiIntroduction: validated.text
                    )
                    current = current.fillingMissingFields(from: candidate, limitedTo: [.aiIntroduction])
                    evidence[.aiIntroduction] = validated.sources
                    introductionAccepted = true
                    AppLogger.info(
                        "AI简介 #\(attempt + 1) 通过校验 正文字数=\(count: validated.text.count) 来源数=\(count: validated.sources.count)",
                        category: "AIEnrichment"
                    )
                    if case .validationRejected = factStatus {
                        finalStatus = factStatus
                    } else {
                        finalStatus = .found
                    }
                    break
                } catch let error as AIIntroductionValidationError {
                    recovery = .retryContent
                    let reason = error.localizedDescription
                    readerExplanation = error.readerExplanation
                    let diagnostic: AppLogger.Message = error == .missingBookTitle
                        ? " 首段未匹配到已核验书名"
                        : " 未通过校验: \(reason)"
                    AppLogger.warning(
                        AIEnrichmentTimingLog.attempt(.introduction, number: attempt + 1) + diagnostic,
                        category: "AIEnrichment"
                    )
                    previousFailure = error.retryFeedback
                    rejections[.aiIntroduction] = reason
                    finalStatus = .validationRejected(reason)
                    if case .identityMismatch(let detail) = error {
                        comparison = detail
                        recovery = .checkBookIdentity
                    }
                    // The book identity is fixed input; a rewrite cannot repair it.
                    if error.isIdentityMismatch || attempt + 1 == completionTokenBudgets.count { break }
                } catch {
                    usage.add(.unknown)
                    finalStatus = Self.status(for: error)
                    recovery = Self.recovery(for: error)
                    break
                }
            }
            if !introductionAccepted {
                recordIssue(at: .introduction, recovery: recovery, comparison: comparison, readerExplanation: readerExplanation)
            }
        }

        return outcome()
    }

    private func complete(
        stage: AIEnrichmentStage,
        attempt: Int,
        request: AICompletionRequest,
        timeout: Duration
    ) async throws -> AICompletionResponse {
        try Task.checkCancellation()
        let clock = ContinuousClock()
        let start = clock.now
        let label = AIEnrichmentTimingLog.attempt(stage, number: attempt)
        AppLogger.info(label + " 开始", category: "AIEnrichment")
        do {
            let response = try await AIEnrichmentDeadline.run(timeout: timeout) {
                try await client.complete(request: request, config: config)
            }
            AppLogger.info(
                label + " 完成 耗时=" + AIEnrichmentTimingLog.elapsed(clock.now - start),
                category: "AIEnrichment"
            )
            return response
        } catch {
            AppLogger.warning(
                label + " 失败 耗时=" + AIEnrichmentTimingLog.elapsed(clock.now - start) + " 原因=\(Self.status(for: error).displayText)",
                category: "AIEnrichment"
            )
            throw error
        }
    }

    private static func timeInterval(from duration: Duration) -> TimeInterval {
        let components = duration.components
        return max(
            0,
            TimeInterval(components.seconds)
                + TimeInterval(components.attoseconds) / 1_000_000_000_000_000_000
        )
    }

    private static let outputLimitMessage = "AI 输出达到长度上限，返回内容不完整"
    private static let identityRejectedFieldMessage = "未采用：书籍身份核验未通过"

    private static func recovery(for error: Error) -> AIEnrichmentRecovery {
        if let client = error as? AIClientError {
            switch client {
            case .unauthorized, .forbidden, .searchUnsupported, .credentialDestinationMismatch, .modelUnavailable, .endpointUnavailable:
                return .checkConfiguration
            default: break
            }
        }
        if let endpoint = error as? AIEndpointPolicyError, endpoint != .dnsResolutionFailed { return .checkConfiguration }
        return .retry
    }

    private static func status(for error: Error) -> LookupSourceStatus {
        if error is CancellationError { return .cancelled }
        if let error = error as? AIEnrichmentTimeoutError {
            return .retryableFailure(error.localizedDescription)
        }
        if let error = error as? AIClientError {
            switch error {
            case .unauthorized, .forbidden, .searchUnsupported, .credentialDestinationMismatch,
                    .endpointUnavailable, .modelUnavailable:
                return .fatalFailure(error.localizedDescription)
            case .server:
                return .retryableFailure(error.localizedDescription)
            case .rateLimited:
                return .fatalFailure(error.localizedDescription)
            case .nonHTTPResponse, .emptyResponseBody, .invalidJSON, .incompatibleModelList, .incompatibleCompletion, .missingChoices,
                 .providerReportedError, .emptyContent, .invalidSearchReferences, .nonpositiveReferenceIndex, .duplicateReferenceIndex,
                 .unexpectedStatus, .requestTooLarge, .responseTooLarge:
                return .validationRejected(error.localizedDescription)
            }
        }
        if let error = error as? URLError {
            return .retryableFailure(URLError(error.code).localizedDescription)
        }
        // The pinned AI transport surfaces Network.framework errors directly. Sockets dropped
        // when iOS suspends the app (ENOTCONN/ECONNABORTED) must not abort a whole batch;
        // certificate/TLS failures stay fatal.
        if let error = error as? NWError {
            if case .tls = error { return .fatalFailure(error.localizedDescription) }
            return .retryableFailure(error.localizedDescription)
        }
        if let error = error as? AIEndpointPolicyError {
            switch error {
            case .dnsResolutionFailed:
                return .retryableFailure(error.localizedDescription)
            case .httpsRequired, .credentialsNotAllowed, .fragmentNotAllowed,
                    .missingHost, .privateOrReservedHost:
                return .fatalFailure(error.localizedDescription)
            }
        }
        return .fatalFailure("请求未能完成，原因未知")
    }
}

enum AIEnrichmentTimeoutError: Error, Equatable, LocalizedError {
    case timedOut

    var errorDescription: String? {
        "AI 智能补全超时，已停止；建议改用平台推荐模型后重试"
    }
}

private enum AIEnrichmentDeadline {
    static func run<Value: Sendable>(
        timeout: Duration,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        guard timeout > .zero else { throw AIEnrichmentTimeoutError.timedOut }
        return try await AsyncHardDeadline.run(
            timeout: timeout,
            timeoutError: AIEnrichmentTimeoutError.timedOut,
            operation: operation
        )
    }
}
