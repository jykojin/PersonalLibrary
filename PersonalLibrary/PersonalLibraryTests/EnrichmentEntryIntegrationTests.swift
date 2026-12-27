import Foundation
import Testing
import SwiftUI
import UIKit
@testable import PersonalLibrary

@Suite("Enrichment Entry Integration Tests")
struct EnrichmentEntryIntegrationTests {
    @Test("查询详情只列出已采用字段的不同来源页面")
    func adoptedFieldEvidence() throws {
        let original = BookDraft(title: "测试图书", author: "测试作者")
        var found = original
        found.publisher = "资料出版社"
        found.translator = "资料译者"
        found.price = "20"
        let first = try #require(URL(string: "https://catalog.example/books/1"))
        let second = try #require(URL(string: "https://catalog.example/books/2"))
        let localFile = URL(fileURLWithPath: "/fixture/catalogue.html")
        let outcome = EnrichmentOutcome(originalDraft: original, draft: found,
            evidence: [.publisher: [first, first, localFile, second], .translator: [first], .price: [second]])
        var current = original
        current.translator = "手填译者"
        let report = WeReadFormReport(filledFields: ["定价"])
        let feedback = EnrichmentFormResult(outcome: outcome, applied: outcome.rebased(on: current), weRead: report)
        #expect(feedback.sourceLinks.map(\.field) == [.publisher, .publisher])
        #expect(feedback.sourceLinks.map(\.url) == [first, second])
    }

    @Test("打开 Web 导入会沿用设置页登录，过期才回到扫码，网络错误可重试")
    func resumeWebImportSession() async throws {
        let http = ImportShelfHTTP()
        let web = WeReadService(httpClient: http, session: CredentialStorageFixture().launch(key: KeychainService.wereadCookieKey))
        let unopened = WeReadImportSession(provider: web, service: web)
        guard case .needsLogin = await unopened.openShelf(mode: .web) else {
            Issue.record("未登录时应提示扫码"); return
        }
        #expect(await http.calls == 0)
        try await web.setCookies("wr_vid=100; wr_skey=fixture")
        let session = WeReadImportSession(provider: web, service: web)
        let id = session.generation
        guard case .loaded(let items) = await session.openShelf(mode: .web) else {
            Issue.record("已登录用户未看到原连接书架"); return
        }
        #expect(items.map(\.id) == ["book1"])
        await http.respond(with: 503)
        guard case .failed = await session.openShelf(mode: .web) else {
            Issue.record("网络错误应保留重试入口"); return
        }
        await http.respond(with: 200)
        guard case .loaded = await session.openShelf(mode: .web) else {
            Issue.record("重试后应恢复书架"); return
        }
        #expect(web.authorizationGeneration == id)
        await http.respond(with: 401)
        guard case .needsLogin = await session.openShelf(mode: .web) else {
            Issue.record("认证失效应回到登录"); return
        }
    }

    @Test("微信书架预览通过封面下载器取图")
    @MainActor func importRowUsesCoverDownloader() async throws {
        var requested: [String] = []
        var cancelledFirst = false
        let first = URL(fileURLWithPath: "/fixture/first-cover.jpg").absoluteString
        let second = URL(fileURLWithPath: "/fixture/second-cover.jpg").absoluteString
        func row(cover: String) -> WeReadBookRow {
            WeReadBookRow(item: .init(id: "book", title: "合成书", author: "作者", cover: cover),
                downloadCover: { url in
                    requested.append(url)
                    if url == first {
                        do { try await Task.sleep(for: .seconds(15)) }
                        catch { cancelledFirst = Task.isCancelled }
                    }
                    return nil
                }, onToggle: {})
        }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: row(cover: first))
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        for _ in 0..<80 where requested.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
        try #require(requested == [first])
        host.rootView = row(cover: second)
        for _ in 0..<80 where !cancelledFirst || requested.count < 2 { try await Task.sleep(for: .milliseconds(25)) }
        #expect(cancelledFirst)
        #expect(requested == [first, second])
    }

    @Test("补全中的预览跟随当前表单，输入到一半的数字和换书后的结果不显示")
    func previewRespectsCurrentFormAndIdentity() throws {
        let original = BookDraft(title: "", author: "", isbn: "9787516125250")
        var found = original
        found.title = "问道"
        found.publisher = "中国社会科学出版社"
        found.totalPages = 670
        found.publishDate = PublicationDateParser.parse("2013-06")
        let pending = EnrichmentOutcome(originalDraft: original, draft: found)
        var form = original
        form.publisher = "手动填写"
        let preview = try #require(EnrichmentFactsPreview(pending, for: form, pageText: "6?", publicationDateText: "201"))
        #expect(preview.fields.map(\.id) == [.title])
        #expect(preview.fields.map(\.value) == ["问道"])
        form.isbn = "9787559860774"
        #expect(EnrichmentFactsPreview(pending, for: form, pageText: "") == nil)
    }

    @Test("身份对照只出现在可展开的本机详情，长书名会截短")
    func identityComparisonStaysInLocalDetails() throws {
        let draft = BookDraft(title: "当前书名", author: "共同作者")
        let candidate = String(repeating: "长", count: 81) + "末尾标记"
        let comparison = try #require(BookIdentityMatcher.mismatchReason(
            requestedTitle: draft.title, requestedAuthor: draft.author, requestedISBN: nil,
            candidateTitle: candidate, candidateAuthor: draft.author, candidateISBN: nil
        ))
        let reason = "身份不匹配：书名不一致"
        let outcome = EnrichmentOutcome(
            originalDraft: draft, draft: draft, aiStatus: .validationRejected(reason),
            aiIssues: [.init(stage: .facts, reason: reason, recovery: .checkBookIdentity, comparison: comparison)]
        )
        let feedback = EnrichmentFormResult(outcome: outcome, applied: outcome)
        #expect(feedback.identityComparisonDetails == [
            "核实书目 · 书名不一致\n当前书目：当前书名\n候选书目：" + String(repeating: "长", count: 80) + "…"
        ])
        #expect(![feedback.headline, feedback.issue, feedback.nextStep, feedback.aiStatusDetail, outcome.aiStatus.displayText]
            .compactMap { $0 }.contains { $0.contains(draft.title) || $0.contains("末尾标记") })
        var summary = EnrichmentBatchSummary(totalCount: 1)
        summary.record(outcome)
        #expect(!summary.message.contains(draft.title))
        #expect(!summary.message.contains("末尾标记"))
    }

    @Test("页面消失不取消补全，取消必须来自明确用户操作")
    func viewDisappearanceDoesNotCancelEnrichment() {
        #expect(!EnrichmentTaskLifecyclePolicy.shouldCancelOnDisappear(isSceneActive: false))
        #expect(!EnrichmentTaskLifecyclePolicy.shouldCancelOnDisappear(isSceneActive: true))
    }

    @MainActor
    @Test("后台额度到期只释放系统租约，不取消正在等待的补全")
    func backgroundExpirationDoesNotCancelEnrichment() async {
        let host = RecordingBackgroundTaskManager()
        let gate = BackgroundOperationGate()
        let execution = EnrichmentBackgroundExecution(taskManager: host)

        let operation = Task {
            await execution.run(named: "test-enrichment") {
                await gate.waitForRelease()
                return 42
            }
        }

        await gate.waitUntilStarted()
        host.expireCurrentTask()

        #expect(host.endedTaskCount == 1)
        #expect(!operation.isCancelled)

        await gate.release()
        #expect(await operation.value == 42)
        #expect(host.endedTaskCount == 1)
    }

    @Test("补全返回时保留请求期间的用户编辑并写入其余新字段")
    func preservesConcurrentFormEdits() {
        let date = PublicationDateParser.parse("2024-03")
        let original = BookDraft(title: "示例图书", author: "示例作者")
        var enriched = original
        enriched.translator = "候选译者"
        enriched.publisher = "候选出版社"
        enriched.publishDate = date
        enriched.bookDescription = "候选图书简介"
        enriched.authorDescription = "候选作者简介"
        enriched.aiIntroduction = "候选 AI简介"
        let outcome = EnrichmentOutcome(
            originalDraft: original, draft: enriched,
            sourceReports: [.init(source: .goodreads, status: .found)],
            fieldSources: [.translator: "当当", .publisher: "豆瓣"],
            evidence: [.aiIntroduction: [URL(string: "https://example.org/catalogue")!]]
        )
        var formNow = original
        formNow.publisher = "用户刚刚输入的出版社"

        let rebased = outcome.rebased(on: formNow)

        #expect(rebased.originalDraft == formNow)
        #expect(rebased.draft.publisher == "用户刚刚输入的出版社")
        #expect(rebased.draft.translator == "候选译者")
        #expect(rebased.draft.publishDate == date)
        #expect(rebased.draft.bookDescription == "候选图书简介")
        #expect(rebased.draft.authorDescription == "候选作者简介")
        #expect(rebased.draft.aiIntroduction == "候选 AI简介")
        #expect(!rebased.changedFields.contains(.publisher))
        let feedback = EnrichmentFormResult(outcome: outcome, applied: rebased)
        #expect(feedback.filledFields == ["译者", "出版日期", "图书简介", "作者简介", "AI简介"])
        #expect(feedback.fieldsWithSources == ["译者（当当）", "出版日期", "图书简介", "作者简介", "AI简介（AI 联网检索）"])
        #expect(feedback.preservedFields == ["出版社"])
    }

    @Test("编辑页部分成功：本地作者简介已填，AI 缺少回复时说明具体步骤，支持先保存再重试")
    func explainsPartialSuccessAndInvalidAIResponse() async {
        let original = BookDraft(
            title: "示例图书", author: "示例作者", translator: "示例译者",
            publisher: "示例出版社", publishDate: Date(), totalPages: 240,
            price: "¥48.00", bookDescription: "已有图书简介"
        )
        let coordinator = EnrichmentCoordinator(
            metadataLookup: SequentialBookMetadataLookup(sources: []),
            aiEnricher: AIEnrichmentService(
                client: MissingChoicesAIClient(),
                config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
            )
        )
        let outcome = await coordinator.enrich(original, mode: .full, localAuthorDescription: "已有作者资料")
        let feedback = EnrichmentFormResult(outcome: outcome, applied: outcome.rebased(on: original))

        #expect(feedback.headline == "部分补全，已填入 1 项")
        #expect(feedback.fieldsWithSources == ["作者简介（本地书库）"])
        #expect(feedback.issue == "AI 简介未生成。\(AIClientError.missingChoices.localizedDescription)")
        #expect(feedback.aiStatusDetail == nil)
        #expect(feedback.saveNotice?.contains("保存") == true)
        #expect(feedback.nextStep?.contains("重试") == true)
        #expect(feedback.nextStep?.contains("核对书名") == false)
        #expect(feedback.showsConfigurationLink)
    }

    @Test("扫码已补出版日期和封面时直接列出成果，重试只需生成简介")
    func scanShowsSavableFieldsAfterIntroductionFailure() {
        let draft = BookDraft(title: "春天存留", author: "沈书枝", isbn: "9787575314237")
        var filled = draft
        filled.publishDate = PublicationDateParser.parse("2026-09")
        let reason = AIIntroductionValidationError.invalidSchema.localizedDescription
        let explanation = "AI 返回的内容不完整，暂时无法生成简介。"
        let outcome = EnrichmentOutcome(originalDraft: draft, draft: filled,
            aiStatus: .validationRejected(reason),
            aiIssues: [.init(stage: .introduction, reason: reason, recovery: .retryContent, readerExplanation: explanation)])
        var feedback = EnrichmentFormResult(outcome: outcome, applied: outcome)
        feedback.coverStatus = .found
        #expect(feedback.headline == "已填入出版日期和封面")
        #expect(feedback.saveNotice?.contains("保存") == true)
        #expect(feedback.issue == explanation)
        #expect(feedback.aiStatusDetail?.contains(reason) == true)
        #expect(feedback.retryMode == .aiIntroductionOnly)
        #expect(feedback.nextStep == nil)
    }

    @Test("简介正文未通过校验时说明具体原因，并提示重新生成")
    func rejectedIntroductionOffersRegeneration() {
        let draft = BookDraft(title: "中国思想史", author: "葛兆光")
        let reason = AIIntroductionValidationError.missingBookTitle.localizedDescription
        let outcome = EnrichmentOutcome(
            originalDraft: draft, draft: draft, aiStatus: .validationRejected(reason),
            aiIssues: [.init(stage: .introduction, reason: reason, recovery: .retryContent)],
            rejections: [.aiIntroduction: reason]
        )
        let feedback = EnrichmentFormResult(outcome: outcome, applied: outcome, mode: .aiIntroductionOnly)

        #expect(feedback.headline == "简介暂未生成")
        #expect(feedback.issue == reason)
        #expect(feedback.retryMode == .aiIntroductionOnly)
        #expect(feedback.nextStep == nil)
        #expect(!feedback.showsConfigurationLink)
    }

    @Test("只补到封面时能看到成果并保存，同时保留简介的具体拒绝原因")
    func foundCoverSurvivesRejectedIntroduction() {
        let draft = BookDraft(title: "小动物学历史", author: "李鸣飞")
        let reason = AIIntroductionValidationError.missingBookTitle.localizedDescription
        let outcome = EnrichmentOutcome(originalDraft: draft, draft: draft, aiStatus: .validationRejected(reason),
                                        aiIssues: [.init(stage: .introduction, reason: reason, recovery: .retryContent)])
        var feedback = EnrichmentFormResult(outcome: outcome, applied: outcome)
        feedback.coverStatus = .found
        #expect(feedback.filledFields == ["封面"])
        #expect(feedback.headline == "已填入封面")
        #expect(feedback.saveNotice?.contains("保存") == true)
        #expect(feedback.issue?.contains(reason) == true)
    }

    @Test("豆瓣限制访问时说明封面查询未完成，已取得的书目仍可保存")
    func restrictedCoverKeepsVerifiedFields() {
        let draft = BookDraft(title: "小动物学历史", author: "李鸣飞")
        var outcome = EnrichmentOutcome(originalDraft: draft, draft: draft)
        var feedback = EnrichmentFormResult(outcome: outcome, applied: outcome)
        feedback.coverStatus = .unavailable(.sourceRestricted)
        #expect(feedback.headline == "封面查询未完成")
        #expect(feedback.coverStatus?.notice?.contains("网站限制") == true)
        outcome.draft.publisher = "示例出版社"
        feedback = EnrichmentFormResult(outcome: outcome, applied: outcome)
        feedback.coverStatus = .unavailable(.sourceRestricted)
        #expect(feedback.headline == "部分补全，已填入 1 项")
        #expect(feedback.filledFields == ["出版社"])
        #expect(feedback.saveNotice != nil)
        feedback.coverStatus = .notFound
        #expect(feedback.coverStatus?.notice?.contains("未取得与这本书匹配的封面") == true)
    }

    @Test("书目内容和简介连接同时失败时，保留各阶段原因及连接处理入口")
    func contentAndConnectionFailuresKeepBothReasons() {
        let draft = BookDraft(title: "西方哲学十五讲", author: "张志伟")
        let outcome = EnrichmentOutcome(
            originalDraft: draft, draft: draft, aiStatus: .retryableFailure("请求超时"),
            aiIssues: [
                .init(stage: .facts, reason: "书目格式有误", recovery: .retryContent),
                .init(stage: .introduction, reason: "请求超时", recovery: .retry)
            ]
        )
        let feedback = EnrichmentFormResult(outcome: outcome, applied: outcome)
        #expect(feedback.issue?.contains("有书目资料未能核实。书目格式有误") == true)
        #expect(feedback.issue?.contains("AI 简介未生成。请求超时") == true)
        #expect(feedback.showsConfigurationLink)
        #expect(feedback.nextStep?.contains("测试连接") == true)
    }

    @Test("表单提示区分匹配无资料、校验失败和手动停止，并保留部分结果")
    func distinguishesEmptyAndPartialFormResults() {
        let draft = BookDraft(title: "示例图书", author: "示例作者")
        let noData = EnrichmentOutcome(originalDraft: draft, draft: draft, aiStatus: .noNewFields)
        let matched = EnrichmentFormResult(outcome: noData, applied: noData)
        #expect(matched.headline.contains("已匹配"))
        #expect(matched.issue == nil)

        var invalid = noData
        invalid.aiStatus = .validationRejected("资料来自其他版本")
        let rejected = EnrichmentFormResult(outcome: invalid, applied: invalid)
        #expect(rejected.issue?.contains("资料来自其他版本") == true)

        var cancelled = noData
        cancelled.draft.publisher = "示例出版社"
        cancelled.termination = .cancelled
        cancelled.sourceReports = [.init(source: .douban, status: .retryableFailure("请求超时"))]
        let weRead = WeReadFormReport(detail: "已查询", filledFields: ["ISBN"], savedReadingFields: ["阅读进度"])
        let stopped = EnrichmentFormResult(outcome: cancelled, applied: cancelled, weRead: weRead)
        #expect(stopped.issue == nil)
        #expect(stopped.weRead?.savedReadingFields == ["阅读进度"])
        #expect(stopped.headline == "补全已停止")
        #expect(stopped.filledFields == ["ISBN", "出版社"])
        #expect(stopped.fieldsWithSources == ["ISBN（微信读书）", "出版社"])

        let changedIdentity = EnrichmentFormResult.identityChanged(current: draft, weRead: weRead)
        #expect(changedIdentity.filledFields.isEmpty)
        #expect(changedIdentity.savedReadingNotice?.contains("原书") == true)

        let brokenSource = EnrichmentOutcome(
            originalDraft: draft, draft: draft,
            sourceReports: [.init(source: .douban, status: .fatalFailure("配置无效"))]
        )
        #expect(EnrichmentFormResult(outcome: brokenSource, applied: brokenSource).issue == "豆瓣查询中断。配置无效")
    }

    @Test("添加页可用书名或 ISBN 任一锚点启动补全")
    func acceptsTitleOrISBNAsLookupAnchor() {
        #expect(EnrichmentEntryPolicy.canStart(title: "示例图书", isbn: ""))
        #expect(EnrichmentEntryPolicy.canStart(title: " ", isbn: "9787020002207"))
        #expect(!EnrichmentEntryPolicy.canStart(title: "\n", isbn: " "))
    }

    @Test("编辑页按字段顺序展示 AI 验证拒绝原因")
    func presentsValidationRejectionsInStableFieldOrder() {
        let draft = BookDraft(title: "示例图书", author: "示例作者")
        let outcome = EnrichmentOutcome(
            originalDraft: draft,
            draft: draft,
            rejections: [
                .aiIntroduction: "研究来源不足",
                .publisher: "来源 URL 无效",
                .translator: "缺少有效来源"
            ]
        )

        #expect(outcome.rejectionDetails.map { "\($0.fieldName)：\($0.reason)" } == [
            "译者：缺少有效来源",
            "出版社：来源 URL 无效",
            "AI简介：研究来源不足"
        ])
    }

    @Test("单本入口可区分 AI 网络、认证和验证拒绝错误")
    func exposesAIIssueForEntryPresentation() {
        let draft = BookDraft(title: "示例图书", author: "示例作者")
        let cases: [(LookupSourceStatus, String)] = [
            (.retryableFailure("网络超时"), "AI 查询中断，可稍后重试。网络超时"),
            (.fatalFailure("API Key 或权限无效"), "AI 查询中断。API Key 或权限无效"),
            (.validationRejected("来源不足"), "未采用的 AI 结果：来源不足"),
            (.error("响应异常"), "AI 查询中断。响应异常")
        ]

        for (status, expected) in cases {
            let outcome = EnrichmentOutcome(
                originalDraft: draft,
                draft: draft,
                aiStatus: status
            )
            #expect(EnrichmentFormResult(outcome: outcome, applied: outcome).issue == expected)
        }

        for status in [LookupSourceStatus.notFound, .found] {
            let outcome = EnrichmentOutcome(originalDraft: draft, draft: draft, aiStatus: status)
            #expect(EnrichmentFormResult(outcome: outcome, applied: outcome).issue == nil)
        }
    }

    @Test("书目身份或配置错误分别给出对应的下一步")
    func guidesCorrectionByCause() {
        let draft = BookDraft(title: "书名", author: "作者")
        let cases: [(AIEnrichmentRecovery, String)] = [
            (.checkBookIdentity, "核对书名"),
            (.checkConfiguration, "模型和 API Key")
        ]
        for (recovery, hint) in cases {
            let outcome = EnrichmentOutcome(
                originalDraft: draft, draft: draft,
                aiStatus: .validationRejected("本阶段未完成"),
                aiIssues: [AIEnrichmentIssue(stage: .facts, reason: "本阶段未完成", recovery: recovery)]
            )
            let feedback = EnrichmentFormResult(outcome: outcome, applied: outcome)
            #expect(feedback.nextStep?.contains(hint) == true)
            #expect(feedback.aiStatusDetail == nil)
        }
    }

    @Test("单本表单累计普通与 AI 终态并在保存时写完成标记")
    func accumulatesManualEntryCompletionMarkers() {
        let draft = BookDraft(title: "示例图书", author: "示例作者")
        var markers = EnrichmentManualCommitMarkers()

        markers.record(
            EnrichmentOutcome(
                originalDraft: draft,
                draft: draft,
                sourceReports: [.init(source: .douban, status: .found)],
                aiStatus: .retryableFailure("超时")
            ),
            mode: .full
        )
        markers.record(
            EnrichmentOutcome(
                originalDraft: draft,
                draft: draft,
                aiStatus: .found
            ),
            mode: .aiOnly
        )

        #expect(markers.shouldRecordMetadataCompletion)
        #expect(markers.shouldRecordAICompletion)
    }

    @Test("单本表单不记录取消或临时失败的完成标记")
    func doesNotRecordIncompleteManualEntryAttempts() {
        let draft = BookDraft(title: "示例图书", author: "示例作者")
        var markers = EnrichmentManualCommitMarkers()

        markers.record(
            EnrichmentOutcome(
                originalDraft: draft,
                draft: draft,
                sourceReports: [.init(source: .douban, status: .found)],
                aiStatus: .found,
                termination: .cancelled
            ),
            mode: .full
        )
        markers.record(
            EnrichmentOutcome(
                originalDraft: draft,
                draft: draft,
                aiStatus: .retryableFailure("网络中断")
            ),
            mode: .aiOnly
        )

        #expect(!markers.shouldRecordMetadataCompletion)
        #expect(!markers.shouldRecordAICompletion)
    }
}

private struct MissingChoicesAIClient: AICompletionClient {
    func listModels(config: AIConfig) async throws -> [AIModelOption] { [] }

    func complete(request: AICompletionRequest, config: AIConfig) async throws -> AICompletionResponse {
        throw AIClientError.missingChoices
    }
}

@MainActor
private final class RecordingBackgroundTaskManager: EnrichmentBackgroundTaskManaging {
    private var expirationHandler: (@MainActor @Sendable () -> Void)?
    private(set) var endedTaskCount = 0

    func beginTask(
        named name: String,
        expirationHandler: @escaping @MainActor @Sendable () -> Void
    ) -> UIBackgroundTaskIdentifier {
        self.expirationHandler = expirationHandler
        return UIBackgroundTaskIdentifier(rawValue: 1)
    }

    func endTask(_ identifier: UIBackgroundTaskIdentifier) {
        endedTaskCount += 1
    }

    func expireCurrentTask() {
        expirationHandler?()
    }
}

private actor BackgroundOperationGate {
    private var started = false
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func waitForRelease() async {
        started = true
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor ImportShelfHTTP: HTTPDataClient {
    private var status = 200
    private(set) var calls = 0

    func respond(with status: Int) { self.status = status }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        calls += 1
        let body = Data(#"{"books":[{"bookId":"book1","title":"合成书"}]}"#.utf8)
        let response = HTTPURLResponse(url: try #require(request.url), statusCode: status, httpVersion: nil, headerFields: nil)!
        return (body, response)
    }
}
