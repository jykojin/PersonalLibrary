import Foundation
import SwiftData

enum EnrichmentEntryPolicy {
    static func canStart(title: String, isbn: String?) -> Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(isbn ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

enum EnrichmentTaskLifecyclePolicy {
    /// SwiftUI does not guarantee whether `scenePhase` or `onDisappear` changes first.
    /// A disappearance is therefore never sufficient evidence of an explicit user cancellation.
    static func shouldCancelOnDisappear(isSceneActive _: Bool) -> Bool {
        false
    }
}

enum EnrichmentBatchPolicy {
    static func isCandidate(_ book: Book, bookType: BookType, mode: EnrichmentMode) -> Bool {
        pendingMode(for: book, bookType: bookType, requested: mode) != nil
    }

    static func pendingMode(for book: Book, bookType: BookType, requested mode: EnrichmentMode) -> EnrichmentMode? {
        guard !book.isArchived, book.bookType == bookType else { return nil }
        let needsMetadata = mode.usesTraditionalSources && book.lastEnrichmentDate == nil && book.needsEnrichment
        let needsAI = book.lastAIEnrichmentDate == nil
            && !mode.aiTargets(in: BookDraft(book: book).missingFields).isEmpty
        if needsMetadata { return needsAI ? .full : .traditionalOnly }
        guard needsAI else { return nil }
        return mode == .full ? .aiOnly : mode
    }

    static func interBookDelaySeconds(for mode: EnrichmentMode) -> UInt64 {
        mode.usesTraditionalSources ? 2 : 0
    }

    static func shouldShowAISettingsLink(isAIAvailable: Bool) -> Bool {
        !isAIAvailable
    }
}

enum AIEnrichmentAttemptPolicy {
    static func shouldRecordCompletion(for status: LookupSourceStatus) -> Bool {
        switch status {
        case .found, .noNewFields, .notFound, .validationRejected:
            return true
        case .notAttempted, .retryableFailure, .fatalFailure, .cancelled, .error:
            return false
        }
    }

    static func shouldStopBatch(for status: LookupSourceStatus) -> Bool {
        if case .fatalFailure = status { return true }
        return false
    }
}

enum MetadataEnrichmentAttemptPolicy {
    static func shouldRecordCompletion(for outcome: EnrichmentOutcome) -> Bool {
        let attemptedStatuses = outcome.sourceReports.map(\.status).filter { status in
            status != .notAttempted
        }
        guard !attemptedStatuses.isEmpty else { return false }
        if attemptedStatuses.contains(.found) { return true }
        if outcome.draft.missingBibliographicFields == [.translator] {
            // 原作可以没有译者。目录正常查完以后结束，临时失败仍可重试。
            return attemptedStatuses.allSatisfy { $0 == .notFound || $0 == .noNewFields }
        }
        return attemptedStatuses.allSatisfy { $0 == .notFound }
    }
}

/// 表单入口先把补全结果写进临时状态，用户点“保存”后才写 Book。
/// 这里累计本次编辑会话中已经到达终态的阶段，避免后一次补全覆盖前一次的完成标记。
struct EnrichmentManualCommitMarkers: Equatable, Sendable {
    private(set) var shouldRecordMetadataCompletion = false
    private(set) var shouldRecordAICompletion = false
    private var attemptedAIFields: Set<EnrichmentField> = []
    private var identity: BookDraft.Identity?

    func forDraft(_ draft: BookDraft) -> Self {
        identity == draft.identity ? self : Self()
    }

    mutating func record(_ outcome: EnrichmentOutcome, mode: EnrichmentMode, original: BookDraft? = nil) {
        self = forDraft(original ?? outcome.originalDraft)
        identity = outcome.draft.identity
        guard outcome.termination == .completed else { return }
        if mode.usesTraditionalSources,
           MetadataEnrichmentAttemptPolicy.shouldRecordCompletion(for: outcome) {
            shouldRecordMetadataCompletion = true
        }
        if AIEnrichmentAttemptPolicy.shouldRecordCompletion(for: outcome.aiStatus) {
            attemptedAIFields.formUnion(mode.aiTargets(in: outcome.originalDraft.missingFields))
            shouldRecordAICompletion = outcome.draft.missingFields.isSubset(of: attemptedAIFields)
        }
    }
}

enum EnrichmentBatchCommit {
    static func apply(
        _ outcome: EnrichmentOutcome,
        to book: Book,
        mode: EnrichmentMode,
        completedAt: Date = Date()
    ) {
        outcome.apply(to: book)

        guard outcome.termination == .completed else { return }
        if mode.usesTraditionalSources,
           MetadataEnrichmentAttemptPolicy.shouldRecordCompletion(for: outcome) {
            book.lastEnrichmentDate = completedAt
        }
        if AIEnrichmentAttemptPolicy.shouldRecordCompletion(for: outcome.aiStatus),
           mode != .aiBibliographyOnly || !outcome.draft.missingFields.contains(.aiIntroduction) {
            book.lastAIEnrichmentDate = completedAt
        }
    }
}

struct EnrichmentBookSnapshot: Equatable, Sendable {
    let draft: BookDraft
    let isWereadUserImported: Bool
}

enum EnrichmentBookPersistence {
    static func eligibleBatchSnapshot(
        for id: PersistentIdentifier,
        bookType: BookType,
        mode: EnrichmentMode,
        in container: ModelContainer
    ) throws -> (draft: BookDraft, mode: EnrichmentMode)? {
        guard let book = try activeBook(for: id, in: ModelContext(container)),
              let pending = EnrichmentBatchPolicy.pendingMode(for: book, bookType: bookType, requested: mode) else {
            return nil
        }
        return (BookDraft(book: book), pending)
    }

    static func activeSnapshot(
        for id: PersistentIdentifier,
        in container: ModelContainer
    ) -> EnrichmentBookSnapshot? {
        guard let book = try? activeBook(for: id, in: ModelContext(container)) else { return nil }
        return snapshot(of: book)
    }

    static func commitBatch(
        _ outcome: EnrichmentOutcome,
        to id: PersistentIdentifier,
        bookType: BookType,
        mode: EnrichmentMode,
        in container: ModelContainer,
        completedAt: Date = Date()
    ) throws -> EnrichmentOutcome? {
        let context = ModelContext(container)
        guard let book = try activeBook(for: id, in: context), book.bookType == bookType else {
            return nil
        }

        let current = BookDraft(book: book)
        guard current.hasSameBookIdentity(as: outcome.originalDraft) else { return nil }
        let rebased = outcome.rebased(on: current)
        EnrichmentBatchCommit.apply(rebased, to: book, mode: mode, completedAt: completedAt)
        try context.save()
        return rebased
    }

    static func commitWeRead(
        _ outcome: EnrichmentOutcome,
        to id: PersistentIdentifier,
        in container: ModelContainer,
        completedAt: Date = Date()
    ) throws -> EnrichmentOutcome? {
        let context = ModelContext(container)
        guard let book = try activeBook(for: id, in: context) else {
            return nil
        }

        let current = BookDraft(book: book)
        guard current.hasSameBookIdentity(as: outcome.originalDraft) else { return nil }
        let rebased = outcome.rebased(on: current)
        rebased.apply(to: book)
        if rebased.termination == .completed,
           AIEnrichmentAttemptPolicy.shouldRecordCompletion(for: rebased.aiStatus) {
            book.lastAIEnrichmentDate = completedAt
        }
        try context.save()
        return rebased
    }

    private static func activeBook(
        for id: PersistentIdentifier,
        in context: ModelContext
    ) throws -> Book? {
        var descriptor = FetchDescriptor<Book>(
            predicate: #Predicate { $0.persistentModelID == id }
        )
        descriptor.fetchLimit = 1
        guard let book = try context.fetch(descriptor).first,
              !book.isArchived else {
            return nil
        }
        return book
    }

    private static func snapshot(of book: Book) -> EnrichmentBookSnapshot {
        EnrichmentBookSnapshot(
            draft: BookDraft(book: book),
            isWereadUserImported: book.isWereadUserImported
        )
    }
}

struct EnrichmentBatchSummary: Equatable, Sendable {
    let totalCount: Int
    private(set) var completedCount = 0
    private(set) var savedBookCount = 0
    private(set) var noDataCount = 0
    private(set) var failureCount = 0
    private(set) var validationRejectedCount = 0
    private(set) var skippedCount = 0
    private(set) var cancelledCount = 0
    private(set) var lastIssue: String?
    private var tokenUsage = AITokenUsage.accumulator

    var inputTokens: Int? { tokenUsage.input }
    var outputTokens: Int? { tokenUsage.output }
    var totalTokens: Int? { tokenUsage.total }

    private var countMessage: String {
        "已处理 \(completedCount)/\(totalCount) 本，已更新书库 \(savedBookCount) 本\n"
            + "无新增 \(noDataCount)，失败 \(failureCount)，核验未通过 \(validationRejectedCount)，跳过 \(skippedCount)"
            + (cancelledCount == 0 ? "" : "，已停止 \(cancelledCount)")
    }

    var progressMessage: String {
        countMessage + "\n累计 Token：输入 \(tokenText(tokenUsage.input))，输出 \(tokenText(tokenUsage.output))，总计 \(tokenText(tokenUsage.total))"
    }

    mutating func record(_ outcome: EnrichmentOutcome) {
        countProcessed(outcome)
        if !outcome.changedFields.isEmpty { savedBookCount += 1 }
        let statuses = [outcome.aiStatus] + outcome.sourceReports.map(\.status)

        if outcome.termination == .cancelled || statuses.contains(.cancelled) {
            cancelledCount += 1
        } else if let failure = statuses.first(where: Self.isFailure) {
            failureCount += 1
            lastIssue = failure.displayText
        } else if let rejection = statuses.first(where: Self.isValidationRejected) {
            validationRejectedCount += 1
            lastIssue = rejection.displayText
        } else if let rejection = outcome.rejectionDetails.first {
            validationRejectedCount += 1
            lastIssue = "\(rejection.fieldName)：\(rejection.reason)"
        } else if outcome.changedFields.isEmpty {
            noDataCount += 1
        }
    }

    mutating func recordSkipped(_ outcome: EnrichmentOutcome? = nil) {
        countProcessed(outcome)
        skippedCount += 1
    }

    mutating func recordStorageFailure(_ outcome: EnrichmentOutcome? = nil, reason: String) {
        countProcessed(outcome)
        failureCount += 1
        lastIssue = (outcome == nil ? "读取书库失败。" : "更新书库失败。") + reason
    }

    private mutating func countProcessed(_ outcome: EnrichmentOutcome?) {
        completedCount += 1
        if let outcome, outcome.aiStatus != .notAttempted {
            tokenUsage.add(outcome.tokenUsage)
        }
    }

    var message: String {
        var parts = [countMessage]
        if let lastIssue {
            parts.append("最近一次问题：\(lastIssue)")
        }
        if tokenUsage.hasSamples {
            parts.append(
                "输入 \(tokenText(tokenUsage.input))，输出 \(tokenText(tokenUsage.output))，总计 \(tokenText(tokenUsage.total)) Token"
            )
        }
        return parts.joined(separator: "\n")
    }

    private func tokenText(_ value: Int?) -> String {
        value.map(String.init) ?? (tokenUsage.hasSamples ? "未知" : "0")
    }

    private static func isValidationRejected(_ status: LookupSourceStatus) -> Bool {
        if case .validationRejected = status { return true }
        return false
    }

    private static func isFailure(_ status: LookupSourceStatus) -> Bool {
        switch status {
        case .retryableFailure, .fatalFailure, .error:
            return true
        case .notAttempted, .found, .noNewFields, .notFound, .validationRejected, .cancelled:
            return false
        }
    }
}

enum WeReadEnrichmentPolicy {
    static func shouldDelayBeforeBook(
        hasPreviousWeReadNetworkCall: Bool,
        needsWeReadEnrichment: Bool,
        needsBookmarkFetch: Bool
    ) -> Bool {
        hasPreviousWeReadNetworkCall && (needsWeReadEnrichment || needsBookmarkFetch)
    }

    static func shouldDisplayTokenUsage(_ usage: AITokenUsage) -> Bool {
        usage.hasSamples
    }

    static func shouldProcess(
        isArchived: Bool = false,
        hasCompletedWeReadEnrichment: Bool,
        hasCompletedAIEnrichment: Bool,
        aiIntroductionMissing: Bool,
        notebookChanged: Bool
    ) -> Bool {
        !isArchived && (
            !hasCompletedWeReadEnrichment
            || (!hasCompletedAIEnrichment && aiIntroductionMissing)
            || notebookChanged
        )
    }

    static func mode(
        isUserImported: Bool,
        needsWeReadEnrichment: Bool,
        aiIntroductionMissing: Bool
    ) -> EnrichmentMode? {
        if isUserImported && (needsWeReadEnrichment || aiIntroductionMissing) {
            return .full
        }
        if aiIntroductionMissing {
            return .aiIntroductionOnly
        }
        return nil
    }
}
