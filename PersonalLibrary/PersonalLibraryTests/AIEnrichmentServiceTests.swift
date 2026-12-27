import Foundation
import Network
import Testing
@testable import PersonalLibrary

@Suite("AI Enrichment Service Tests")
struct AIEnrichmentServiceTests {
    @Test("书目格式重试按失败原因修正输出指令，保留原检索问句", arguments: [
        (#"{"status":"ok","private":"untrusted-test-marker""#, "AI 返回内容不是完整 JSON"),
        (#"{"status":"ok","identity":{"matched_title":"西方哲学十五讲","matched_author":"张志伟"},"private":"untrusted-test-marker"}"#, "书目回复的资料字段（fields）应为 JSON 对象")
    ])
    func repairsFactFormatWithinExistingRetry(response: String, reason: String) async throws {
        let valid = #"{"status":"ok","identity":{"matched_title":"西方哲学十五讲","matched_author":"张志伟"},"fields":{"publisher":{"value":"北京大学出版社","sources":["[ref_3]"]}}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: response, usage: .unknown),
            AICompletionResponse(content: valid, usage: .unknown, searchReferences: ["[ref_3]": "https://research.example/book"])
        ])
        let service = AIEnrichmentService(client: client, config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"))
        let outcome = await service.enrich(draft: BookDraft(title: "西方哲学十五讲", author: "张志伟"), targets: [.publisher])

        #expect(outcome.draft.publisher == "北京大学出版社")
        let requests = await client.requests
        try #require(requests.count == 2)
        #expect(requests[0].messages[1] == requests[1].messages[1])
        #expect(!requests[0].messages[0].content.contains(reason))
        #expect(requests[1].messages[0].content.contains(reason))
        #expect(!requests[1].messages[0].content.contains("untrusted-test-marker"))
    }

    @Test("书目或出版资料回复无法解析时提示重查相应资料", arguments: [false, true])
    func invalidBibliographyReplyOffersContentRetry(publicationFollowUp: Bool) async throws {
        let draft = BookDraft(title: "西方哲学十五讲", author: "张志伟")
        let incomplete = AICompletionResponse(content: "{", usage: .unknown)
        let noFields = AICompletionResponse(
            content: #"{"status":"ok","identity":{"matched_title":"西方哲学十五讲","matched_author":"张志伟"},"fields":{}}"#,
            usage: .unknown
        )
        let client = SequencedAICompletionClient(responses: [publicationFollowUp ? noFields : incomplete, incomplete])
        let coordinator = EnrichmentCoordinator(
            metadataLookup: SequentialBookMetadataLookup(sources: []),
            aiEnricher: AIEnrichmentService(client: client, config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"))
        )
        let outcome = await coordinator.enrich(draft, mode: .aiBibliographyOnly, localAuthorDescription: nil)
        let feedback = EnrichmentFormResult(outcome: outcome, applied: outcome.rebased(on: draft), mode: .aiBibliographyOnly)
        let subject = publicationFollowUp ? "出版资料" : "书目资料"
        let stage = try #require(outcome.aiIssues.first?.stage)

        #expect(stage == (publicationFollowUp ? .publication : .facts))
        #expect(feedback.headline == "AI 返回的\(subject)未通过校验")
        #expect(feedback.issue == AIEnrichmentContractError.invalidJSON.localizedDescription)
        #expect(feedback.nextStep == "可点「AI 智能补全」重新查询\(subject)。")
        #expect(!feedback.showsConfigurationLink)
    }

    @MainActor
    @Test("出版补查和简介开始前，表单已能显示先前核实的书目字段")
    func publishesAcceptedFactsBeforeNextRequest() async {
        let first = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{"publisher":{"value":"示例出版社","sources":["https://research.example/books/1"]}}}"#
        let second = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{"price":{"value":"48 元","sources":["https://research.example/books/1"]}}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: first, usage: .unknown),
            AICompletionResponse(content: second, usage: .unknown),
            AICompletionResponse(content: validIntroductionJSON(), usage: .unknown)
        ])
        var latest: BookDraft?
        var beforePublication: BookDraft?
        var beforeIntroduction: BookDraft?
        let service = AIEnrichmentService(
            client: client, config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"),
            onVerifiedFacts: { latest = $0 },
            onProgress: { message in
                if message.contains("补查出版资料") { beforePublication = latest }
                if message.contains("正在撰写简介") { beforeIntroduction = latest }
            }
        )
        let outcome = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.publisher, .price, .aiIntroduction]
        )

        #expect(beforePublication?.publisher == "示例出版社")
        #expect(beforePublication?.price == nil)
        #expect(beforeIntroduction?.publisher == "示例出版社")
        #expect(beforeIntroduction?.price == "48 元")
        #expect(beforeIntroduction?.aiIntroduction == nil)
        #expect(outcome.draft.aiIntroduction != nil)
        #expect(await client.requests.count == 3)
    }

    @MainActor
    @Test("简介等待期间停止，会填入预览中的书目资料")
    func stoppingDuringIntroductionReturnsPreviewedFacts() async throws {
        let json = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{"publisher":{"value":"示例出版社","sources":["https://research.example/books/1"]}}}"#
        let client = FirstResponseThenDelayedClient(factResponse: json)
        let draft = BookDraft(title: "示例图书", author: "示例作者")
        var preview: EnrichmentFactsPreview?
        let service = AIEnrichmentService(
            client: client, config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"),
            onVerifiedFacts: { preview = EnrichmentFactsPreview(EnrichmentOutcome(originalDraft: draft, draft: $0), for: draft, pageText: "") }
        )
        let task = Task { await service.enrich(draft: draft, targets: [.publisher, .aiIntroduction]) }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(2))
        while await client.requestCount < 2, clock.now < deadline { await Task.yield() }
        let started = await client.requestCount
        task.cancel()
        let outcome = await task.value

        #expect(started == 2)
        #expect(preview?.fields.first?.value == "示例出版社")
        #expect(outcome.status == .cancelled)
        #expect(outcome.draft.publisher == preview?.fields.first?.value)
        #expect(outcome.evidence[.publisher]?.count == 1)
        #expect(outcome.draft.aiIntroduction == nil)
    }

    @Test("书名或作者缺失时，AI 检索问句用 ISBN 和已有书目信息定位版本", arguments: [
        ("", "", "9787516125250"),
        (" \n", "未知作者", "978-7-5161-2525-0"),
        ("问道", "", "9787516125250"),
        ("", "林泰", "9787516125250")
    ])
    func searchesByISBNWithIncompleteBookIdentity(title: String, author: String, isbn: String) async throws {
        let json = #"{"status":"ok","identity":{"matched_title":"问道","matched_author":"林泰 / 冯虞章","matched_isbn":"9787516125250"},"fields":{"publisher":{"value":"中国社会科学出版社","sources":["[ref_1]"]}}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: json, usage: .unknown, searchReferences: [
                "[ref_1]": "https://book.douban.com/subject/25891443/"
            ])
        ])
        let service = AIEnrichmentService(client: client, config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"))
        let outcome = await service.enrich(draft: BookDraft(title: title, author: author, isbn: isbn), targets: [.publisher])

        let requests = await client.requests
        let query = try #require(requests.first?.messages.last { $0.role == "user" }?.content)
        let contract = try #require(requests.first?.messages.first { $0.role == "system" }?.content)
        #expect(query.contains("9787516125250"))
        #expect(!query.contains("《无》"))
        #expect(!query.contains("作者无"))
        #expect(!query.contains("未知作者"))
        if title == "问道" { #expect(query.contains(title)) }
        if author == "林泰" { #expect(query.contains(author)) }
        if title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            #expect(contract.contains(#""title":"""#))
        }
        if author.isEmpty || author == "未知作者" {
            #expect(contract.contains(#""author":"""#))
        }
        #expect(outcome.draft.publisher == "中国社会科学出版社")
    }

    @Test("从仅有 ISBN 的表单补全时，即使没有可回填的书名，也能采用同版的出版社和简介")
    func appliesVerifiedIntroductionAfterPartialISBNLookup() async throws {
        let identity = #"{"matched_title":"问道","matched_author":"林泰 / 冯虞章","matched_isbn":"7516125253"}"#
        let source = "https://book.douban.com/subject/25891443/"
        let facts = #"{"status":"ok","identity":\#(identity),"fields":{"publisher":{"value":"中国社会科学出版社","sources":["[ref_1]"]}}}"#
        let followUp = #"{"status":"ok","identity":\#(identity),"fields":{}}"#
        let introduction = """
        {"status":"ok","identity":\(identity),"sources":["\(source)"],"sections":[
          {"kind":"overview","heading":"书名中的问题","content":"《问道》关注改革开放以来的社会思潮与青年思想政治教育。"},
          {"kind":"analysis","heading":"如何理解副标题","content":"副标题给出的时间范围是改革开放以来。"},
          {"kind":"experience","heading":"带着问题阅读","content":"阅读时可以留意书中如何界定社会思潮。"},
          {"kind":"recommendations","heading":"从哪里读起","content":"关心青年教育的读者可以从目录选取感兴趣的主题。"}
        ]}
        """
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: facts, usage: .unknown, searchReferences: ["[ref_1]": source]),
            AICompletionResponse(content: followUp, usage: .unknown, searchReferences: [:]),
            AICompletionResponse(content: introduction, usage: .unknown)
        ])
        let coordinator = EnrichmentCoordinator(
            metadataLookup: SequentialBookMetadataLookup(sources: []),
            aiEnricher: AIEnrichmentService(client: client, config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"))
        )
        let draft = BookDraft(title: "", author: "", isbn: "9787516125250")
        let outcome = await coordinator.enrich(draft, mode: .aiOnly, localAuthorDescription: nil)
        let applied = try #require(draft.applyingFormOutcome(outcome, pageText: ""))
        let form = EnrichmentFormResult(outcome: outcome, applied: applied)

        #expect(form.filledFields == ["出版社", "AI简介"])
        #expect(form.issue == nil)
        #expect(applied.draft.publisher == "中国社会科学出版社")
        #expect(applied.draft.aiIntroduction?.contains("《问道》") == true)
        #expect(applied.draft.title.isEmpty)
    }

    @Test("书目和简介均能指出冲突字段，不回显书名、作者或 ISBN", arguments: [
        ("另一本书", "示例作者", "9787108036681", "书名不一致"),
        ("示例图书", "其他作者", "9787108036681", "作者不一致"),
        ("另一本书", "其他作者", "9787108036681", "书名和作者均不一致"),
        ("示例图书", "示例作者", "9787559860774", "ISBN 不一致"),
        ("示例图书", "示例作者", "", "缺少可核验的 ISBN")
    ])
    func bothStagesReportOnlyMismatchedFields(title: String, author: String, isbn: String, reason: String) async {
        let json = #"{"status":"ok","identity":{"matched_title":"\#(title)","matched_author":"\#(author)","matched_isbn":"\#(isbn)"},"fields":{},"sections":[]}"#
        let response = AICompletionResponse(content: json, usage: .unknown)
        let service = AIEnrichmentService(
            client: SequencedAICompletionClient(responses: [response, response]),
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )
        let draft = BookDraft(title: "示例图书", author: "示例作者", isbn: "9787108036681")
        let outcome = await service.enrich(draft: draft, targets: [.translator, .aiIntroduction])

        #expect(outcome.draft == draft)
        #expect(outcome.issues.map(\.stage) == [.facts, .introduction])
        #expect(outcome.issues.allSatisfy { $0.reason == "身份不匹配：\(reason)" && $0.recovery == .checkBookIdentity })
        let comparisons = outcome.issues.compactMap(\.comparison)
        #expect(comparisons.count == 2)
        #expect(comparisons.first == comparisons.last)
        #expect(!outcome.status.displayText.contains(title))
        #expect(!outcome.status.displayText.contains(author))
        #expect(!outcome.status.displayText.contains("978"))
    }

    @Test("事实检索问题与合同规则分离以避免搜索被 JSON 示例带偏")
    func factSearchSeparatesQueryFromContract() async throws {
        let response = #"{"status":"ok","identity":{"matched_title":"南怀瑾的最后100天","matched_author":"王国平","matched_isbn":"9787559860774"},"fields":{}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: response, usage: .unknown),
            AICompletionResponse(content: response, usage: .unknown)
        ])
        let service = AIEnrichmentService(client: client, config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"))
        let draft = BookDraft(title: "南怀瑾的最后100天", author: "王国平", isbn: "9787559860774")

        let outcome = await service.enrich(draft: draft, targets: [.publishDate, .totalPages, .price])

        #expect(outcome.draft == draft)
        let requests = await client.requests
        #expect(requests.count == 2)
        for request in requests {
            #expect(request.messages.map(\.role) == ["system", "user"])
            let query = try #require(request.messages.last?.content)
            #expect(query == "请检索《南怀瑾的最后100天》，作者王国平，查找定价、出版日期、页数。")
            #expect(!query.contains("9787559860774"))
            #expect(!query.contains("requested_fields"))
            #expect(request.messages[0].content.contains("9787559860774"))
            #expect(request.messages[0].content.contains("不可信数据"))
            #expect(request.enableThinking == false)
            #expect(request.timeoutInterval! <= 60)
        }
    }

    @MainActor
    @Test("简介成功不掩盖出版补查的身份或 JSON 失败", arguments: [
        (#"{"status":"ok""#, "AI 返回内容不是完整 JSON"),
        (#"{"status":"ok","identity":{"matched_title":"另一本书","matched_author":"其他作者"},"fields":{}}"#, "身份不匹配：书名和作者均不一致")
    ])
    func introductionSuccessPreservesPublicationFailure(response: String, error: String) async {
        let empty = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: empty, usage: .unknown),
            AICompletionResponse(content: response, usage: .unknown),
            AICompletionResponse(content: validIntroductionJSON(), usage: .unknown)
        ])
        var stages: [String] = []
        let service = AIEnrichmentService(
            client: client, config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"),
            onProgress: { stages.append($0) }
        )

        let outcome = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.publishDate, .aiIntroduction]
        )

        #expect(outcome.status == .validationRejected("补查出版资料：\(error)"))
        #expect(outcome.draft.publishDate == nil)
        #expect(outcome.draft.aiIntroduction != nil)
        #expect(outcome.evidence[.aiIntroduction] == [URL(string: "https://research.example/books/1")!])
        #expect(await client.requests.count == 3)
        #expect(stages.count == 3)
        #expect(stages.first?.contains("缺失的书目信息") == true)
        #expect(stages.dropFirst().first?.contains("补查出版资料") == true)
        #expect(stages.last?.contains("撰写简介") == true)
    }

    @Test("补充检索的身份或 JSON 错误仍作为验证失败返回", arguments: [
        (#"{"status":"ok""#, "AI 返回内容不是完整 JSON"),
        (#"{"status":"ok","identity":{"matched_title":"另一本书","matched_author":"其他作者"},"fields":{}}"#, "身份不匹配：书名和作者均不一致")
    ])
    func publicationFollowUpDoesNotHideInvalidResponses(response: String, error: String) async {
        let empty = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: empty, usage: .unknown),
            AICompletionResponse(content: response, usage: .unknown)
        ])
        let service = AIEnrichmentService(client: client, config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"))
        let draft = BookDraft(title: "示例图书", author: "示例作者", aiIntroduction: "已有简介")

        let outcome = await service.enrich(draft: draft, targets: [.publishDate])

        #expect(outcome.status == .validationRejected("补查出版资料：\(error)"))
        #expect(outcome.draft == draft)
        #expect(await client.requests.count == 2)
    }

    @Test("技术重试和出版信息补查共享两次请求上限")
    func publicationFollowUpSharesTechnicalRetryBudget() async {
        let empty = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: #"{"status":"ok""#, usage: .unknown),
            AICompletionResponse(content: empty, usage: .unknown)
        ])
        let service = AIEnrichmentService(client: client, config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"))
        let draft = BookDraft(title: "示例图书", author: "示例作者")

        let outcome = await service.enrich(draft: draft, targets: [.publishDate])

        #expect(outcome.status == .noNewFields)
        #expect(outcome.draft == draft)
        #expect(await client.requests.count == 2)
    }

    @Test("出版信息补查超时保留首轮字段并返回可重试失败")
    func publicationFollowUpDeadlinePreservesFirstFacts() async {
        let first = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{"publish_date":{"value":"2023-08-01","sources":["https://research.example/books/1"]}}}"#
        let client = FirstResponseThenDelayedClient(factResponse: first)
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"),
            // The first round must fit with margin even when the full suite runs in parallel.
            factTimeout: .seconds(1)
        )

        let outcome = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.publishDate, .price]
        )

        guard case .retryableFailure = outcome.status else {
            Issue.record("补充检索超时不应掩盖为无新增字段")
            return
        }
        #expect(outcome.draft.publishDate == PublicationDateParser.parse("2023-08-01"))
        #expect(outcome.draft.price == nil)
        #expect(outcome.evidence[.publishDate] == [URL(string: "https://research.example/books/1")!])
        #expect(await client.requestCount == 2)
    }

    @Test("所需出版信息首轮已齐时不额外补查")
    func completePublicationFactsNeedOnlyOneRequest() async {
        let first = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{"publish_date":{"value":"2023-08-01","sources":["https://research.example/books/1"]}}}"#
        let client = SequencedAICompletionClient(responses: [AICompletionResponse(content: first, usage: .unknown)])
        let service = AIEnrichmentService(client: client, config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"))

        let outcome = await service.enrich(draft: BookDraft(title: "示例图书", author: "示例作者"), targets: [.publishDate])

        #expect(outcome.status == .found)
        #expect(outcome.draft.publishDate == PublicationDateParser.parse("2023-08-01"))
        #expect(await client.requests.count == 1)
    }

    @Test("补充检索不重试被拒字段也不抹掉首轮验证错误")
    func publicationFollowUpPreservesRejections() async {
        let rejected = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{"total_pages":{"value":376,"sources":[]}}}"#
        let empty = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: rejected, usage: .unknown),
            AICompletionResponse(content: empty, usage: .unknown)
        ])
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )
        let draft = BookDraft(title: "示例图书", author: "示例作者")

        let outcome = await service.enrich(draft: draft, targets: [.totalPages, .price])

        #expect(outcome.status == .validationRejected("核实书目：1 项资料缺少有效来源"))
        #expect(outcome.draft == draft)
        #expect(outcome.rejections[.totalPages] == "缺少有效来源")
        let requests = await client.requests
        #expect(requests.count == 2)
        #expect(requests.last?.messages[0].content.contains(#""requested_fields":["price"]"#) == true)
    }

    @Test("补充检索为空也保留首轮成功字段、来源和已有值")
    func publicationFollowUpPreservesEarlierFacts() async {
        let first = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{"publish_date":{"value":"2023-08-01","sources":["https://research.example/books/1"]}}}"#
        let empty = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: first, usage: AITokenUsage(input: 100, output: 30, total: 130)),
            AICompletionResponse(content: empty, usage: AITokenUsage(input: 100, output: 30, total: 130))
        ])
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )
        let draft = BookDraft(title: "示例图书", author: "示例作者", price: "已录入定价", aiIntroduction: "已有简介")

        let outcome = await service.enrich(draft: draft, targets: [.publishDate, .totalPages, .price])

        #expect(outcome.status == .found)
        #expect(outcome.draft.publishDate == PublicationDateParser.parse("2023-08-01"))
        #expect(outcome.draft.totalPages == 0)
        #expect(outcome.draft.price == draft.price)
        #expect(outcome.draft.aiIntroduction == draft.aiIntroduction)
        #expect(outcome.evidence[.publishDate] == [URL(string: "https://research.example/books/1")!])
        #expect(outcome.tokenUsage.total == 260)
        let requests = await client.requests
        #expect(requests.count == 2)
        #expect(requests.last?.messages[0].content.contains(#""requested_fields":["total_pages"]"#) == true)
    }

    @Test("首次事实检索漏掉出版信息时换检索路径补齐可核实字段")
    func retriesUnresolvedPublicationFacts() async {
        let empty = #"{"status":"ok","identity":{"matched_title":"南怀瑾的最后100天","matched_author":"王国平","matched_isbn":"9787559860774"},"fields":{}}"#
        let verified = #"{"status":"ok","identity":{"matched_title":"南怀瑾的最后100天（增订版）","matched_author":"王国平","matched_isbn":"9787559860774"},"fields":{"publish_date":{"value":"2023-08-01","sources":["http://www.bbtpress.com/bookview/23472.html"]},"price":{"value":"88.00 元","sources":["http://www.bbtpress.com/bookview/23472.html"]}}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: empty, usage: AITokenUsage(input: 100, output: 30, total: 130)),
            AICompletionResponse(content: verified, usage: AITokenUsage(input: 150, output: 80, total: 230))
        ])
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )
        let draft = BookDraft(
            title: "南怀瑾的最后100天", author: "王国平", isbn: "9787559860774",
            publisher: "广西师范大学出版社", aiIntroduction: "已有 AI 简介"
        )

        let outcome = await service.enrich(draft: draft, targets: [.publishDate, .totalPages, .price])

        #expect(outcome.status == .found)
        #expect(outcome.draft.publishDate == PublicationDateParser.parse("2023-08-01"))
        #expect(outcome.draft.price == "88.00 元")
        #expect(outcome.draft.totalPages == 0)
        #expect(outcome.draft.aiIntroduction == draft.aiIntroduction)
        #expect(outcome.tokenUsage.total == 360)
        let requests = await client.requests
        #expect(requests.count == 2)
        if requests.count == 2 {
            let followUp = requests[1].messages[0].content
            #expect(followUp != requests[0].messages[0].content)
            #expect(followUp.contains(#""publisher":"广西师范大学出版社""#))
            #expect(followUp.contains("补充检索"))
            #expect(followUp.contains("冲突"))
            #expect(requests[1].timeoutInterval! < requests[0].timeoutInterval!)
        }
    }

    @Test("AI已匹配南怀瑾但缺失事实未查到时不提示整本书未找到")
    func nanEmptyFactsPreserveExistingIntroductionAndReportNoNewFields() async {
        let response = #"{"status":"ok","identity":{"matched_title":"南怀瑾的最后100天(增订版)(精)","matched_author":"王国平","matched_isbn":"9787559860774"},"fields":{}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: response, usage: AITokenUsage(input: 100, output: 30, total: 130)),
            AICompletionResponse(content: response, usage: AITokenUsage(input: 100, output: 30, total: 130))
        ])
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )
        let draft = BookDraft(
            title: "南怀瑾的最后100天", author: "王国平", isbn: "9787559860774",
            publisher: "广西师范大学出版社", bookDescription: "已有图书简介",
            authorDescription: "已有作者简介", aiIntroduction: "已有 AI 简介"
        )

        let outcome = await service.enrich(draft: draft, targets: draft.missingFields)

        #expect(outcome.status == .noNewFields)
        #expect(outcome.draft == draft)
        #expect(outcome.rejections.isEmpty)
        #expect(outcome.tokenUsage.total == 260)
        #expect(AIEnrichmentAttemptPolicy.shouldRecordCompletion(for: outcome.status))
        let presentation = EnrichmentOutcome(originalDraft: draft, draft: outcome.draft, aiStatus: outcome.status)
        #expect(EnrichmentFormResult(outcome: presentation, applied: presentation).headline.contains("已匹配"))
        #expect(await client.requests.count == 2)
    }

    @Test("书目检索区分未核实版本和异常状态，均保留两次核验并跳过写入", arguments: [
        ("unverified", "联网资料不足，无法核实这本书的版本"),
        ("error", "AI 未按约定返回可验证结果")
    ])
    func reportsUnverifiedBookVersionSeparatelyFromUnexpectedStatus(status: String, reason: String) async {
        let unavailable = #"{"status":"\#(status)","identity":{"matched_title":null,"matched_author":null,"matched_isbn":null},"fields":{"translator":null}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: unavailable, usage: .unknown),
            AICompletionResponse(content: unavailable, usage: .unknown)
        ])
        var config = AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        config.model = "qwen4-max"
        config.verifiedSearchConfigurationID = config.searchConfigurationID
        let service = AIEnrichmentService(client: client, config: config)

        let outcome = await service.enrich(
            draft: BookDraft(
                title: "人生问答",
                author: "成庆",
                isbn: "9787547330135"
            ),
            targets: [.translator]
        )

        #expect(outcome.status == .validationRejected("核实书目：\(reason)"))
        #expect(outcome.draft.translator == nil)
        #expect(outcome.evidence.isEmpty)
        #expect(outcome.rejections.isEmpty)
        #expect(await client.requests.count == 2)
    }

    @Test("AI简介达到独立时间预算后取消请求并返回可重试超时")
    func stopsAtIntroductionDeadline() async {
        let client = DelayedAICompletionClient(
            delay: .milliseconds(250),
            response: AICompletionResponse(content: validIntroductionJSON(), usage: .unknown)
        )
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"),
            introductionTimeout: .milliseconds(30)
        )
        let outcome = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.aiIntroduction]
        )

        guard case .retryableFailure(let message) = outcome.status else {
            Issue.record("超时应保持可重试，实际为 \(outcome.status)")
            return
        }
        #expect(message.contains("超时"))
        // A hard deadline returns before the cancelled client's catch necessarily runs.
        let clock = ContinuousClock()
        let cancellationDeadline = clock.now.advanced(by: .seconds(1))
        while !(await client.wasCancelled), clock.now < cancellationDeadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await client.wasCancelled)
    }

    @Test("AI简介硬截止不等待忽略取消的底层客户端")
    func introductionDeadlineDoesNotWaitForNonCooperativeClient() async {
        let client = NonCooperativeDelayedAICompletionClient(
            delay: .seconds(2),
            response: AICompletionResponse(content: validIntroductionJSON(), usage: .unknown)
        )
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"),
            introductionTimeout: .milliseconds(30)
        )
        let clock = ContinuousClock()
        let start = clock.now

        let outcome = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.aiIntroduction]
        )

        let elapsed = start.duration(to: clock.now)
        guard case .retryableFailure(let message) = outcome.status else {
            Issue.record("硬截止应返回可重试超时，实际为 \(outcome.status)")
            return
        }
        #expect(message.contains("超时"))
        #expect(elapsed < .seconds(1), "30ms 硬截止实际等待了 \(elapsed)")
    }

    @Test("AI简介阶段超时时保留此前已验证的事实字段")
    func preservesVerifiedFactsWhenIntroductionTimesOut() async {
        let factResponse = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{"publisher":{"value":"示例出版社","sources":["https://research.example/books/1"]}}}"#
        let client = FirstResponseThenDelayedClient(factResponse: factResponse)
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"),
            introductionTimeout: .milliseconds(30)
        )

        let outcome = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.publisher, .aiIntroduction]
        )

        #expect(outcome.draft.publisher == "示例出版社")
        #expect(outcome.draft.aiIntroduction == nil)
        guard case .retryableFailure(let message) = outcome.status else {
            Issue.record("AI简介超时应保持可重试")
            return
        }
        #expect(message.contains("超时"))
        #expect(await client.requestCount == 2)
    }

    @Test("正式 AI 事实检索关闭深度思考并限制输出长度")
    func factRetrievalUsesLowLatencyGenerationOptions() async {
        let response = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{"publisher":{"value":"示例出版社","sources":["https://research.example/books/1"]}}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: response, usage: .unknown)
        ])
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        _ = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.publisher]
        )

        let request = await client.requests.first
        #expect(request?.enableThinking == false)
        #expect(request?.maximumOutputTokens == 4_096)
    }

    @Test("事实检索重试共享同一个阶段硬截止")
    func factRetriesShareOneStageDeadline() async {
        let client = SlowInvalidFactThenValidClient(
            firstDelay: .milliseconds(100)
        )
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"),
            factTimeout: .seconds(2)
        )

        let outcome = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.publisher]
        )

        #expect(outcome.status == .found)
        let requests = await client.requests
        guard requests.count == 2,
              let firstTimeout = requests[0].timeoutInterval,
              let retryTimeout = requests[1].timeoutInterval else {
            Issue.record("两次事实请求都应携带同一阶段 deadline 的剩余预算")
            return
        }
        #expect(firstTimeout <= 2)
        #expect(retryTimeout < firstTimeout)
    }

    @Test("事实检索达到输出上限形成不完整 JSON 时扩大预算重试")
    func retriesIncompleteFactJSONWithLargerBudget() async {
        let completeResponse = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{"publisher":{"value":"示例出版社","sources":["https://research.example/books/1"]}}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(
                content: #"{"status":"ok","identity":{"matched_title":"示例图书""#,
                usage: AITokenUsage(input: 100, output: 2_048, total: 2_148)
            ),
            AICompletionResponse(
                content: completeResponse,
                usage: AITokenUsage(input: 120, output: 300, total: 420)
            )
        ])
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        let outcome = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.publisher]
        )

        #expect(outcome.draft.publisher == "示例出版社")
        #expect(outcome.status == .found)
        #expect(outcome.tokenUsage == AITokenUsage(input: 220, output: 2_348, total: 2_568))
        let requests = await client.requests
        #expect(requests.count == 2)
        if requests.count == 2 {
            #expect((requests[1].maximumOutputTokens ?? 0) > (requests[0].maximumOutputTokens ?? 0))
        }
    }

    @Test("正式 AI 简介及其验证重试开启深度思考并预留充足输出长度")
    func introductionUsesDeepThinkingGenerationOptionsForEveryAttempt() async {
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: #"{"status":"ok"}"#, usage: .unknown),
            AICompletionResponse(content: validIntroductionJSON(), usage: .unknown)
        ])
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        _ = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.aiIntroduction]
        )

        let requests = await client.requests
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0.enableThinking == true })
        #expect(requests.map(\.maximumCompletionTokens) == [12_288, 16_384])
        #expect(requests.allSatisfy { $0.maximumOutputTokens == nil })
        #expect(requests.allSatisfy { $0.thinkingBudget == 4_096 })
        #expect(requests.allSatisfy { $0.timeoutInterval == 600 })
    }

    @Test("AI简介达到模型输出上限时不采用残缺结果并扩大预算重试")
    func retriesIntroductionThatReachedOutputLimit() async {
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(
                content: validIntroductionJSON(),
                usage: AITokenUsage(input: 100, output: 12_288, total: 12_388),
                finishReason: .length
            ),
            AICompletionResponse(
                content: validIntroductionJSON(),
                usage: AITokenUsage(input: 120, output: 2_000, total: 2_120),
                finishReason: .stop
            )
        ])
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        let outcome = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.aiIntroduction]
        )

        #expect(outcome.status == .found)
        #expect(outcome.draft.aiIntroduction != nil)
        #expect(await client.requests.count == 2)
    }

    @Test("AI简介阶段预算与 HTTP 请求超时保持一致")
    func introductionTimeoutUsesSingleSourceOfTruth() async {
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: validIntroductionJSON(), usage: .unknown)
        ])
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"),
            introductionTimeout: .milliseconds(125)
        )

        _ = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.aiIntroduction]
        )

        let request = await client.requests.first
        #expect(request?.timeoutInterval == 0.125)
    }

    @Test("第一次 AI 调用失败时 Token 用量保持未知")
    func reportsUnknownTokenUsageWhenFirstCallFails() async {
        let client = FailingAICompletionClient(error: AIClientError.server(statusCode: 503))
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        let outcome = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.aiIntroduction]
        )

        #expect(outcome.tokenUsage.hasSamples)
        #expect(outcome.tokenUsage == .unknown)
    }

    @Test("未调用累加器与已调用但用量未知不相等")
    func distinguishesUntouchedAccumulatorFromUnknownUsage() {
        #expect(AITokenUsage.accumulator != .unknown)
    }

    @Test("第二次 AI 调用失败时不保留第一次的部分 Token")
    func discardsPartialTokenUsageWhenSecondCallFails() async {
        let client = ValidationFailureThenRequestFailureClient()
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        let outcome = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.aiIntroduction]
        )

        #expect(outcome.tokenUsage == .unknown)
        #expect(await client.requestCount == 2)
        #expect(outcome.issues.first?.reason.contains("503") == true)
        #expect(outcome.issues.first?.readerExplanation == nil)
    }

    @Test("AI简介第一次验证失败后携带原因重试一次")
    func retriesIntroductionOnceWithValidationFeedback() async {
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: #"{"status":"ok"}"#, usage: AITokenUsage(input: 10, output: 5, total: 15)),
            AICompletionResponse(content: validIntroductionJSON(), usage: AITokenUsage(input: 20, output: 30, total: 50))
        ])
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )
        let draft = BookDraft(title: "示例图书", author: "示例作者")

        let outcome = await service.enrich(draft: draft, targets: [.aiIntroduction])

        #expect(outcome.draft.aiIntroduction != nil)
        #expect(outcome.rejections[.aiIntroduction] == nil)
        #expect(outcome.tokenUsage == AITokenUsage(input: 30, output: 35, total: 65))
        #expect(await client.requests.count == 2)
        #expect(await client.requests[1].messages.last?.content.contains("上一次未通过验证") == true)
    }

    @Test("AI 简介区分资料不足、模型无法联网和其他模型错误，并向重试提供安全原因", arguments: [
        (#"{"status":"unverified"}"#, "联网资料不足，未能核实这本书的版本",
         "网上找到的资料不足以确认这本书的版本，暂时无法生成简介。"),
        (#"{"status":"error","identity":{"matched_title":"","matched_author":"","matched_isbn":""},"sections":[],"sources":[],"error":"当前环境未提供联网检索工具，无法联网交叉核实。私有错误标记"}"#,
         "模型报告此次无法使用联网检索工具，未能核实这本书", "AI 这次没能联网查到这本书，暂时无法生成简介。"),
        (#"{"status":"error","error":"私有错误标记"}"#, "模型报告本次简介请求失败，未返回可核验的结果",
         "AI 这次没能完成简介。")
    ])
    func reportsIntroductionVerificationFailure(response: String, reason: String, explanation: String) async {
        let reply = AICompletionResponse(content: response, usage: .unknown)
        let client = SequencedAICompletionClient(responses: [reply, reply])
        let service = AIEnrichmentService(client: client, config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"))
        let draft = BookDraft(title: "春天存留", author: "沈书枝", isbn: "9787575314237")

        let outcome = await service.enrich(draft: draft, targets: [.aiIntroduction])

        #expect(outcome.draft == draft)
        #expect(outcome.evidence.isEmpty)
        #expect(outcome.rejections[.aiIntroduction] == reason)
        #expect(outcome.issues == [.init(stage: .introduction, reason: reason, recovery: .retryContent,
                                        readerExplanation: explanation)])
        let requests = await client.requests
        #expect(requests.count == 2)
        let prompt = requests.last?.messages.last?.content ?? ""
        #expect(prompt.contains(reason))
        #expect(prompt.contains("请分别用 ISBN、书名与作者重新检索"))
        #expect(prompt.contains(#"{"status":"unverified"}"#))
        #expect(!prompt.contains("私有错误标记"))
    }

    @Test("简介内容问题使用读者能理解的主提示，详情保留具体拒绝原因")
    func explainsRejectedIntroductionToReader() async {
        let incomplete = "AI 返回的内容不完整，暂时无法生成简介。"
        let markdown = validIntroductionJSON().replacingOccurrences(of: "由示例作者创作", with: "**由示例作者创作**")
        let cases = [
            ("{", "返回内容不是完整 JSON", incomplete),
            (#"{"status":"ok"}"#, "返回 JSON 的字段结构不符合要求", incomplete),
            (validIntroductionJSON(sources: []), "AI简介缺少有效研究来源", "AI 没有提供可以核实这篇简介的网页来源。"),
            (markdown, "AI简介必须是纯文本，不能包含 Markdown", "AI 生成的简介带有多余的排版标记，暂时无法采用。")
        ]
        let draft = BookDraft(title: "示例图书", author: "示例作者")
        for (response, detail, explanation) in cases {
            let reply = AICompletionResponse(content: response, usage: .unknown)
            let client = SequencedAICompletionClient(responses: [reply, reply])
            let service = AIEnrichmentService(client: client, config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"))

            let outcome = await service.enrich(draft: draft, targets: [.aiIntroduction])

            #expect(outcome.issues.first?.readerExplanation == explanation)
            #expect(outcome.issues.first?.reason == detail)
        }
    }

    @Test("AI简介身份不匹配时不重写，避免同样输入再耗一次完整生成")
    func introductionIdentityMismatchDoesNotRetry() async {
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(
                content: validIntroductionJSON(matchedTitle: "另一本书"),
                usage: AITokenUsage(input: 10, output: 5, total: 15)
            ),
            AICompletionResponse(content: validIntroductionJSON(), usage: .unknown)
        ])
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )
        let draft = BookDraft(title: "示例图书", author: "示例作者")

        let outcome = await service.enrich(draft: draft, targets: [.aiIntroduction])

        #expect(await client.requests.count == 1)
        #expect(outcome.draft.aiIntroduction == nil)
        let expected = "身份不匹配：书名不一致"
        #expect(outcome.status == .validationRejected("生成 AI 简介：\(expected)"))
        #expect(outcome.issues == [.init(stage: .introduction, reason: expected, recovery: .checkBookIdentity,
                                        comparison: .init(kind: .title, current: "示例图书", candidate: "另一本书"))])
        #expect(outcome.rejections[.aiIntroduction] == expected)
        #expect(outcome.tokenUsage == AITokenUsage(input: 10, output: 5, total: 15))
    }

    @Test("事实检索身份不匹配时把具体原因记到所请求的字段上")
    func factIdentityMismatchIsRecordedOnRequestedFields() async {
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(
                content: #"{"status":"ok","identity":{"matched_title":"另一本书","matched_author":"示例作者"},"fields":{}}"#,
                usage: .unknown
            )
        ])
        let service = AIEnrichmentService(client: client, config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"))
        let draft = BookDraft(title: "示例图书", author: "示例作者", aiIntroduction: "已有简介")

        let outcome = await service.enrich(draft: draft, targets: [.translator])

        let expected = "身份不匹配：书名不一致"
        #expect(outcome.status == .validationRejected("核实书目：\(expected)"))
        #expect(outcome.issues == [.init(stage: .facts, reason: expected, recovery: .checkBookIdentity,
                                        comparison: .init(kind: .title, current: "示例图书", candidate: "另一本书"))])
        #expect(outcome.rejections[.translator] == "未采用：书籍身份核验未通过")
        #expect(outcome.draft == draft)
    }

    @Test("事实检索认证失败后不再请求 AI简介")
    func stopsAfterFatalFactLookupFailure() async {
        let client = FailingAICompletionClient(error: AIClientError.unauthorized)
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )
        let draft = BookDraft(title: "示例图书", author: "示例作者")

        let outcome = await service.enrich(
            draft: draft,
            targets: [.publisher, .aiIntroduction]
        )

        #expect(outcome.status == .fatalFailure("核实书目：平台未接受身份凭证（HTTP 401），请检查 API Key"))
        #expect(outcome.draft == draft)
        #expect(await client.requestCount == 1)
    }

    @Test("事实字段全部被证据闸门拒绝时返回验证拒绝")
    func reportsValidationRejectionWhenNoFactCanBeAccepted() async {
        let response = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{"publisher":{"value":"候选出版社","sources":[]}}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: response, usage: .unknown)
        ])
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )
        let draft = BookDraft(title: "示例图书", author: "示例作者")

        let outcome = await service.enrich(draft: draft, targets: [.publisher])

        guard case .validationRejected = outcome.status else {
            Issue.record("全部字段被拒绝时应返回验证拒绝，实际为 \(outcome.status)")
            return
        }
        #expect(outcome.rejections[.publisher] == "缺少有效来源")
    }

    @Test("AI 没有查到译者时保持为空且不显示字段错误")
    func ignoresBlankTranslatorWithoutRejectingIt() async {
        let response = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{"translator":{"value":"","sources":["https://book.douban.com/subject/1234567/"]}}}"#
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(content: response, usage: .unknown)
        ])
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        let outcome = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.translator]
        )

        #expect(outcome.draft.translator == nil)
        #expect(outcome.rejections[.translator] == nil)
        #expect(outcome.status == .noNewFields)
        #expect(await client.requests.count == 1)
    }

    @Test("客户端重试后仍限流会返回批量应立即中止的失败")
    func classifiesFinalRateLimitAsBatchStoppingFailure() async {
        let client = FailingAICompletionClient(error: AIClientError.rateLimited(retryAfter: 1))
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        let outcome = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.aiIntroduction]
        )

        #expect(outcome.status == .fatalFailure("生成 AI 简介：请求过于频繁（HTTP 429），请稍后重试"))
        #expect(await client.requestCount == 1)
    }

    @Test("App 退到后台导致的连接断开是可重试失败，不中止整批", arguments: [
        NWError.posix(.ENOTCONN),
        NWError.posix(.ECONNABORTED),
        NWError.posix(.ECONNRESET)
    ])
    func networkDropIsRetryable(error: NWError) async {
        let service = AIEnrichmentService(
            client: FailingAICompletionClient(error: error),
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        let outcome = await service.enrich(draft: BookDraft(title: "示例图书", author: "示例作者"), targets: [.publisher])

        guard case .retryableFailure = outcome.status else {
            Issue.record("连接断开应可重试，实际为 \(outcome.status)")
            return
        }
        #expect(!AIEnrichmentAttemptPolicy.shouldStopBatch(for: outcome.status))
    }

    @Test("TLS 证书错误仍是致命失败")
    func tlsFailureStaysFatal() async {
        let service = AIEnrichmentService(
            client: FailingAICompletionClient(error: NWError.tls(errSSLBadCert)),
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        let outcome = await service.enrich(draft: BookDraft(title: "示例图书", author: "示例作者"), targets: [.publisher])

        guard case .fatalFailure = outcome.status else {
            Issue.record("TLS 错误应保持致命，实际为 \(outcome.status)")
            return
        }
    }

    @Test("DNS 暂时解析失败保留重试机会")
    func classifiesDNSResolutionFailureAsRetryable() async {
        let client = FailingAICompletionClient(error: AIEndpointPolicyError.dnsResolutionFailed)
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        let outcome = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.aiIntroduction]
        )

        #expect(outcome.status == .retryableFailure("生成 AI 简介：无法解析接口地址的主机名"))
        #expect(await client.requestCount == 1)
    }

    @Test("单本多次 AI 调用的 Token 累计溢出时饱和")
    func saturatesTokenUsageOverflow() async {
        let client = SequencedAICompletionClient(responses: [
            AICompletionResponse(
                content: #"{"status":"ok"}"#,
                usage: AITokenUsage(input: Int.max, output: Int.max, total: Int.max)
            ),
            AICompletionResponse(
                content: validIntroductionJSON(),
                usage: AITokenUsage(input: 1, output: 1, total: 1)
            )
        ])
        let service = AIEnrichmentService(
            client: client,
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        let outcome = await service.enrich(
            draft: BookDraft(title: "示例图书", author: "示例作者"),
            targets: [.aiIntroduction]
        )

        #expect(outcome.tokenUsage == AITokenUsage(input: Int.max, output: Int.max, total: Int.max))
    }

    @Test("Qwen4 简介只能引用此次原生检索中实际存在且可用的网页", arguments: [
        (["https://research.example/books/1"], ["[ref_1]": "https://research.example/books/1"], true),
        (["[ref_1]", "[ref_9]"], ["[ref_1]": "https://research.example/books/1"], false),
        (["https://research.example/books/1"], ["[ref_1]": "https://research.example/books/2"], false),
        (["[ref_1]"], ["[ref_1]": "https://dashscope.aliyuncs.com/private"], false),
        (["https://research.example/books/1"], [:], false),
        ([], ["[ref_1]": "https://research.example/books/1"], false),
        (["https://research.example/books/1"], nil, false)
    ] as [([String], [String: String]?, Bool)])
    func bindsIntroductionSourcesToNativeSearch(sources: [String], references: [String: String]?, accepts: Bool) async {
        let response = AICompletionResponse(
            content: validIntroductionJSON(sources: sources), usage: .unknown, searchReferences: references
        )
        let client = SequencedAICompletionClient(responses: [response, response])
        var config = AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        config.model = "qwen4-max"
        config.verifiedSearchConfigurationID = config.searchConfigurationID
        let service = AIEnrichmentService(client: client, config: config)
        let result = await service.enrich(draft: BookDraft(title: "示例图书", author: "示例作者"), targets: [.aiIntroduction])
        if accepts {
            #expect(result.status == .found)
            #expect(result.evidence[.aiIntroduction]?.map(\.absoluteString) == ["https://research.example/books/1"])
        } else {
            #expect(result.draft.aiIntroduction == nil)
            #expect(result.evidence[.aiIntroduction] == nil)
            #expect(result.rejections[.aiIntroduction] == AIIntroductionValidationError.missingResearchSources.localizedDescription)
        }
    }

    @Test("Qwen4 正文内的平台引用仅在本次检索与简介来源都能核实时移除", arguments: [
        ("写到此处[ref_3][ref_5]。下一处[ref_3]。", nil),
        ("另一来源[ref_9]。", AIIntroductionValidationError.missingResearchSources),
        ("未列入来源[ref_8]。", AIIntroductionValidationError.missingResearchSources),
        ("这里有**粗体**[ref_3]。", AIIntroductionValidationError.markdownNotAllowed),
        ("链接[ref_3](https://somewhere.example)。", AIIntroductionValidationError.markdownNotAllowed)
    ] as [(String, AIIntroductionValidationError?)])
    func normalizesOnlyVerifiedInlineCitations(suffix: String, expectedError: AIIntroductionValidationError?) async {
        let url = "https://research.example/books/"
        let response = AICompletionResponse(
            content: validIntroductionJSON(sources: ["[ref_3]", url + "5"], overviewSuffix: suffix), usage: .unknown,
            searchReferences: ["[ref_3]": url + "3", "[ref_5]": url + "5", "[ref_8]": url + "8"]
        )
        let client = SequencedAICompletionClient(responses: [response, response])
        var config = AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        config.model = "qwen4-max"
        config.verifiedSearchConfigurationID = config.searchConfigurationID
        let outcome = await AIEnrichmentService(client: client, config: config)
            .enrich(draft: BookDraft(title: "示例图书", author: "示例作者"), targets: [.aiIntroduction])
        if let expectedError {
            #expect(outcome.rejections[.aiIntroduction] == expectedError.localizedDescription)
            #expect(outcome.draft.aiIntroduction == nil)
        } else {
            #expect(outcome.draft.aiIntroduction?.contains("写到此处。下一处。") == true)
            #expect(outcome.draft.aiIntroduction?.contains("[ref_") == false)
            #expect(outcome.evidence[.aiIntroduction]?.map(\.absoluteString) == [url + "3", url + "5"])
        }
    }

    private func validIntroductionJSON(
        matchedTitle: String = "示例图书", sources: [String] = ["https://research.example/books/1"],
        overviewSuffix: String = ""
    ) -> String {
        let headings = ["《示例图书》的创作坐标", "核心主题与叙事笔法", "阅读节奏及思想回响", "同类作品比较与延伸阅读"]
        let prefixes = [
            "《示例图书》由示例作者创作，置于特定时代背景，采用小说体裁，聚焦核心内容并确立作品定位。",
            "作品围绕主题展开，以鲜明特点塑造人物，并通过叙事结构、语言风格和多重视角形成具体写法。",
            "阅读节奏张弛有度，读者会形成情绪感受与认知体验，并理解作品的现实意义和思想启发。",
            "这本书值得推荐，读后思考可与《真实对比书》作主题比较，并据此安排延伸阅读与相关阅读。"
        ]
        let fillers = [
            "作品从社会环境与个人选择的交叉处展开，叙述先交代时代条件，再说明主人公所处的位置；章节之间逐步补充事件因果，使核心内容、体裁特征和创作意图能够彼此印证，也让这部作品在同类写作中的定位更加清楚。",
            "作者没有把主题停留在结论层面，而是借人物关系、关键场景和视角变化逐层推进；叙事结构在快慢转换中形成张力，语言既保留细节也控制议论，因此人物选择与作品特点能够通过具体写法被读者辨认。",
            "阅读过程先要求耐心进入人物处境，随后因节奏变化产生紧张、迟疑与共鸣；这些感受不仅来自情节，也来自观点被重新排列的认知体验，最终把个人选择连接到现实问题，并留下可以继续思考的意义。",
            "如果读者关注相近主题，可以把本书与《真实对比书》并置：前者着重人物处境，后者从另一种结构展开，两者差异能形成明确的比较理由；这样的读后思考既说明推荐对象，也为后续延伸阅读提供方向。"
        ]
        let contentCount = 900 - headings.reduce(0) { $0 + $1.count }
        let base = contentCount / 4
        let sections = headings.enumerated().map { index, heading in
            let targetCount = base + (index < contentCount % 4 ? 1 : 0)
            let remaining = targetCount - prefixes[index].count
            let padding = String(
                String(repeating: fillers[index], count: remaining / fillers[index].count + 1)
                    .prefix(remaining)
            )
            return [
                "kind": ["overview", "analysis", "experience", "recommendations"][index],
                "heading": heading,
                "content": prefixes[index] + padding + (index == 0 ? overviewSuffix : "")
            ]
        }
        let object: [String: Any] = [
            "status": "ok",
            "identity": [
                "matched_title": matchedTitle,
                "matched_author": "示例作者",
                "matched_isbn": ""
            ],
            "sections": sections,
            "sources": sources,
            "comparison_books": [[
                "title": "真实对比书",
                "reason": "两本书都讨论个体选择与时代环境的关系",
                "sources": ["https://research.example/books/2"]
            ]]
        ]
        return String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
    }
}

private actor FailingAICompletionClient: AICompletionClient {
    private let error: Error
    private(set) var requestCount = 0

    init(error: Error) {
        self.error = error
    }

    func listModels(config: AIConfig) async throws -> [AIModelOption] { [] }

    func complete(request: AICompletionRequest, config: AIConfig) async throws -> AICompletionResponse {
        requestCount += 1
        throw error
    }
}

private actor SequencedAICompletionClient: AICompletionClient {
    private var responses: [AICompletionResponse]
    private(set) var requests: [AICompletionRequest] = []

    init(responses: [AICompletionResponse]) {
        self.responses = responses
    }

    func listModels(config: AIConfig) async throws -> [AIModelOption] { [] }

    func complete(request: AICompletionRequest, config: AIConfig) async throws -> AICompletionResponse {
        requests.append(request)
        guard !responses.isEmpty else {
            Issue.record("AI 请求超出测试约定的次数")
            throw AIClientError.missingChoices
        }
        return responses.removeFirst()
    }
}

private actor ValidationFailureThenRequestFailureClient: AICompletionClient {
    private(set) var requestCount = 0

    func listModels(config: AIConfig) async throws -> [AIModelOption] { [] }

    func complete(request: AICompletionRequest, config: AIConfig) async throws -> AICompletionResponse {
        requestCount += 1
        if requestCount == 1 {
            return AICompletionResponse(
                content: #"{"status":"ok"}"#,
                usage: AITokenUsage(input: 10, output: 5, total: 15)
            )
        }
        throw AIClientError.server(statusCode: 503)
    }
}

private actor DelayedAICompletionClient: AICompletionClient {
    private let delay: Duration
    private let response: AICompletionResponse
    private(set) var wasCancelled = false

    init(delay: Duration, response: AICompletionResponse) {
        self.delay = delay
        self.response = response
    }

    func listModels(config: AIConfig) async throws -> [AIModelOption] { [] }

    func complete(request: AICompletionRequest, config: AIConfig) async throws -> AICompletionResponse {
        do {
            try await Task.sleep(for: delay)
            return response
        } catch is CancellationError {
            wasCancelled = true
            throw CancellationError()
        }
    }
}

private actor NonCooperativeDelayedAICompletionClient: AICompletionClient {
    private let delay: Duration
    private let response: AICompletionResponse

    init(delay: Duration, response: AICompletionResponse) {
        self.delay = delay
        self.response = response
    }

    func listModels(config: AIConfig) async throws -> [AIModelOption] { [] }

    func complete(request: AICompletionRequest, config: AIConfig) async throws -> AICompletionResponse {
        let delay = delay
        let response = response
        let nonCooperativeWork = Task.detached {
            try? await Task.sleep(for: delay)
        }
        await nonCooperativeWork.value
        return response
    }
}

private actor FirstResponseThenDelayedClient: AICompletionClient {
    private let factResponse: String
    private(set) var requestCount = 0

    init(factResponse: String) {
        self.factResponse = factResponse
    }

    func listModels(config: AIConfig) async throws -> [AIModelOption] { [] }

    func complete(request: AICompletionRequest, config: AIConfig) async throws -> AICompletionResponse {
        requestCount += 1
        if requestCount == 1 {
            return AICompletionResponse(content: factResponse, usage: .unknown)
        }
        // Far beyond every deadline these tests use; the hard deadline does not wait for it.
        try await Task.sleep(for: .seconds(10))
        return AICompletionResponse(content: "{}", usage: .unknown)
    }
}

private actor SlowInvalidFactThenValidClient: AICompletionClient {
    private let firstDelay: Duration
    private(set) var requests: [AICompletionRequest] = []

    init(firstDelay: Duration) {
        self.firstDelay = firstDelay
    }

    func listModels(config: AIConfig) async throws -> [AIModelOption] { [] }

    func complete(request: AICompletionRequest, config: AIConfig) async throws -> AICompletionResponse {
        requests.append(request)
        if requests.count == 1 {
            try await Task.sleep(for: firstDelay)
            return AICompletionResponse(content: #"{"status":"ok""#, usage: .unknown)
        }
        return AICompletionResponse(
            content: #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{"publisher":{"value":"示例出版社","sources":["https://research.example/books/1"]}}}"#,
            usage: .unknown
        )
    }
}
