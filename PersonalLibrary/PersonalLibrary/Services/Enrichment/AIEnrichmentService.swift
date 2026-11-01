import Foundation
import Network

struct AIEnrichmentOutcome: Sendable {
    let draft: BookDraft
    let status: LookupSourceStatus
    let evidence: [EnrichmentField: [URL]]
    let rejections: [EnrichmentField: String]
    let tokenUsage: AITokenUsage
}

protocol AIEnriching: Sendable {
    func enrich(draft: BookDraft, targets: Set<EnrichmentField>) async -> AIEnrichmentOutcome
}

struct AIEnrichmentService: AIEnriching, Sendable {
    private let client: any AICompletionClient
    private let config: AIConfig
    private let factTimeout: Duration
    private let introductionTimeout: Duration

    init(
        client: any AICompletionClient,
        config: AIConfig,
        factTimeout: Duration = .seconds(60),
        introductionTimeout: Duration = .seconds(600)
    ) {
        self.client = client
        self.config = config
        self.factTimeout = factTimeout
        self.introductionTimeout = introductionTimeout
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
        let totalClock = ContinuousClock()
        let totalStart = totalClock.now
        AppLogger.info(
            "AI补全开始《\(draft.title)》目标=\(targets.map(\.jsonKey).sorted())",
            category: "AIEnrichment"
        )
        defer {
            let summary = "AI补全结束《\(draft.title)》总耗时=\(Self.seconds(totalClock.now - totalStart))s "
                + "状态=\(finalStatus) 总tokens=\(usage.total.map(String.init) ?? "?")"
            switch finalStatus {
            case .found, .noNewFields, .notFound, .notAttempted:
                AppLogger.info(summary, category: "AIEnrichment")
            case .validationRejected, .retryableFailure, .fatalFailure, .error, .cancelled:
                AppLogger.warning(summary, category: "AIEnrichment")
            }
        }
        defer {
            if !evidence.isEmpty {
                AppLogger.info(
                    AIResearchSourceValidator.verificationDisclaimer,
                    category: "AIEnrichment"
                )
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
            for (attempt, outputTokenBudget) in outputTokenBudgets.enumerated() {
                do {
                    let remainingTimeout = factClock.now.duration(to: factDeadline)
                    guard remainingTimeout > .zero else {
                        throw AIEnrichmentTimeoutError.timedOut
                    }
                    let response = try await complete(
                        stage: "事实检索 #\(attempt + 1)\(isPublicationFollowUp ? " 出版信息追问" : "") "
                            + "字段=\(requestedFacts.map(\.jsonKey).sorted().joined(separator: ",")) "
                            + "maxTokens=\(outputTokenBudget)",
                        request: AICompletionRequest(
                            messages: [
                                AIChatMessage(
                                    role: "system",
                                    content: AIEnrichmentContract.retrievalPrompt(
                                        for: current,
                                        targets: requestedFacts,
                                        isPublicationFollowUp: isPublicationFollowUp,
                                        usesSearchReferences: config.supportsBailianSearchReferences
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
                            requiresSearchReferences: config.supportsBailianSearchReferences
                        ),
                        timeout: remainingTimeout
                    )
                    guard factClock.now < factDeadline else {
                        throw AIEnrichmentTimeoutError.timedOut
                    }
                    usage.add(response.usage)
                    if response.reachedOutputLimit {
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
                    if merged != draft {
                        finalStatus = .found
                    } else if !validated.rejections.isEmpty || !rejections.isEmpty {
                        finalStatus = .validationRejected("AI 返回字段未通过证据或格式验证")
                    } else {
                        finalStatus = .noNewFields
                    }
                    current = merged
                    evidence.merge(validated.evidence) { _, new in new }
                    rejections.merge(validated.rejections) { _, new in new }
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
                    AppLogger.warning("事实检索 #\(attempt + 1) 响应未通过协议校验: \(error.localizedDescription)", category: "AIEnrichment")
                    if error == .unsuccessfulStatus {
                        finalStatus = .validationRejected(error.localizedDescription)
                        if attempt + 1 < outputTokenBudgets.count {
                            continue
                        }
                        break
                    }
                    finalStatus = .validationRejected(error.localizedDescription)
                    if error.isIdentityMismatch {
                        // The full reason is in the status; fields only note why they were not used.
                        for field in requestedFacts where rejections[field] == nil {
                            rejections[field] = Self.identityRejectedFieldMessage
                        }
                    }
                    if error == .invalidJSON, attempt + 1 < outputTokenBudgets.count {
                        continue
                    }
                    break
                } catch {
                    usage.add(.unknown)
                    finalStatus = Self.status(for: error)
                    if case .cancelled = finalStatus {
                        return AIEnrichmentOutcome(
                            draft: current,
                            status: finalStatus,
                            evidence: evidence,
                            rejections: rejections,
                            tokenUsage: usage
                        )
                    }
                    break
                }
            }

            switch finalStatus {
            case .retryableFailure, .fatalFailure, .cancelled, .error:
                return AIEnrichmentOutcome(
                    draft: current,
                    status: finalStatus,
                    evidence: evidence,
                    rejections: rejections,
                    tokenUsage: usage
                )
            case .notAttempted, .found, .noNewFields, .notFound, .validationRejected:
                break
            }
        }

        if targets.contains(.aiIntroduction), current.missingFields.contains(.aiIntroduction) {
            let factStatus = finalStatus
            let completionTokenBudgets = [12_288, 16_384]
            let thinkingBudget = 4_096
            var previousFailure: String?
            for (attempt, completionTokenBudget) in completionTokenBudgets.enumerated() {
                do {
                    let response = try await complete(
                        stage: "AI简介 #\(attempt + 1)\(previousFailure == nil ? "" : " 带失败原因重写") "
                            + "maxTokens=\(completionTokenBudget) thinking=\(thinkingBudget)",
                        request: AICompletionRequest(
                            messages: [
                                AIChatMessage(
                                    role: "user",
                                    content: AIIntroductionContract.prompt(
                                        for: current,
                                        previousFailure: previousFailure
                                    )
                                )
                            ],
                            maximumCompletionTokens: completionTokenBudget,
                            enableThinking: true,
                            thinkingBudget: thinkingBudget,
                            timeoutInterval: Self.timeInterval(from: introductionTimeout)
                        ),
                        timeout: introductionTimeout
                    )
                    usage.add(response.usage)
                    if response.reachedOutputLimit {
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
                        endpoint: config.endpoint
                    )
                    let candidate = BookDraft(
                        title: "",
                        author: "",
                        aiIntroduction: validated.text
                    )
                    current = current.fillingMissingFields(from: candidate, limitedTo: [.aiIntroduction])
                    evidence[.aiIntroduction] = validated.sources
                    rejections.removeValue(forKey: .aiIntroduction)
                    AppLogger.info(
                        "AI简介 #\(attempt + 1) 通过校验 正文字数=\(validated.text.count) 来源数=\(validated.sources.count)",
                        category: "AIEnrichment"
                    )
                    if case .validationRejected = factStatus {
                        finalStatus = factStatus
                    } else {
                        finalStatus = .found
                    }
                    break
                } catch let error as AIIntroductionValidationError {
                    AppLogger.warning(
                        "AI简介 #\(attempt + 1) 未通过校验: \(error.localizedDescription)",
                        category: "AIEnrichment"
                    )
                    previousFailure = error.localizedDescription
                    rejections[.aiIntroduction] = error.localizedDescription
                    finalStatus = .validationRejected(error.localizedDescription)
                    // The book identity is fixed input; a rewrite cannot repair it.
                    if error.isIdentityMismatch || attempt + 1 == completionTokenBudgets.count { break }
                } catch {
                    usage.add(.unknown)
                    finalStatus = Self.status(for: error)
                    break
                }
            }
        }

        return AIEnrichmentOutcome(
            draft: current,
            status: finalStatus,
            evidence: evidence,
            rejections: rejections,
            tokenUsage: usage
        )
    }

    private func complete(
        stage: String,
        request: AICompletionRequest,
        timeout: Duration
    ) async throws -> AICompletionResponse {
        let clock = ContinuousClock()
        let start = clock.now
        AppLogger.info("[\(stage)] 开始 model=\(config.model) timeout=\(Int(Self.timeInterval(from: timeout)))s", category: "AIEnrichment")
        do {
            let response = try await AIEnrichmentDeadline.run(timeout: timeout) {
                try await client.complete(request: request, config: config)
            }
            AppLogger.info(
                "[\(stage)] 完成 耗时=\(Self.seconds(clock.now - start))s finish=\(response.finishReason) "
                    + "tokens in=\(response.usage.input.map(String.init) ?? "?") out=\(response.usage.output.map(String.init) ?? "?") "
                    + "total=\(response.usage.total.map(String.init) ?? "?") 内容字数=\(response.content.count)",
                category: "AIEnrichment"
            )
            return response
        } catch {
            AppLogger.warning("[\(stage)] 失败 耗时=\(Self.seconds(clock.now - start))s error=\(error)", category: "AIEnrichment")
            throw error
        }
    }

    private static func seconds(_ duration: Duration) -> String {
        String(format: "%.1f", timeInterval(from: duration))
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

    private static func status(for error: Error) -> LookupSourceStatus {
        if error is CancellationError { return .cancelled }
        if let error = error as? AIEnrichmentTimeoutError {
            return .retryableFailure(error.localizedDescription)
        }
        if let error = error as? AIClientError {
            switch error {
            case .unauthorized, .searchUnsupported, .credentialDestinationMismatch,
                    .endpointUnavailable, .modelUnavailable:
                return .fatalFailure(error.localizedDescription)
            case .server:
                return .retryableFailure(error.localizedDescription)
            case .rateLimited:
                return .fatalFailure(error.localizedDescription)
            case .invalidResponse, .requestTooLarge, .responseTooLarge:
                return .validationRejected(error.localizedDescription)
            }
        }
        if let error = error as? URLError {
            return .retryableFailure(error.localizedDescription)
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
        return .fatalFailure(error.localizedDescription)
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
