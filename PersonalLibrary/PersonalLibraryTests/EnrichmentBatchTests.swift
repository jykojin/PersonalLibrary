import Foundation
import SwiftData
import Testing
@testable import PersonalLibrary

@Suite("Enrichment Batch Tests")
struct EnrichmentBatchTests {
    @Test("传统阶段完成后组合模式仍可补 AI 缺项")
    func combinedResumesAfterTraditional() {
        let book = Book(title: "纸书", author: "作者", bookType: .paper)
        book.lastEnrichmentDate = Date()
        #expect(EnrichmentBatchPolicy.isCandidate(book, bookType: .paper, mode: .full))
        #expect(EnrichmentBatchPolicy.pendingMode(for: book, bookType: .paper, requested: .full) == .aiOnly)
        book.lastAIEnrichmentDate = Date()
        #expect(!EnrichmentBatchPolicy.isCandidate(book, bookType: .paper, mode: .full))
    }

    @Test("只生成简介后仍允许整书批量补查缺失的书目资料")
    func introductionAloneLeavesBookEligibleForFullAIEnrichment() {
        let book = Book(title: "问道", author: "林泰")
        let original = BookDraft(book: book)
        var draft = original
        draft.aiIntroduction = "已核实的简介"
        let outcome = EnrichmentOutcome(originalDraft: original, draft: draft, aiStatus: .found)

        var markers = EnrichmentManualCommitMarkers()
        markers.record(outcome, mode: .aiIntroductionOnly)
        #expect(!markers.shouldRecordAICompletion)
        outcome.apply(to: book)
        #expect(EnrichmentBatchPolicy.isCandidate(book, bookType: book.bookType, mode: .aiOnly))

        // The existing background introduction queue still records its own terminal attempts.
        EnrichmentBatchCommit.apply(outcome, to: book, mode: .aiIntroductionOnly)
        #expect(book.lastAIEnrichmentDate != nil)
    }

    @Test("仅补书目保留后续简介机会，两种范围都完成后才记录整次 AI 尝试")
    func manualScopesAccumulateOnTheSameDraft() {
        var original = BookDraft(title: "", author: "", isbn: "9787516125250")
        var facts = original
        facts.title = "问道"
        var markers = EnrichmentManualCommitMarkers()
        markers.record(EnrichmentOutcome(originalDraft: original, draft: facts, aiStatus: .found), mode: .aiBibliographyOnly)
        #expect(!markers.shouldRecordAICompletion)

        var final = facts
        final.aiIntroduction = "简介"
        markers.record(EnrichmentOutcome(originalDraft: facts, draft: final, aiStatus: .found), mode: .aiIntroductionOnly)
        #expect(markers.shouldRecordAICompletion)
        original.isbn = "9787108036681"
        #expect(!markers.forDraft(original).shouldRecordAICompletion)
    }

    @Test("维护页重新进入时只能启动一个批量任务，结束后可再次启动")
    @MainActor
    func onlyOneMaintenanceBatchAtATime() async throws {
        let batches = BatchEnrichmentState()
        var requests = 0
        let first = try #require(batches.start { requests += 1 })
        #expect(batches.current())
        #expect(batches.start { requests += 1 } == nil)
        await first.value
        #expect(requests == 1)
        let next = try #require(batches.start { requests += 1 })
        await next.value
        #expect(requests == 2)
    }

    @Test("批量补全提交时保留并发手工编辑并写入无冲突字段")
    func batchCommitRebasesOnLatestBookValues() throws {
        let schema = Schema([
            Book.self,
            Bookshelf.self,
            PersonalLibrary.Tag.self,
            ReadingRecord.self,
            ImportRecord.self
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let book = Book(title: "并发编辑", author: "作者", bookType: .paper)
        context.insert(book)
        try context.save()

        let snapshot = try #require(try EnrichmentBookPersistence.eligibleBatchSnapshot(
            for: book.persistentModelID,
            bookType: .paper, mode: .full,
            in: container
        ))
        var enriched = snapshot.draft
        enriched.publisher = "AI 出版社"
        enriched.authorDescription = "AI 作者简介"
        let outcome = EnrichmentOutcome(originalDraft: snapshot.draft, draft: enriched)

        let editingContext = ModelContext(container)
        let edited = try #require(
            editingContext.model(for: book.persistentModelID) as? Book
        )
        edited.publisher = "用户出版社"
        try editingContext.save()

        let committed = try #require(try EnrichmentBookPersistence.commitBatch(
            outcome,
            to: book.persistentModelID,
            bookType: .paper, mode: .full,
            in: container
        ))

        #expect(committed.draft.publisher == "用户出版社")
        #expect(committed.draft.authorDescription == "AI 作者简介")
        let verified = try #require(
            ModelContext(container).model(for: book.persistentModelID) as? Book
        )
        #expect(verified.publisher == "用户出版社")
        #expect(verified.authorDescription == "AI 作者简介")
    }

    @Test("批量和微信 AI 在书目身份变更后丢弃旧字段及完成标记", arguments: [false, true], ["isbn", "title", "author"])
    func changedIdentityDiscardsPendingOutcome(weRead: Bool, field: String) throws {
        let schema = Schema([Book.self, Bookshelf.self, PersonalLibrary.Tag.self, ReadingRecord.self, ImportRecord.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let book = Book(title: "甲书", author: "甲作者", isbn: "9780000000019")
        context.insert(book)
        try context.save()
        let original = BookDraft(book: book)
        var candidate = original
        candidate.totalPages = 411
        candidate.aiIntroduction = "旧版本简介"
        let outcome = EnrichmentOutcome(originalDraft: original, draft: candidate, aiStatus: .found)
        switch field {
        case "isbn": book.isbn = "9780000000026"
        case "title": book.title = "乙书"
        default: book.author = "乙作者"
        }
        try context.save()
        let id = book.persistentModelID
        let result = try weRead
            ? EnrichmentBookPersistence.commitWeRead(outcome, to: id, in: container)
            : EnrichmentBookPersistence.commitBatch(outcome, to: id, bookType: .paper, mode: .full, in: container)
        #expect(result == nil)
        let latest = try #require(ModelContext(container).fetch(FetchDescriptor<Book>()).first)
        #expect(latest.totalPages == 0)
        #expect(latest.bookIntroduction == nil)
        #expect(latest.lastAIEnrichmentDate == nil)
    }

    @Test("批量补全在外发和提交前都重新检查归档状态")
    func archivedBookIsRejectedAtBothPersistenceBoundaries() throws {
        let schema = Schema([
            Book.self,
            Bookshelf.self,
            PersonalLibrary.Tag.self,
            ReadingRecord.self,
            ImportRecord.self
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let book = Book(title: "等待批量补全", author: "作者", bookType: .paper)
        context.insert(book)
        try context.save()

        let snapshot = try #require(try EnrichmentBookPersistence.eligibleBatchSnapshot(
            for: book.persistentModelID,
            bookType: .paper, mode: .full,
            in: container
        ))
        var enriched = snapshot.draft
        enriched.publisher = "外部出版社"
        let outcome = EnrichmentOutcome(originalDraft: snapshot.draft, draft: enriched)

        let archiveContext = ModelContext(container)
        let archived = try #require(
            archiveContext.model(for: book.persistentModelID) as? Book
        )
        archived.isArchived = true
        try archiveContext.save()

        #expect(try EnrichmentBookPersistence.eligibleBatchSnapshot(
            for: book.persistentModelID,
            bookType: .paper, mode: .full,
            in: container
        ) == nil)
        #expect(try EnrichmentBookPersistence.commitBatch(
            outcome,
            to: book.persistentModelID,
            bookType: .paper, mode: .full,
            in: container
        ) == nil)

        let verified = try #require(
            ModelContext(container).model(for: book.persistentModelID) as? Book
        )
        #expect(verified.publisher == nil)
    }

    @Test("批量补全遇到已删除图书时安全拒绝读取和提交")
    func deletedBookIsRejectedAtBothPersistenceBoundaries() throws {
        let schema = Schema([
            Book.self,
            Bookshelf.self,
            PersonalLibrary.Tag.self,
            ReadingRecord.self,
            ImportRecord.self
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let book = Book(title: "等待删除", author: "作者", bookType: .paper)
        context.insert(book)
        try context.save()
        let id = book.persistentModelID
        let original = BookDraft(book: book)
        var enriched = original
        enriched.publisher = "不应写入"
        let outcome = EnrichmentOutcome(originalDraft: original, draft: enriched)

        context.delete(book)
        try context.save()

        #expect(EnrichmentBookPersistence.activeSnapshot(for: id, in: container) == nil)
        #expect(try EnrichmentBookPersistence.commitBatch(
            outcome,
            to: id,
            bookType: .paper, mode: .full,
            in: container
        ) == nil)
    }

    @Test("两类批量入口均按所选载体筛选", arguments: [EnrichmentMode.full, .traditionalOnly, .aiOnly])
    func candidateScopeFollowsBookType(mode: EnrichmentMode) {
        for target in [BookType.paper, .ebook] {
            for type in BookType.allCases {
                let book = Book(title: "示例", author: "作者", bookType: type)
                #expect(EnrichmentBatchPolicy.isCandidate(book, bookType: target, mode: mode) == (target == type))
                book.isArchived = true
                #expect(!EnrichmentBatchPolicy.isCandidate(book, bookType: target, mode: mode))
            }
        }
    }

    @Test("普通批量保留两秒节奏，AI 批量不额外等待")
    func choosesInterBookDelayByMode() {
        #expect(EnrichmentBatchPolicy.interBookDelaySeconds(for: .full) == 2)
        #expect(EnrichmentBatchPolicy.interBookDelaySeconds(for: .aiOnly) == 0)
        #expect(EnrichmentBatchPolicy.interBookDelaySeconds(for: .aiIntroductionOnly) == 0)
    }

    @Test("AI 不可用时批量页显示设置引导")
    func showsAISettingsGuidanceOnlyWhenUnavailable() {
        #expect(EnrichmentBatchPolicy.shouldShowAISettingsLink(isAIAvailable: false))
        #expect(!EnrichmentBatchPolicy.shouldShowAISettingsLink(isAIAvailable: true))
    }

    @Test("只有 AI 终态结果才记录完成时间，认证和网络失败保留重试机会")
    func recordsOnlyTerminalAIAttempts() {
        #expect(AIEnrichmentAttemptPolicy.shouldRecordCompletion(for: .found))
        #expect(AIEnrichmentAttemptPolicy.shouldRecordCompletion(for: .notFound))
        #expect(AIEnrichmentAttemptPolicy.shouldRecordCompletion(for: .validationRejected("证据不足")))

        #expect(!AIEnrichmentAttemptPolicy.shouldRecordCompletion(for: .fatalFailure("认证失败")))
        #expect(!AIEnrichmentAttemptPolicy.shouldRecordCompletion(for: .retryableFailure("网络超时")))
        #expect(!AIEnrichmentAttemptPolicy.shouldRecordCompletion(for: .cancelled))
        #expect(!AIEnrichmentAttemptPolicy.shouldRecordCompletion(for: .notAttempted))

        #expect(AIEnrichmentAttemptPolicy.shouldStopBatch(for: .fatalFailure("认证失败")))
        #expect(!AIEnrichmentAttemptPolicy.shouldStopBatch(for: .retryableFailure("网络超时")))
        #expect(!AIEnrichmentAttemptPolicy.shouldStopBatch(for: .validationRejected("证据不足")))
    }

    @Test("普通批量只有全部已尝试来源形成终态时记录完成")
    func recordsOnlyTerminalMetadataAttempts() {
        let original = BookDraft(title: "书名", author: "作者")
        var filled = original
        filled.authorDescription = "本地作者简介"

        #expect(!MetadataEnrichmentAttemptPolicy.shouldRecordCompletion(for: EnrichmentOutcome(
            originalDraft: original,
            draft: filled,
            sourceReports: [MetadataSourceReport(source: .douban, status: .retryableFailure("超时"))]
        )))
        #expect(MetadataEnrichmentAttemptPolicy.shouldRecordCompletion(for: EnrichmentOutcome(
            originalDraft: original,
            draft: original,
            sourceReports: [MetadataSourceReport(source: .douban, status: .found)]
        )))
        #expect(MetadataEnrichmentAttemptPolicy.shouldRecordCompletion(for: EnrichmentOutcome(
            originalDraft: original,
            draft: original,
            sourceReports: [
                MetadataSourceReport(source: .douban, status: .notFound),
                MetadataSourceReport(source: .goodreads, status: .notFound),
                MetadataSourceReport(source: .openLibrary, status: .notFound)
            ]
        )))
        #expect(MetadataEnrichmentAttemptPolicy.shouldRecordCompletion(for: EnrichmentOutcome(
            originalDraft: original,
            draft: original,
            sourceReports: [
                MetadataSourceReport(source: .douban, status: .found),
                MetadataSourceReport(source: .goodreads, status: .retryableFailure("超时"))
            ]
        )))

        for status in [
            LookupSourceStatus.retryableFailure("超时"),
            .fatalFailure("失败"),
            .validationRejected("身份不符"),
            .cancelled
        ] {
            #expect(!MetadataEnrichmentAttemptPolicy.shouldRecordCompletion(for: EnrichmentOutcome(
                originalDraft: original,
                draft: original,
                sourceReports: [MetadataSourceReport(source: .douban, status: status)]
            )))
        }
    }

    @Test("批量取消保留当前书已返回字段但不记录未完成阶段")
    func cancellationCommitsReturnedFieldsWithoutCompletionDates() {
        let book = Book(title: "书名", author: "作者")
        let original = BookDraft(book: book)
        var filled = original
        filled.publisher = "出版社"
        let outcome = EnrichmentOutcome(
            originalDraft: original,
            draft: filled,
            sourceReports: [MetadataSourceReport(source: .douban, status: .found)],
            aiStatus: .cancelled,
            termination: .cancelled
        )

        EnrichmentBatchCommit.apply(outcome, to: book, mode: .full, completedAt: Date())

        #expect(book.publisher == "出版社")
        #expect(book.lastEnrichmentDate == nil)
        #expect(book.lastAIEnrichmentDate == nil)
    }

    @Test("批量汇总区分成功、无资料、失败、验证拒绝并累计 Token")
    func summarizesBatchOutcomes() {
        let original = BookDraft(title: "书名", author: "作者")
        var filled = original
        filled.publisher = "出版社"

        var summary = EnrichmentBatchSummary(totalCount: 4)
        summary.record(EnrichmentOutcome(
            originalDraft: original,
            draft: filled,
            aiStatus: .found,
            tokenUsage: AITokenUsage(input: 4, output: 6, total: 10)
        ))
        summary.record(EnrichmentOutcome(
            originalDraft: original,
            draft: original,
            aiStatus: .notFound,
            tokenUsage: AITokenUsage(input: 0, output: 0, total: 0)
        ))
        summary.record(EnrichmentOutcome(
            originalDraft: original,
            draft: original,
            aiStatus: .retryableFailure("超时"),
            tokenUsage: AITokenUsage(input: 0, output: 0, total: 0)
        ))
        summary.record(EnrichmentOutcome(
            originalDraft: original,
            draft: original,
            aiStatus: .validationRejected("证据不足"),
            tokenUsage: AITokenUsage(input: 3, output: 2, total: 5)
        ))

        #expect(summary.completedCount == 4)
        #expect(summary.savedBookCount == 1)
        #expect(summary.noDataCount == 1)
        #expect(summary.failureCount == 1)
        #expect(summary.validationRejectedCount == 1)
        #expect(summary.inputTokens == 7)
        #expect(summary.outputTokens == 8)
        #expect(summary.totalTokens == 15)
        #expect(summary.message.hasSuffix("输入 7，输出 8，总计 15 Token"))
    }

    @Test("批量运行中实时展示已处理数量、分类统计和累计 Token")
    func presentsLiveBatchSummary() {
        let original = BookDraft(title: "书名", author: "作者")
        var filled = original
        filled.publisher = "出版社"
        var summary = EnrichmentBatchSummary(totalCount: 2)

        #expect(summary.progressMessage == "已处理 0/2 本，已更新书库 0 本\n无新增 0，失败 0，核验未通过 0，跳过 0\n累计 Token：输入 0，输出 0，总计 0")

        summary.record(EnrichmentOutcome(
            originalDraft: original,
            draft: filled,
            aiStatus: .found,
            tokenUsage: AITokenUsage(input: 4, output: 6, total: 10)
        ))

        #expect(summary.progressMessage == "已处理 1/2 本，已更新书库 1 本\n无新增 0，失败 0，核验未通过 0，跳过 0\n累计 Token：输入 4，输出 6，总计 10")
    }

    @Test("批量 Token 累计溢出时饱和而不崩溃")
    func saturatesBatchTokenOverflow() {
        let draft = BookDraft(title: "书名", author: "作者")
        var summary = EnrichmentBatchSummary(totalCount: 2)

        summary.record(EnrichmentOutcome(
            originalDraft: draft,
            draft: draft,
            aiStatus: .found,
            tokenUsage: AITokenUsage(input: Int.max, output: Int.max, total: Int.max)
        ))
        summary.record(EnrichmentOutcome(
            originalDraft: draft,
            draft: draft,
            aiStatus: .found,
            tokenUsage: AITokenUsage(input: 1, output: 1, total: 1)
        ))

        #expect(summary.inputTokens == Int.max)
        #expect(summary.outputTokens == Int.max)
        #expect(summary.totalTokens == Int.max)
    }

    @Test("跳过及保存失败的批量结果均计入进度和用量，但不能算作已更新")
    func uncommittedOutcomesDoNotCountAsSaved() {
        let original = BookDraft(title: "书名", author: "作者")
        var filled = original
        filled.publisher = "出版社"
        let outcome = EnrichmentOutcome(
            originalDraft: original, draft: filled, aiStatus: .found,
            tokenUsage: AITokenUsage(input: 4, output: 6, total: 10)
        )
        var summary = EnrichmentBatchSummary(totalCount: 3)
        summary.recordSkipped()
        summary.recordSkipped(outcome)
        summary.recordStorageFailure(outcome, reason: "空间不足")

        #expect(summary.completedCount == 3)
        #expect(summary.savedBookCount == 0)
        #expect(summary.skippedCount == 2)
        #expect(summary.failureCount == 1)
        #expect(summary.totalTokens == 20)
        #expect(summary.message.contains("更新书库失败"))
    }

    @Test("读取书库失败与取消有独立计数，取消前已写入的资料仍计入更新")
    func distinguishesStorageErrorsFromSkippedAndCancelled() {
        let original = BookDraft(title: "书名", author: "作者")
        var filled = original
        filled.publisher = "出版社"
        var summary = EnrichmentBatchSummary(totalCount: 2)
        summary.recordStorageFailure(reason: "无法读取")
        summary.record(EnrichmentOutcome(
            originalDraft: original, draft: filled, aiStatus: .cancelled, termination: .cancelled
        ))
        #expect(summary.completedCount == 2)
        #expect(summary.savedBookCount == 1)
        #expect(summary.failureCount == 1)
        #expect(summary.skippedCount == 0)
        #expect(summary.cancelledCount == 1)
        #expect(summary.message.contains("读取书库失败"))
    }

    @Test("任一次 AI 调用未返回 usage 时累计 Token 保持未知")
    func unknownTokenUsageDoesNotBecomeZeroOrPartialTotal() {
        let draft = BookDraft(title: "书名", author: "作者")
        var summary = EnrichmentBatchSummary(totalCount: 2)
        summary.record(EnrichmentOutcome(
            originalDraft: draft,
            draft: draft,
            aiStatus: .found,
            tokenUsage: AITokenUsage(input: 4, output: 6, total: 10)
        ))
        summary.record(EnrichmentOutcome(
            originalDraft: draft,
            draft: draft,
            aiStatus: .found,
            tokenUsage: .unknown
        ))

        let inputTokens: Int? = summary.inputTokens
        let outputTokens: Int? = summary.outputTokens
        let totalTokens: Int? = summary.totalTokens
        #expect(inputTokens == nil)
        #expect(outputTokens == nil)
        #expect(totalTokens == nil)
        #expect(summary.progressMessage.contains("输入 未知，输出 未知，总计 未知"))
        #expect(!summary.progressMessage.contains("总计 10"))
    }

    @Test("普通来源已写入但 AI 中断时同时报告已更新书数与失败原因")
    func reportsSavedChangesWhenAIFails() {
        let original = BookDraft(title: "书名", author: "作者")
        var partiallyFilled = original
        partiallyFilled.publisher = "普通来源出版社"
        var summary = EnrichmentBatchSummary(totalCount: 1)

        summary.record(EnrichmentOutcome(
            originalDraft: original,
            draft: partiallyFilled,
            sourceReports: [MetadataSourceReport(source: .douban, status: .found)],
            aiStatus: .fatalFailure("API Key 或权限无效")
        ))

        #expect(summary.savedBookCount == 1)
        #expect(summary.failureCount == 1)
        #expect(summary.message.contains("API Key 或权限无效"))
    }
}
