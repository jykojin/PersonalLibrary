import Foundation
import Network
import Testing
@testable import PersonalLibrary

@Suite("AI Completion Client Tests")
struct AICompletionClientTests {
    @Test("百炼 Qwen4 一次书目检索即可采纳有来源的资料，并保留未核实字段为空")
    func qwen4RetrievesVerifiedFactsInOneStructuredSearch() async throws {
        let http = QwenBookSearchReplay()
        var config = AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        config.model = "qwen4-max"
        config.verifiedSearchConfigurationID = config.searchConfigurationID
        let service = AIEnrichmentService(client: OpenAICompatibleAIClient(httpClient: http), config: config)
        let draft = BookDraft(title: "西方哲学十五讲", author: "张志伟")

        let outcome = await service.enrich(draft: draft, targets: [.price, .translator])

        #expect(outcome.status == .found)
        #expect(outcome.draft.price == "人民币58.00元")
        #expect(outcome.evidence[.price]?.map(\.absoluteString) == ["https://catalog.example/book"])
        #expect(outcome.draft.translator == nil)
        #expect(outcome.evidence[.translator] == nil)
        #expect(await http.requests.count == 1)

        // A schema that requires an invented translator or ISBN cannot describe this reply.
        typealias Object = [String: Any]
        let data = try #require(await http.requests.first?.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: data) as? Object)
        let parameters = try #require(body["parameters"] as? Object)
        let format = try #require(parameters["response_format"] as? Object)
        let definition = try #require(format["json_schema"] as? Object)
        let schema = try #require(definition["schema"] as? Object)
        #expect(schema["type"] as? String == "object")
        let properties = try #require(schema["properties"] as? [String: Object])
        let fields = try #require(properties["fields"])
        let targets = try #require(fields["properties"] as? [String: Object])
        #expect(Set(targets.keys) == ["price", "translator"])
        #expect(fields["additionalProperties"] as? Bool == false)
        func allowsUnknown(_ field: String, in parent: Object) -> Bool {
            if (parent["required"] as? [String])?.contains(field) != true { return true }
            let property = (parent["properties"] as? [String: Object])?[field]
            return (property?["type"] as? [String])?.contains("null") == true
                || (property?["anyOf"] as? [Object])?.contains(where: { $0["type"] as? String == "null" }) == true
        }
        #expect(allowsUnknown("translator", in: fields))
        let identity = try #require(properties["identity"])
        #expect(allowsUnknown("matched_isbn", in: identity))
        let status = try #require(properties["status"])
        #expect(status["const"] as? String != "ok")
        #expect((status["enum"] as? [String])?.contains(where: { $0 != "ok" }) ?? true)
    }

    @Test("Qwen4 的严格书目结构仍会拒绝错误的 ISBN 或本次搜索以外的编号", arguments: [true, false])
    func qwen4StructuredSearchRejectsUnverifiedFacts(mismatchedISBN: Bool) async {
        let http = QwenBookSearchReplay(
            matchedISBN: mismatchedISBN ? "9787100240468" : "9787516125250",
            priceReference: mismatchedISBN ? "[ref_2]" : "[ref_7]"
        )
        var config = AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        config.model = "qwen4-max"
        config.verifiedSearchConfigurationID = config.searchConfigurationID
        let service = AIEnrichmentService(client: OpenAICompatibleAIClient(httpClient: http), config: config)
        let draft = BookDraft(title: "西方哲学十五讲", author: "张志伟", isbn: "9787516125250")

        let outcome = await service.enrich(draft: draft, targets: [.price, .translator])

        #expect(outcome.draft.price == nil)
        #expect(outcome.evidence.isEmpty)
        if mismatchedISBN {
            #expect(outcome.issues.first?.comparison?.kind == .isbn)
        } else {
            #expect(outcome.rejections[.price] == "来源不在本次搜索结果中")
        }
        #expect(await http.requests.count == 1)
    }

    @Test("仅补书目可读取一个完整的 JSON 代码块并核验百炼来源")
    func qwen4BibliographyAcceptsFencedFactObject() async throws {
        let facts = #"{"status":"ok","identity":{"matched_title":"西方哲学十五讲","matched_author":"张志伟"},"fields":{"publisher":{"value":"北京大学出版社","sources":["[ref_2]"]}}}"#
        let native: [String: Any] = ["output": [
            "choices": [["finish_reason": "stop", "message": ["content": [
                ["text": "```json\r\n"], ["text": facts], ["text": "\r\n```"]
            ]]]],
            "search_info": ["search_results": [["index": 2, "url": "https://catalog.example/book"]]]
        ]]
        let body = try JSONSerialization.data(withJSONObject: native)
        let http = SequenceHTTPDataClient(responses: [(body, 200, [:]), (body, 200, [:])])
        var config = AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        config.model = "qwen4-max"
        config.verifiedSearchConfigurationID = config.searchConfigurationID
        let service = AIEnrichmentService(client: OpenAICompatibleAIClient(httpClient: http), config: config)

        let outcome = await service.enrich(draft: BookDraft(title: "西方哲学十五讲", author: "张志伟"), targets: [.publisher])

        #expect(outcome.status == .found)
        #expect(outcome.draft.publisher == "北京大学出版社")
        #expect(outcome.evidence[.publisher]?.map(\.absoluteString) == ["https://catalog.example/book"])
        #expect(await http.requestCount == 1)
    }

    @Test("可采用的书目资料会保留，出版补查与简介的不同问题按阶段显示")
    func retainsVerifiedFactsAndReportsBothLaterFailures() async throws {
        let facts = #"{"status":"ok","identity":{"matched_title":"示例图书","matched_author":"示例作者"},"fields":{"price":{"value":"88元","sources":["[ref_1]"]}}}"#
        let native: [String: Any] = ["output": [
            "choices": [["message": ["content": facts]]],
            "search_info": ["search_results": [["index": 1, "url": "https://research.example/book"]]]
        ]]
        let http = SequenceHTTPDataClient(responses: [
            (try JSONSerialization.data(withJSONObject: native), 200, [:]),
            (Data(#"{"output":{"choices":[]}}"#.utf8), 200, [:]),
            (Data(#"{"message":"private-response-marker"}"#.utf8), 422, [:])
        ])
        let service = AIEnrichmentService(
            client: OpenAICompatibleAIClient(httpClient: http),
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )
        let draft = BookDraft(title: "示例图书", author: "示例作者")
        let outcome = await service.enrich(draft: draft, targets: [.price, .totalPages, .aiIntroduction])

        #expect(outcome.draft.price == "88元")
        #expect(outcome.draft.aiIntroduction == nil)
        #expect(outcome.issues.map(\.stage) == [.publication, .introduction])
        #expect(outcome.issues.first?.reason == AIClientError.missingChoices.localizedDescription)
        #expect(outcome.issues.last?.reason.contains("HTTP 422") == true)
        #expect(!outcome.status.displayText.contains("private-response-marker"))
        #expect(!outcome.status.displayText.contains(draft.title))
        #expect(await http.requestCount == 3)
    }

    @Test("区分格式不兼容、候选为空、缺少正文与非 JSON", arguments: [
        ("", AIClientError.emptyResponseBody),
        ("invalid body", AIClientError.invalidJSON),
        (#"{"choices":"private-response-marker"}"#, AIClientError.incompatibleCompletion),
        (#"{"choices":[{"message":{"content":[{"text":"unexpected block in a chat reply"}]}}]}"#, AIClientError.incompatibleCompletion),
        (#"{"choices":[]}"#, AIClientError.missingChoices),
        (#"{"error":{"message":"private-response-marker"}}"#, AIClientError.providerReportedError),
        (#"{"choices":[{"message":{"reasoning_content":"private-response-marker"}}]}"#, AIClientError.emptyContent)
    ])
    func identifiesCompletionResponseProblem(body: String, expected: AIClientError) async {
        let client = OpenAICompatibleAIClient(httpClient: StubHTTPDataClient(data: Data(body.utf8), statusCode: 200))
        await #expect(throws: expected) {
            _ = try await client.complete(request: AICompletionRequest(messages: []), config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key"))
        }
        #expect(!expected.localizedDescription.contains("private-response-marker"))
    }

    @Test("百炼 Qwen4 用同域原生检索生成有引用的简介，其他模型保留 Chat 简介", arguments: [
        ("qwen-plus", "https://dashscope.aliyuncs.com/compatible-mode/v1"),
        ("qwen4-max", "https://dashscope.aliyuncs.com/compatible-mode/v1"),
        ("qwen4-max-preview", "https://dashscope.aliyuncs.com/compatible-mode/v1"),
        ("qwen4-max", "https://dashscope.aliyuncs.com/compatible-mode/v1/"),
        ("qwen4-max", "https://workspace-example.cn-beijing.maas.aliyuncs.com/compatible-mode/v1")
    ])
    func routesBibliographyAndIntroductionSearch(model: String, baseURL: String) async throws {
        let isbn = "9787575314237"
        let facts = #"{"status":"ok","identity":{"matched_title":"春天存留","matched_author":"沈书枝","matched_isbn":"9787575314237"},"fields":{"price":{"value":"人民币88元","sources":["[ref_1]"]}}}"#
        let multimodal = model != "qwen-plus"
        let factContent: Any = multimodal ? [["text": String(facts.prefix(12))], ["text": String(facts.dropFirst(12))]] as Any : facts
        let native: [String: Any] = ["output": [
            "choices": [["message": ["content": factContent]]],
            "search_info": ["search_results": [["index": 1, "url": "https://research.example/book"]]]
        ]]
        let introText = try springIntroduction(source: multimodal ? "[ref_2]" : "https://research.example/introduction")
        let chat: [String: Any] = ["choices": [["message": ["content": introText]]]]
        let introductionData = multimodal
            ? try nativeIntroductionReply(content: introText, indexedURL: "https://research.example/introduction")
            : try JSONSerialization.data(withJSONObject: chat)
        let http = SequenceHTTPDataClient(responses: [
            (try JSONSerialization.data(withJSONObject: native), 200, [:]),
            (introductionData, 200, [:])
        ])
        let endpoint = try #require(URL(string: baseURL))
        var config = AIConfig(platform: .bailian, endpoint: endpoint,
                              apiKey: "test-key", model: model, searchStrategy: .enableSearch)
        config.verifiedSearchConfigurationID = config.searchConfigurationID
        let service = AIEnrichmentService(client: OpenAICompatibleAIClient(httpClient: http), config: config)

        let draft = BookDraft(title: "春天存留", author: "沈书枝", isbn: isbn)
        let outcome = await service.enrich(draft: draft, targets: [.price, .aiIntroduction])

        #expect(outcome.status == .found)
        #expect(outcome.draft.price == "人民币88元")
        #expect(outcome.draft.aiIntroduction?.contains("春天存留") == true)
        #expect(outcome.evidence[.aiIntroduction]?.map(\.absoluteString) == ["https://research.example/introduction"])
        let requests = await http.requests
        let nativeService = multimodal ? "multimodal-generation" : "text-generation"
        let nativePath = "/api/v1/services/aigc/\(nativeService)/generation"
        #expect(requests.compactMap { $0.url?.path } == [nativePath, multimodal ? nativePath : "/compatible-mode/v1/chat/completions"])
        #expect(requests.allSatisfy { $0.url?.host == endpoint.host })
        #expect(outcome.evidence[.price] == [URL(string: "https://research.example/book")!])
        let factRequest = try #require(requests.first)
        let factData = try #require(factRequest.httpBody)
        let factBody = try #require(JSONSerialization.jsonObject(with: factData) as? [String: Any])
        #expect(factBody["model"] as? String == model)
        let factParameters = try #require(factBody["parameters"] as? [String: Any])
        let factFormat = try #require(factParameters["response_format"] as? [String: Any])
        #expect(factFormat["type"] as? String == (multimodal ? "json_schema" : "json_object"))
        if multimodal {
            let input = try #require(factBody["input"] as? [String: Any])
            let messages = try #require(input["messages"] as? [[String: Any]])
            #expect(messages.compactMap { $0["role"] as? String } == ["system", "user"])
            for message in messages {
                let parts = try #require(message["content"] as? [[String: String]])
                #expect(parts.count == 1 && parts.first?["text"]?.isEmpty == false)
            }
        }
        let introRequest = try #require(requests.last)
        let body = try #require(JSONSerialization.jsonObject(with: introRequest.httpBody!) as? [String: Any])
        if multimodal {
            let input = try #require(body["input"] as? [String: Any])
            let messages = try #require(input["messages"] as? [[String: Any]])
            #expect(messages.compactMap { $0["role"] as? String } == ["system", "user"])
            let query = try #require((messages.last?["content"] as? [[String: String]])?.first?["text"])
            #expect(query.contains(draft.title) && query.contains(draft.author) && query.contains(isbn))
            let parameters = try #require(body["parameters"] as? [String: Any])
            let search = try #require(parameters["search_options"] as? [String: Any])
            #expect(parameters["enable_search"] as? Bool == true)
            #expect(search["forced_search"] as? Bool == true && search["enable_source"] as? Bool == true)
            #expect(search["enable_citation"] as? Bool == true && search["citation_format"] as? String == "[ref_<number>]")
        } else {
            #expect((body["response_format"] as? [String: String])?["type"] == "json_object")
            #expect(body["enable_thinking"] as? Bool == true)
            #expect(body["thinking_budget"] as? Int == 4_096)
            #expect(body["parameters"] == nil)
            #expect((body["search_options"] as? [String: Any])?["enable_source"] == nil)
        }
    }

    @Test("《春天存留》首次联网失败后原生重试成功，只保留本轮来源和已填书目")
    func retriesSpringIntroductionAfterUnavailableSearch() async throws {
        let refusal = #"{"status":"error","identity":{"matched_title":"","matched_author":"","matched_isbn":""},"sections":[],"sources":[],"error":"当前环境未提供联网检索工具，无法联网交叉核实。"}"#
        let source = try #require(URL(string: "https://research.example/verified-introduction"))
        let success = try springIntroduction(source: "[ref_2]")
        let http = SequenceHTTPDataClient(responses: [
            (try nativeIntroductionReply(content: refusal, indexedURL: "https://research.example/first-search"), 200, [:]),
            (try nativeIntroductionReply(content: success, indexedURL: source.absoluteString), 200, [:])
        ])
        var config = AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        config.model = "qwen4-max"
        config.verifiedSearchConfigurationID = config.searchConfigurationID
        let service = AIEnrichmentService(client: OpenAICompatibleAIClient(httpClient: http), config: config)
        let draft = BookDraft(title: "春天存留", author: "沈书枝", isbn: "9787575314237",
                              publisher: "译林出版社", publishDate: PublicationDateParser.parse("2026-09"), totalPages: 398)

        let outcome = await service.enrich(draft: draft, targets: [.aiIntroduction])

        let paths = await http.requests.compactMap { $0.url?.path }
        #expect(paths == Array(repeating: "/api/v1/services/aigc/multimodal-generation/generation", count: 2))
        #expect(outcome.status == .found)
        #expect(outcome.issues.isEmpty && outcome.rejections.isEmpty)
        #expect(outcome.evidence == [.aiIntroduction: [source]])
        var expected = draft
        let introduction = try #require(outcome.draft.aiIntroduction)
        #expect(introduction.contains("《春天存留》"))
        expected.aiIntroduction = introduction
        #expect(outcome.draft == expected)
    }

    private func springIntroduction(source: String) throws -> String {
        let introduction: [String: Any] = [
            "status": "ok",
            "identity": ["matched_title": "春天存留", "matched_author": "沈书枝", "matched_isbn": "9787575314237"],
            "sections": [
                ["kind": "overview", "heading": "书中的时代坐标", "content": "《春天存留》讨论个人与时代的联系。"],
                ["kind": "analysis", "heading": "叙述视角的变化", "content": "通过不同人物的选择展开分析。"],
                ["kind": "experience", "heading": "缓慢展开的思考", "content": "细节留给读者反复思考的空间。"],
                ["kind": "recommendations", "heading": "适合关注历史的读者", "content": "可以进一步阅读同一时期的相关著作。"]
            ],
            "sources": [source]
        ]
        return String(decoding: try JSONSerialization.data(withJSONObject: introduction), as: UTF8.self)
    }

    private func nativeIntroductionReply(content: String, indexedURL: String) throws -> Data {
        let nativeIntroduction: [String: Any] = ["output": [
            "choices": [["message": ["content": [["text": content]]]]],
            "search_info": ["search_results": [["index": 2, "url": indexedURL]]]
        ]]
        return try JSONSerialization.data(withJSONObject: nativeIntroduction)
    }

    @Test("要求平台来源时不会把其他接口或地区的密钥迁移到百炼北京原生接口", arguments: [
        "https://dashscope-intl.aliyuncs.com/compatible-mode/v1",
        "https://api.example.com/v1",
        "https://dashscope.aliyuncs.com/other-path",
        "https://workspace-example.cn-beijing.maas.aliyuncs.com/other-path"
    ], ["qwen-plus", "qwen4-max"])
    func nativeSearchDoesNotRedirectConfiguredCredentials(endpoint: String, model: String) async {
        let http = StubHTTPDataClient(data: Data(), statusCode: 200)
        let client = OpenAICompatibleAIClient(httpClient: http)
        let config = AIConfig(platform: .bailian, endpoint: URL(string: endpoint)!, apiKey: "test-key", model: model, searchStrategy: .enableSearch)
        await #expect(throws: AIClientError.searchUnsupported) {
            _ = try await client.complete(
                request: AICompletionRequest(messages: [], requiresSearchReferences: true), config: config
            )
        }
        #expect(await http.lastRequest == nil)
    }

    @Test("百炼原生来源重复编号拒绝而不是选择任意链接")
    func rejectsDuplicateProviderReferenceIndices() async {
        let data = #"{"output":{"choices":[{"message":{"content":"{}"}}],"search_info":{"search_results":[{"index":1,"url":"https://one.example/book"},{"index":1,"url":"https://two.example/book"}]}}}"#.data(using: .utf8)!
        let client = OpenAICompatibleAIClient(httpClient: StubHTTPDataClient(data: data, statusCode: 200))
        await #expect(throws: AIClientError.duplicateReferenceIndex) {
            _ = try await client.complete(
                request: AICompletionRequest(messages: [], requiresSearchReferences: true),
                config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
            )
        }
    }

    @Test("区分来源列表结构错误与非正数来源编号", arguments: [
        (#"{"index":"private-response-marker","url":"https://one.example"}"#, AIClientError.invalidSearchReferences),
        (#"{"index":0,"url":"https://one.example"}"#, AIClientError.nonpositiveReferenceIndex)
    ])
    func identifiesInvalidNativeSearchReferences(source: String, expected: AIClientError) async {
        let data = Data(#"{"output":{"choices":[{"message":{"content":"ok"}}],"search_info":{"search_results":[\#(source)]}}}"#.utf8)
        let client = OpenAICompatibleAIClient(httpClient: StubHTTPDataClient(data: data, statusCode: 200))
        await #expect(throws: expected) {
            _ = try await client.complete(
                request: AICompletionRequest(messages: [], requiresSearchReferences: true),
                config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
            )
        }
    }

    @Test("百炼缺少来源列表仍返回空来源集合防止模型 URL 绕过绑定")
    func nativeResponseWithoutSourcesKeepsEmptyBinding() async throws {
        let data = #"{"output":{"choices":[{"message":{"content":"{}"}}]}}"#.data(using: .utf8)!
        let client = OpenAICompatibleAIClient(httpClient: StubHTTPDataClient(data: data, statusCode: 200))
        let response = try await client.complete(
            request: AICompletionRequest(messages: [], requiresSearchReferences: true),
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )
        #expect(response.searchReferences == [:])
    }

    @Test("百炼事实补全通过平台搜索编号绑定真实来源并保留带币种定价")
    func bailianFactsResolveProviderCitations() async throws {
        let content = #"{"status":"ok","identity":{"matched_title":"南怀瑾的最后100天","matched_author":"王国平","matched_isbn":"9787559860774"},"fields":{"publish_date":{"value":"2023-08-01","sources":["[ref_4]"]},"price":{"value":"人民币88.00元","sources":["[ref_4]"]}}}"#
        let envelope: [String: Any] = [
            "output": [
                "choices": [["message": ["content": content], "finish_reason": "stop"]],
                "search_info": ["search_results": [["index": 4, "title": "南怀瑾的最后100天(增订版)", "url": "https://product.dangdang.com/29617355.html"]]]
            ],
            "usage": ["input_tokens": 120, "output_tokens": 80, "total_tokens": 200]
        ]
        let http = StubHTTPDataClient(data: try JSONSerialization.data(withJSONObject: envelope), statusCode: 200)
        let service = AIEnrichmentService(
            client: OpenAICompatibleAIClient(httpClient: http),
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        let outcome = await service.enrich(
            draft: BookDraft(title: "南怀瑾的最后100天", author: "王国平", isbn: "9787559860774"),
            targets: [.publishDate, .price]
        )

        #expect(outcome.status == .found)
        #expect(outcome.draft.publishDate == PublicationDateParser.parse("2023-08-01"))
        #expect(outcome.draft.price == "人民币88.00元")
        #expect(outcome.evidence[.price] == [URL(string: "https://product.dangdang.com/29617355.html")!])
        #expect(outcome.tokenUsage == AITokenUsage(input: 120, output: 80, total: 200))
        let request = try #require(await http.lastRequest)
        #expect(request.url?.absoluteString == "https://dashscope.aliyuncs.com/api/v1/services/aigc/text-generation/generation")
        let body = try #require(JSONSerialization.jsonObject(with: request.httpBody!) as? [String: Any])
        let parameters = try #require(body["parameters"] as? [String: Any])
        let search = try #require(parameters["search_options"] as? [String: Any])
        #expect(search["forced_search"] as? Bool == true)
        #expect(search["enable_source"] as? Bool == true)
        #expect(search["enable_citation"] as? Bool == true)
        #expect(search["citation_format"] as? String == "[ref_<number>]")
        #expect(parameters["enable_thinking"] as? Bool == false)
    }

    @Test("读取模型列表时去重并优先展示平台推荐模型")
    func listsModels() async throws {
        let data = #"{"data":[{"id":"qwen-plus"},{"id":"qwen-max"},{"id":"qwen-plus"}]}"#.data(using: .utf8)!
        let http = StubHTTPDataClient(data: data, statusCode: 200)
        let client = OpenAICompatibleAIClient(httpClient: http)
        let config = AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")

        let models = try await client.listModels(config: config)

        #expect(models.map(\.id) == ["qwen-plus", "qwen-max"])
        #expect(await http.lastRequest?.url?.absoluteString
                == "https://dashscope.aliyuncs.com/compatible-mode/v1/models")
        #expect(await http.lastRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
    }

    @Test("429 按 Retry-After 仅重试一次并解码 token")
    func retriesRateLimitOnce() async throws {
        let success = #"{"choices":[{"message":{"content":"{\"status\":\"ok\"}"}}],"usage":{"prompt_tokens":12,"completion_tokens":8,"total_tokens":20}}"#.data(using: .utf8)!
        let http = SequenceHTTPDataClient(responses: [
            (Data(), 429, ["Retry-After": "0"]),
            (success, 200, [:])
        ])
        let client = OpenAICompatibleAIClient(httpClient: http)

        let response = try await client.complete(
            request: AICompletionRequest(messages: [AIChatMessage(role: "user", content: "test")]),
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        #expect(response.usage == AITokenUsage(input: 12, output: 8, total: 20))
        #expect(await http.requestCount == 2)
    }

    @Test("瞬时网络连接中断时重试一次")
    func retriesNetworkConnectionLostOnce() async throws {
        let success = #"{"choices":[{"message":{"content":"{\"status\":\"ok\"}"},"finish_reason":"stop"}]}"#.data(using: .utf8)!
        let http = ConnectionLostThenSuccessHTTPDataClient(success: success)
        let client = OpenAICompatibleAIClient(httpClient: http)

        let response = try await client.complete(
            request: AICompletionRequest(messages: [AIChatMessage(role: "user", content: "test")]),
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        #expect(response.content == #"{"status":"ok"}"#)
        #expect(await http.requestCount == 2)
    }

    @Test("保留模型达到长度上限的结束原因")
    func decodesLengthFinishReason() async throws {
        let data = #"{"choices":[{"message":{"content":"{\"status\":\"ok\""},"finish_reason":"length"}],"usage":{"prompt_tokens":12,"completion_tokens":4096,"total_tokens":4108}}"#.data(using: .utf8)!
        let client = OpenAICompatibleAIClient(
            httpClient: StubHTTPDataClient(data: data, statusCode: 200)
        )

        let response = try await client.complete(
            request: AICompletionRequest(messages: [AIChatMessage(role: "user", content: "test")]),
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        #expect(response.finishReason == .length)
        #expect(response.reachedOutputLimit)
    }

    @Test("长度截断即使没有正文也保留结束原因供服务层扩容重试")
    func decodesLengthFinishReasonWithNullContent() async throws {
        let data = #"{"choices":[{"message":{"content":null},"finish_reason":"length"}],"usage":{"prompt_tokens":4096,"completion_tokens":4096,"total_tokens":8192}}"#.data(using: .utf8)!
        let client = OpenAICompatibleAIClient(
            httpClient: StubHTTPDataClient(data: data, statusCode: 200)
        )

        let response = try await client.complete(
            request: AICompletionRequest(messages: [AIChatMessage(role: "user", content: "test")]),
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        #expect(response.content.isEmpty)
        #expect(response.finishReason == .length)
        #expect(response.reachedOutputLimit)
    }

    @Test("非有限 Retry-After 使用安全默认值", arguments: ["NaN", "Infinity"])
    func nonFiniteRetryAfterUsesSafeDefault(header: String) async {
        let http = SequenceHTTPDataClient(responses: [
            (Data(), 429, ["Retry-After": header])
        ])
        let client = OpenAICompatibleAIClient(
            httpClient: http,
            maximumRequestAttempts: 1
        )

        await #expect(throws: AIClientError.rateLimited(retryAfter: 1)) {
            _ = try await client.complete(
                request: AICompletionRequest(messages: []),
                config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
            )
        }
    }

    @Test("不同平台只发送各自的联网检索参数")
    func encodesSearchStrategyWithoutCrossPlatformParameters() async throws {
        let success = #"{"choices":[{"message":{"content":"ok"}}]}"#.data(using: .utf8)!
        let cases: [(AIPlatformPreset, String, AISearchStrategy)] = [
            (.bailian, "qwen-plus", .enableSearch),
            (.openRouter, "openai/gpt-5-mini", .onlineSuffix),
            (.openAI, "gpt-5-search-api", .openAIWebSearch)
        ]

        for (preset, model, strategy) in cases {
            let http = StubHTTPDataClient(data: success, statusCode: 200)
            let client = OpenAICompatibleAIClient(httpClient: http)
            let config = AIConfig(
                platform: preset,
                endpoint: preset.defaultEndpoint,
                apiKey: "test-key",
                model: model,
                searchStrategy: strategy
            )

            _ = try await client.complete(
                request: AICompletionRequest(
                    messages: [AIChatMessage(role: "user", content: "test")]
                ),
                config: config
            )

            let request = try #require(await http.lastRequest)
            let bodyData = try #require(request.httpBody)
            let body = try #require(
                JSONSerialization.jsonObject(with: bodyData) as? [String: Any]
            )
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")

            switch strategy {
            case .enableSearch:
                #expect(body["enable_search"] as? Bool == true)
                let searchOptions = try #require(body["search_options"] as? [String: Any])
                #expect(searchOptions["forced_search"] as? Bool == true)
                #expect(body["web_search_options"] == nil)
                #expect(body["model"] as? String == model)
            case .onlineSuffix:
                #expect(body["enable_search"] == nil)
                #expect(body["web_search_options"] == nil)
                #expect(body["model"] as? String == "\(model):online")
            case .openAIWebSearch:
                #expect(body["enable_search"] == nil)
                #expect(body["web_search_options"] is [String: Any])
                #expect(body["model"] as? String == model)
            case .none:
                Issue.record("测试用例不应包含不联网策略")
            }
        }
    }

    @Test("百炼强制联网参数不泄漏到自定义兼容接口")
    func bailianForcedSearchDoesNotAffectCustomEndpoints() async throws {
        let success = #"{"choices":[{"message":{"content":"ok"}}]}"#.data(using: .utf8)!
        let http = StubHTTPDataClient(data: success, statusCode: 200)
        let client = OpenAICompatibleAIClient(httpClient: http)
        let config = AIConfig(
            platform: .custom,
            endpoint: URL(string: "https://api.example.com/v1")!,
            apiKey: "test-key",
            model: "search-model",
            searchStrategy: .enableSearch
        )

        _ = try await client.complete(
            request: AICompletionRequest(messages: [AIChatMessage(role: "user", content: "test")]),
            config: config
        )

        let request = try #require(await http.lastRequest)
        let bodyData = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(body["enable_search"] as? Bool == true)
        #expect(body["search_options"] == nil)
    }

    @Test("百炼连接探针关闭深度思考并限制输出长度")
    func bailianProbeUsesFastGenerationOptions() async throws {
        let success = #"{"choices":[{"message":{"content":"ok"}}]}"#.data(using: .utf8)!
        let http = StubHTTPDataClient(data: success, statusCode: 200)
        let client = OpenAICompatibleAIClient(httpClient: http)

        _ = try await client.complete(
            request: AISearchCapabilityProbe.bailianRequest(),
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        let request = try #require(await http.lastRequest)
        let bodyData = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(body["enable_thinking"] as? Bool == false)
        #expect(body["max_tokens"] as? Int == 256)
    }

    @Test("百炼深度思考请求限制思维链并使用总输出预算")
    func bailianThinkingRequestUsesBoundedCompletionBudget() async throws {
        let success = #"{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}]}"#.data(using: .utf8)!
        let http = StubHTTPDataClient(data: success, statusCode: 200)
        let client = OpenAICompatibleAIClient(httpClient: http)

        _ = try await client.complete(
            request: AICompletionRequest(
                messages: [AIChatMessage(role: "user", content: "test")],
                maximumCompletionTokens: 12_288,
                enableThinking: true,
                thinkingBudget: 4_096
            ),
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        let request = try #require(await http.lastRequest)
        let bodyData = try #require(request.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: bodyData) as? [String: Any])
        #expect(body["max_completion_tokens"] as? Int == 12_288)
        #expect(body["thinking_budget"] as? Int == 4_096)
        #expect(body["max_tokens"] == nil)
    }

    @Test("连接测试可使用独立的较短补全超时")
    func supportsShorterCompletionTimeoutForConnectionProbe() async throws {
        let success = #"{"choices":[{"message":{"content":"ok"}}]}"#.data(using: .utf8)!
        let http = StubHTTPDataClient(data: success, statusCode: 200)
        let client = OpenAICompatibleAIClient(
            httpClient: http,
            completionTimeoutInterval: 30
        )

        _ = try await client.complete(
            request: AICompletionRequest(messages: [AIChatMessage(role: "user", content: "test")]),
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        #expect(await http.lastRequest?.timeoutInterval == 30)
    }

    @Test("单次生成请求可覆盖客户端默认超时时间")
    func requestSpecificCompletionTimeoutOverridesDefault() async throws {
        let success = #"{"choices":[{"message":{"content":"ok"}}]}"#.data(using: .utf8)!
        let http = StubHTTPDataClient(data: success, statusCode: 200)
        let client = OpenAICompatibleAIClient(
            httpClient: http,
            completionTimeoutInterval: 90
        )

        _ = try await client.complete(
            request: AICompletionRequest(
                messages: [AIChatMessage(role: "user", content: "test")],
                timeoutInterval: 600
            ),
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )

        #expect(await http.lastRequest?.timeoutInterval == 600)
    }

    @Test("未启用联网策略时不发出请求")
    func rejectsUnsupportedSearchBeforeSending() async {
        let http = StubHTTPDataClient(data: Data(), statusCode: 200)
        let client = OpenAICompatibleAIClient(httpClient: http)
        let config = AIConfig(
            platform: .deepSeek,
            endpoint: AIPlatformPreset.deepSeek.defaultEndpoint,
            apiKey: "test-key",
            model: "deepseek-chat",
            searchStrategy: .none
        )

        await #expect(throws: AIClientError.searchUnsupported) {
            _ = try await client.complete(
                request: AICompletionRequest(messages: []),
                config: config
            )
        }
        #expect(await http.lastRequest == nil)
    }

    @Test("区分 401 凭证失败与 403 权限不足", arguments: [401, 403])
    func mapsAuthenticationFailures(statusCode: Int) async {
        let http = StubHTTPDataClient(data: Data(), statusCode: statusCode)
        let client = OpenAICompatibleAIClient(httpClient: http)

        let expected: AIClientError = statusCode == 401 ? .unauthorized : .forbidden
        await #expect(throws: expected) {
            _ = try await client.listModels(
                config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
            )
        }
    }

    @Test("模型不存在与 Endpoint 路径错误有独立错误语义")
    func distinguishesModelAndEndpointFailures() async {
        let config = AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        let missingModel = #"{"code":"InvalidParameter","message":"Model not exist."}"#
            .data(using: .utf8)!
        await #expect(throws: AIClientError.modelUnavailable(statusCode: 400)) {
            _ = try await OpenAICompatibleAIClient(
                httpClient: StubHTTPDataClient(data: missingModel, statusCode: 400)
            ).complete(request: AICompletionRequest(messages: []), config: config)
        }

        let missingEndpoint = #"{"message":"Not Found"}"#.data(using: .utf8)!
        await #expect(throws: AIClientError.endpointUnavailable) {
            _ = try await OpenAICompatibleAIClient(
                httpClient: StubHTTPDataClient(data: missingEndpoint, statusCode: 404)
            ).complete(request: AICompletionRequest(messages: []), config: config)
        }
        let rejectedParameter = Data(#"{"error":{"message":"response format not found for this model: private-response-marker"}}"#.utf8)
        await #expect(throws: AIClientError.unexpectedStatus(400)) {
            _ = try await OpenAICompatibleAIClient(
                httpClient: StubHTTPDataClient(data: rejectedParameter, statusCode: 400)
            ).complete(request: AICompletionRequest(messages: []), config: config)
        }
    }

    @Test("最终 429 保留 Retry-After 并只尝试两次")
    func finalRateLimitStopsAfterOneRetry() async {
        let http = SequenceHTTPDataClient(responses: [
            (Data(), 429, ["Retry-After": "0"]),
            (Data(), 429, ["Retry-After": "7"])
        ])
        let client = OpenAICompatibleAIClient(httpClient: http)

        await #expect(throws: AIClientError.rateLimited(retryAfter: 7)) {
            _ = try await client.complete(
                request: AICompletionRequest(messages: []),
                config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
            )
        }
        #expect(await http.requestCount == 2)
    }

    @Test("连接探针可关闭 HTTP 层重试以免和外层重试叠加")
    func requestRetryCanBeDisabled() async {
        let http = SequenceHTTPDataClient(responses: [
            (Data(), 429, ["Retry-After": "0"]),
            (Data(), 200, [:])
        ])
        let client = OpenAICompatibleAIClient(
            httpClient: http,
            maximumRequestAttempts: 1
        )

        await #expect(throws: AIClientError.rateLimited(retryAfter: 0)) {
            _ = try await client.complete(
                request: AICompletionRequest(messages: []),
                config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
            )
        }
        #expect(await http.requestCount == 1)
    }

    @Test("服务端错误、超大响应和缺失 usage 都有稳定语义")
    func handlesServerAndResponseBoundaries() async throws {
        let serverClient = OpenAICompatibleAIClient(
            httpClient: StubHTTPDataClient(data: Data(), statusCode: 503)
        )
        await #expect(throws: AIClientError.server(statusCode: 503)) {
            _ = try await serverClient.listModels(
                config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
            )
        }

        let oversizedClient = OpenAICompatibleAIClient(
            httpClient: StubHTTPDataClient(
                data: Data(repeating: 0, count: 2_000_001),
                statusCode: 200
            )
        )
        await #expect(throws: AIClientError.responseTooLarge) {
            _ = try await oversizedClient.listModels(
                config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
            )
        }

        let noUsage = #"{"choices":[{"message":{"content":"ok"}}]}"#.data(using: .utf8)!
        let response = try await OpenAICompatibleAIClient(
            httpClient: StubHTTPDataClient(data: noUsage, statusCode: 200)
        ).complete(
            request: AICompletionRequest(messages: []),
            config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
        )
        #expect(response.usage == .unknown)
    }

    @Test("最终 AI HTTP 请求体超过字节预算时不发送")
    func rejectsOversizedRequestBodyBeforeSending() async {
        let success = #"{"choices":[{"message":{"content":"ok"}}]}"#.data(using: .utf8)!
        let http = StubHTTPDataClient(data: success, statusCode: 200)
        let client = OpenAICompatibleAIClient(httpClient: http)
        let oversizedPrompt = String(repeating: "请", count: 100_000)

        await #expect(throws: AIClientError.requestTooLarge) {
            _ = try await client.complete(
                request: AICompletionRequest(
                    messages: [AIChatMessage(role: "user", content: oversizedPrompt)]
                ),
                config: AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")
            )
        }
        #expect(await http.lastRequest == nil)
    }

    @Test("超时、取消与无效 JSON 保持可区分语义")
    func propagatesTimeoutCancellationAndInvalidJSON() async {
        let config = AIPlatformPreset.bailian.defaultConfig(apiKey: "test-key")

        await #expect(throws: URLError.self) {
            _ = try await OpenAICompatibleAIClient(
                httpClient: ThrowingHTTPDataClient(failure: .timeout)
            ).listModels(config: config)
        }
        await #expect(throws: CancellationError.self) {
            _ = try await OpenAICompatibleAIClient(
                httpClient: ThrowingHTTPDataClient(failure: .cancelled)
            ).complete(request: AICompletionRequest(messages: []), config: config)
        }
        await #expect(throws: AIClientError.invalidJSON) {
            _ = try await OpenAICompatibleAIClient(
                httpClient: StubHTTPDataClient(data: Data("not-json".utf8), statusCode: 200)
            ).listModels(config: config)
        }
    }

    @Test("生产 AI HTTP 客户端在读取内存前拒绝超限下载")
    func secureHTTPClientRejectsOversizedDownload() async {
        let rawResponse = Data(
            "HTTP/1.1 200 OK\r\nContent-Length: 17\r\nConnection: close\r\n\r\n12345678901234567".utf8
        )
        let factory = RecordingAIPinnedConnectionFactory(response: rawResponse)
        let client = SecureAIHTTPDataClient(
            maximumResponseBytes: 16,
            hostResolver: PublicAIHostResolver(),
            transport: NetworkPinnedHTTPTransport(connectionFactory: factory)
        )

        await #expect(throws: HTTPDataClientError.responseTooLarge) {
            _ = try await client.data(for: URLRequest(url: URL(string: "https://example.com/test")!))
        }
    }

    @Test("固定地址传输解码分块响应并按解码后正文执行上限")
    func pinnedTransportDecodesChunkedResponseWithinLimit() async throws {
        let rawResponse = Data(
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n2\r\nok\r\n0\r\n\r\n".utf8
        )
        let factory = RecordingAIPinnedConnectionFactory(response: rawResponse)
        let client = SecureAIHTTPDataClient(
            maximumResponseBytes: 2,
            hostResolver: PublicAIHostResolver(),
            transport: NetworkPinnedHTTPTransport(connectionFactory: factory)
        )

        let (data, response) = try await client.data(for: URLRequest(
            url: URL(string: "https://example.com/v1/models")!
        ))

        #expect(data == Data("ok".utf8))
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
    }

    @Test("固定地址传输接受合法的分块尾部字段")
    func pinnedTransportAcceptsChunkedTrailers() async throws {
        let rawResponse = Data(
            "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n2\r\nok\r\n0\r\nX-Trace: done\r\n\r\n".utf8
        )
        let factory = RecordingAIPinnedConnectionFactory(response: rawResponse)
        let transport = NetworkPinnedHTTPTransport(connectionFactory: factory)

        let (data, _) = try await transport.data(
            for: URLRequest(url: URL(string: "https://example.com/v1/models")!),
            connectingTo: "93.184.216.34",
            serverName: "example.com",
            port: 443,
            maximumResponseBytes: 2
        )

        #expect(data == Data("ok".utf8))
    }

    @Test("生产 AI HTTP 客户端只拨号到已校验的数值地址并保留原主机名")
    func secureHTTPClientPinsValidatedAddress() async throws {
        let transport = RecordingAIPinnedHTTPTransport(
            responseData: Data("ok".utf8),
            statusCode: 200
        )
        let client = SecureAIHTTPDataClient(
            hostResolver: PublicAIHostResolver(),
            transport: transport
        )

        _ = try await client.data(for: URLRequest(
            url: URL(string: "https://example.com/v1/models")!
        ))

        let calls = await transport.recordedCalls
        #expect(calls.count == 1)
        #expect(calls.first?.address == "93.184.216.34")
        #expect(calls.first?.serverName == "example.com")
        #expect(calls.first?.port == 443)
    }

    @Test("固定地址传输使用数值地址建连并在 HTTP 与 TLS 中保留原主机名")
    func pinnedTransportPreservesOriginalHostIdentity() async throws {
        let rawResponse = Data(
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok".utf8
        )
        let factory = RecordingAIPinnedConnectionFactory(response: rawResponse)
        let client = SecureAIHTTPDataClient(
            hostResolver: PublicAIHostResolver(),
            transport: NetworkPinnedHTTPTransport(connectionFactory: factory)
        )

        let (data, _) = try await client.data(for: URLRequest(
            url: URL(string: "https://example.com/v1/models?api-version=2025-01-01")!
        ))

        #expect(data == Data("ok".utf8))
        let call = try #require(await factory.recordedCalls.first)
        #expect(call.address == "93.184.216.34")
        #expect(call.serverName == "example.com")
        #expect(call.port == 443)
        let wireRequest = String(decoding: call.requestData, as: UTF8.self)
        #expect(wireRequest.hasPrefix("GET /v1/models?api-version=2025-01-01 HTTP/1.1\r\n"))
        #expect(wireRequest.contains("Host: example.com\r\n"))
        #expect(wireRequest.contains("Accept-Encoding: identity\r\n"))
    }

    @Test("同源重定向会重新解析、重新校验并固定新的数值地址")
    func secureHTTPClientRepinsSafeRedirects() async throws {
        let resolver = SequenceAIHostResolver(addressBatches: [
            ["93.184.216.34"],
            ["93.184.216.35"]
        ])
        let transport = SequenceAIPinnedHTTPTransport(responses: [
            (Data(), 307, ["Location": "/v2/models"]),
            (Data("ok".utf8), 200, [:])
        ])
        let client = SecureAIHTTPDataClient(
            hostResolver: resolver,
            transport: transport
        )

        let (data, response) = try await client.data(for: URLRequest(
            url: URL(string: "https://example.com/v1/models")!
        ))

        #expect(data == Data("ok".utf8))
        #expect(response.url?.absoluteString == "https://example.com/v2/models")
        #expect(await resolver.queriedHosts == ["example.com", "example.com"])
        let calls = await transport.recordedCalls
        #expect(calls.map(\.address) == ["93.184.216.34", "93.184.216.35"])
        #expect(calls.map(\.url.path) == ["/v1/models", "/v2/models"])
    }

    @Test("固定地址连接失败时只在已校验地址集合内故障转移")
    func secureHTTPClientFailsOverWithinValidatedAddresses() async throws {
        let resolver = SequenceAIHostResolver(addressBatches: [[
            "93.184.216.34", "93.184.216.35"
        ]])
        let transport = FailoverAIPinnedHTTPTransport(failingAddress: "93.184.216.34")
        let client = SecureAIHTTPDataClient(
            hostResolver: resolver,
            transport: transport
        )

        let (data, _) = try await client.data(for: URLRequest(
            url: URL(string: "https://example.com/v1/models")!
        ))

        #expect(data == Data("ok".utf8))
        #expect(await transport.attemptedAddresses == ["93.184.216.34", "93.184.216.35"])
        #expect(await resolver.queriedHosts == ["example.com"])
    }

    @Test("普通元数据 HTTP 客户端在读取内存前拒绝超限下载")
    func metadataHTTPClientRejectsOversizedDownload() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OversizedDownloadURLProtocol.self]
        let client = URLSessionHTTPDataClient(
            configuration: configuration,
            maximumResponseBytes: 16
        )

        await #expect(throws: HTTPDataClientError.responseTooLarge) {
            _ = try await client.data(for: URLRequest(url: URL(string: "https://example.com/test")!))
        }
    }

    @Test("普通元数据 HTTP 客户端分别拒绝降级 HTTP 和跨主机 HTTPS 重定向")
    func metadataHTTPClientRejectsUnsafeRedirects() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MetadataRedirectURLProtocol.self]
        let client = URLSessionHTTPDataClient(configuration: configuration)

        MetadataRedirectURLProtocol.reset()
        var downgradeRequest = URLRequest(url: URL(string: "https://book.douban.com/downgrade")!)
        downgradeRequest.timeoutInterval = 0.1
        _ = try? await client.data(for: downgradeRequest)
        #expect(!MetadataRedirectURLProtocol.didReachRedirectTarget)

        MetadataRedirectURLProtocol.reset()
        var crossHostRequest = URLRequest(url: URL(string: "https://book.douban.com/cross-host")!)
        crossHostRequest.timeoutInterval = 0.1
        _ = try? await client.data(for: crossHostRequest)
        #expect(!MetadataRedirectURLProtocol.didReachRedirectTarget)
    }

    @Test("书目服务同站重定向前重新确认查询资格", arguments: [true, false])
    func metadataRedirectRechecksEligibility(canContinue: Bool) async throws {
        actor Gate {
            var checks = 0
            func allows(_ subsequent: Bool) -> Bool {
                checks += 1
                return checks == 1 || subsequent
            }
        }
        let gate = Gate()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MetadataRedirectURLProtocol.self]
        let client = URLSessionHTTPDataClient(configuration: configuration)
        let request = URLRequest(url: URL(string: "https://catalog.example/same-origin")!, timeoutInterval: 3)
        do {
            let (_, response) = try await EnrichmentRequestEligibility.$current.withValue({
                await gate.allows(canContinue)
            }) { try await client.data(for: request) }
            #expect(canContinue)
            #expect(response.url?.path == "/catalog-result")
        } catch is CancellationError {
            #expect(!canContinue)
        }
        #expect(await gate.checks == 2)
    }

    @Test("无 Content-Length 的响应按分块累计并在超限块到达时拒绝")
    func responseBufferRejectsOversizedChunkBeforeAppendingIt() throws {
        var buffer = BoundedHTTPResponseBuffer(maximumResponseBytes: 16)
        try buffer.append(Data(repeating: 1, count: 8))
        try buffer.append(Data(repeating: 2, count: 8))

        #expect(throws: HTTPDataClientError.responseTooLarge) {
            try buffer.append(Data(repeating: 3, count: 8))
        }
        #expect(buffer.data.count == 16)
    }

    @Test("生产 AI HTTP 客户端取消任务时停止底层加载")
    func secureHTTPClientCancellationStopsLoading() async {
        let transport = CancellationTrackingAIPinnedHTTPTransport()
        let client = SecureAIHTTPDataClient(
            hostResolver: PublicAIHostResolver(),
            transport: transport
        )
        let task = Task {
            try await client.data(for: URLRequest(url: URL(string: "https://example.com/pending")!))
        }

        for _ in 0..<100 where !(await transport.hasStarted) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await transport.hasStarted)

        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        for _ in 0..<100 where !(await transport.hasStopped) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(await transport.hasStopped)
    }
}

private struct PublicAIHostResolver: AIHostAddressResolving {
    func resolve(_ host: String) async throws -> [String] {
        ["93.184.216.34"]
    }
}

private actor QwenBookSearchReplay: HTTPDataClient {
    private(set) var requests: [URLRequest] = []
    private let matchedISBN: String?
    private let priceReference: String

    init(matchedISBN: String? = nil, priceReference: String = "[ref_2]") {
        self.matchedISBN = matchedISBN
        self.priceReference = priceReference
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let requestData = try #require(request.httpBody)
        let body = try JSONSerialization.jsonObject(with: requestData) as? [String: Any]
        let parameters = body?["parameters"] as? [String: Any]
        let format = parameters?["response_format"] as? [String: Any]
        let schema = format?["json_schema"] as? [String: Any]
        let search = parameters?["search_options"] as? [String: Any]
        let strictSearch = request.url?.path == "/api/v1/services/aigc/multimodal-generation/generation"
            && format?["type"] as? String == "json_schema" && schema?["strict"] as? Bool == true
            && parameters?["enable_search"] as? Bool == true && search?["forced_search"] as? Bool == true
            && search?["enable_source"] as? Bool == true && search?["enable_citation"] as? Bool == true
            && search?["citation_format"] as? String == "[ref_<number>]"
        let identity: [String: Any] = ["matched_title": "西方哲学十五讲", "matched_author": "张志伟",
                                       "matched_isbn": matchedISBN as Any? ?? NSNull()]
        let fields: [String: Any] = ["price": ["value": "人民币58.00元", "sources": [priceReference]], "translator": NSNull()]
        let factData = try JSONSerialization.data(withJSONObject: ["status": "ok", "identity": identity, "fields": fields])
        let facts = String(decoding: factData, as: UTF8.self)
        // With json_object the live native endpoint returned one complete fact object inside an array.
        let text = strictSearch ? facts : "[\(facts)]"
        let native: [String: Any] = ["output": [
            "choices": [["finish_reason": "stop", "message": ["content": [["text": text]]]]],
            "search_info": ["search_results": [["index": 2, "url": "https://catalog.example/book"]]]
        ]]
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (try JSONSerialization.data(withJSONObject: native), response)
    }
}

private actor RecordingAIPinnedHTTPTransport: AIPinnedHTTPTransport {
    struct Call: Sendable {
        let address: String
        let serverName: String
        let port: UInt16
    }

    private let responseData: Data
    private let statusCode: Int
    private(set) var recordedCalls: [Call] = []

    init(responseData: Data, statusCode: Int) {
        self.responseData = responseData
        self.statusCode = statusCode
    }

    func data(
        for request: URLRequest,
        connectingTo address: String,
        serverName: String,
        port: UInt16,
        maximumResponseBytes: Int
    ) async throws -> (Data, HTTPURLResponse) {
        recordedCalls.append(Call(address: address, serverName: serverName, port: port))
        guard responseData.count <= maximumResponseBytes else {
            throw HTTPDataClientError.responseTooLarge
        }
        return (
            responseData,
            HTTPURLResponse(
                url: request.url!,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
        )
    }
}

private actor RecordingAIPinnedConnectionFactory: AIPinnedConnectionFactory {
    struct Call: Sendable {
        let address: String
        let serverName: String
        let port: UInt16
        let requestData: Data
    }

    private let response: Data
    private(set) var recordedCalls: [Call] = []

    init(response: Data) {
        self.response = response
    }

    func exchange(
        requestData: Data,
        connectingTo address: String,
        serverName: String,
        port: UInt16,
        timeout: TimeInterval,
        maximumWireBytes: Int
    ) async throws -> Data {
        recordedCalls.append(Call(
            address: address,
            serverName: serverName,
            port: port,
            requestData: requestData
        ))
        return response
    }
}

private actor SequenceAIHostResolver: AIHostAddressResolving {
    private var addressBatches: [[String]]
    private(set) var queriedHosts: [String] = []

    init(addressBatches: [[String]]) {
        self.addressBatches = addressBatches
    }

    func resolve(_ host: String) async throws -> [String] {
        queriedHosts.append(host)
        return addressBatches.removeFirst()
    }
}

private actor SequenceAIPinnedHTTPTransport: AIPinnedHTTPTransport {
    struct Call: Sendable {
        let address: String
        let url: URL
    }

    private var responses: [(Data, Int, [String: String])]
    private(set) var recordedCalls: [Call] = []

    init(responses: [(Data, Int, [String: String])]) {
        self.responses = responses
    }

    func data(
        for request: URLRequest,
        connectingTo address: String,
        serverName: String,
        port: UInt16,
        maximumResponseBytes: Int
    ) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        recordedCalls.append(Call(address: address, url: url))
        let next = responses.removeFirst()
        return (
            next.0,
            HTTPURLResponse(
                url: url,
                statusCode: next.1,
                httpVersion: "HTTP/1.1",
                headerFields: next.2
            )!
        )
    }
}

private actor FailoverAIPinnedHTTPTransport: AIPinnedHTTPTransport {
    private let failingAddress: String
    private(set) var attemptedAddresses: [String] = []

    init(failingAddress: String) {
        self.failingAddress = failingAddress
    }

    func data(
        for request: URLRequest,
        connectingTo address: String,
        serverName: String,
        port: UInt16,
        maximumResponseBytes: Int
    ) async throws -> (Data, HTTPURLResponse) {
        attemptedAddresses.append(address)
        if address == failingAddress {
            throw NWError.posix(.ECONNREFUSED)
        }
        return (
            Data("ok".utf8),
            HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
        )
    }
}

private struct ThrowingHTTPDataClient: HTTPDataClient {
    enum Failure: Sendable {
        case timeout
        case cancelled
    }

    let failure: Failure

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        switch failure {
        case .timeout:
            throw URLError(.timedOut)
        case .cancelled:
            throw CancellationError()
        }
    }
}

private final class OversizedDownloadURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Length": "17"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(repeating: 0, count: 17))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class MetadataRedirectURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var reachedRedirectTarget = false

    static var didReachRedirectTarget: Bool {
        lock.withLock { reachedRedirectTarget }
    }

    static func reset() {
        lock.withLock { reachedRedirectTarget = false }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if request.url?.host == "attacker.example" || request.url?.path == "/catalog-result" {
            if request.url?.host == "attacker.example" { Self.lock.withLock { Self.reachedRedirectTarget = true } }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("unexpected".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        let redirectURL: URL
        switch request.url?.path {
        case "/same-origin": redirectURL = URL(string: "https://catalog.example/catalog-result")!
        case "/cross-host": redirectURL = URL(string: "https://attacker.example/private")!
        default: redirectURL = URL(string: "http://book.douban.com/private")!
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": redirectURL.absoluteString]
        )!
        client?.urlProtocol(
            self,
            wasRedirectedTo: URLRequest(url: redirectURL),
            redirectResponse: response
        )
    }

    override func stopLoading() {}
}

private actor CancellationTrackingAIPinnedHTTPTransport: AIPinnedHTTPTransport {
    private(set) var hasStarted = false
    private(set) var hasStopped = false

    func data(
        for request: URLRequest,
        connectingTo address: String,
        serverName: String,
        port: UInt16,
        maximumResponseBytes: Int
    ) async throws -> (Data, HTTPURLResponse) {
        hasStarted = true
        do {
            try await Task.sleep(for: .seconds(60))
            throw URLError(.timedOut)
        } catch is CancellationError {
            hasStopped = true
            throw CancellationError()
        }
    }
}

private actor StubHTTPDataClient: HTTPDataClient {
    private let data: Data
    private let statusCode: Int
    private(set) var lastRequest: URLRequest?

    init(data: Data, statusCode: Int) {
        self.data = data
        self.statusCode = statusCode
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lastRequest = request
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: nil
        )!
        return (data, response)
    }
}

private actor SequenceHTTPDataClient: HTTPDataClient {
    private var responses: [(Data, Int, [String: String])]
    private(set) var requestCount = 0
    private(set) var requests: [URLRequest] = []

    init(responses: [(Data, Int, [String: String])]) {
        self.responses = responses
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requestCount += 1
        requests.append(request)
        let next = responses.removeFirst()
        return (
            next.0,
            HTTPURLResponse(
                url: request.url!,
                statusCode: next.1,
                httpVersion: "HTTP/1.1",
                headerFields: next.2
            )!
        )
    }
}

private actor ConnectionLostThenSuccessHTTPDataClient: HTTPDataClient {
    private let success: Data
    private(set) var requestCount = 0

    init(success: Data) {
        self.success = success
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requestCount += 1
        if requestCount == 1 {
            throw URLError(.networkConnectionLost)
        }
        return (
            success,
            HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
        )
    }
}
