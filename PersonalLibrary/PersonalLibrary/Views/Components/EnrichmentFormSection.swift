import SwiftUI

enum EnrichmentCoverStatus: Equatable {
    case found, notFound
    case unavailable(CatalogCoverAccessIssue)

    var notice: String? {
        switch self {
        case .found: return nil
        case .notFound: return "未取得与这本书匹配的封面，可在「封面」处手动选择。"
        case .unavailable(.blockedAddress):
            return "封面来源的网络地址未通过安全检查。请检查 VPN 或代理的 DNS 设置，或换个网络后重试。"
        case .unavailable(.sourceRestricted):
            return "书目网站限制了本次封面请求。可稍后重试，或在「封面」处手动选择。"
        case .unavailable(.network):
            return "暂时无法从书目网站下载封面。请检查网络连接后重试，或在「封面」处手动选择。"
        }
    }
}

struct WeReadFormReport {
    var detail = "未连接，已跳过"
    var filledFields: [String] = []
    var metadata: WeReadEnrichResult?
    var savedReadingFields: [String] = []
    var saveIssue: String?
}

struct EnrichmentFormResult {
    let outcome: EnrichmentOutcome
    private let metadataFields: [String]
    var filledFields: [String] { metadataFields + (coverStatus == .found ? ["封面"] : []) }
    struct SourceLink: Hashable {
        let field: EnrichmentField
        let url: URL
    }
    let sourceLinks: [SourceLink]
    private let metadataWithSources: [String]
    var fieldsWithSources: [String] { metadataWithSources + (coverStatus == .found ? ["封面（书目网站）"] : []) }
    let preservedFields: [String]
    let weRead: WeReadFormReport?
    var coverStatus: EnrichmentCoverStatus?
    private let completedScopeNotice: String?
    private var identityDidChange = false

    static func identityChanged(current: BookDraft, weRead: WeReadFormReport? = nil) -> Self {
        let empty = EnrichmentOutcome(originalDraft: current, draft: current)
        var priorReport = weRead
        priorReport?.filledFields = []
        priorReport?.metadata = nil
        var result = Self(outcome: empty, applied: empty, weRead: priorReport)
        result.identityDidChange = true
        return result
    }

    init(
        outcome: EnrichmentOutcome,
        applied: EnrichmentOutcome,
        weRead: WeReadFormReport? = nil,
        mode: EnrichmentMode = .aiOnly
    ) {
        self.outcome = applied
        self.weRead = weRead
        if outcome.aiStatus == .notAttempted, mode.aiTargets(in: outcome.originalDraft.missingFields).isEmpty {
            switch mode {
            case .aiBibliographyOnly: completedScopeNotice = "书目资料已齐全，无需查询"
            case .aiIntroductionOnly: completedScopeNotice = "已有 AI 简介，无需生成"
            case .traditionalOnly, .full, .aiOnly: completedScopeNotice = nil
            }
        } else {
            completedScopeNotice = nil
        }
        let fields = EnrichmentField.allCases
        let appliedFields = applied.changedFields
        let skipped = outcome.changedFields.subtracting(appliedFields)
        let weReadFields = weRead?.filledFields ?? []
        let otherFields = fields.filter { appliedFields.contains($0) && !weReadFields.contains($0.displayName) }
        metadataFields = weReadFields + otherFields.map(\.displayName)
        metadataWithSources = weReadFields.map { "\($0)（微信读书）" } + otherFields.map { field in
            let source = applied.fieldSources[field]
                ?? (applied.evidence[field]?.isEmpty == false ? "AI 联网检索" : nil)
            return source.map { "\(field.displayName)（\($0)）" } ?? field.displayName
        }
        sourceLinks = otherFields.flatMap { field -> [SourceLink] in
            guard applied.fieldSources[field] == nil, applied.rejections[field] == nil else { return [] }
            var seen = Set<URL>()
            return (applied.evidence[field] ?? []).compactMap { url in
                guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
                      url.host?.isEmpty == false, url.user == nil, url.password == nil,
                      seen.insert(url).inserted else { return nil }
                return SourceLink(field: field, url: url)
            }
        }
        preservedFields = fields.filter(skipped.contains).map(\.displayName)
    }

    var retryMode: EnrichmentMode? {
        guard !isCancelled, !identityDidChange, rejectedContentStage == .introduction,
              outcome.draft.missingFields.contains(.aiIntroduction) else { return nil }
        return .aiIntroductionOnly
    }

    var headlineListsFields: Bool {
        retryMode != nil && (1...2).contains(filledFields.count)
    }

    var headline: String {
        if identityDidChange { return "书名、作者或 ISBN 已更改。上次查到的书目资料已忽略，请按当前信息重新补全。" }
        if isCancelled { return "补全已停止" }
        if !filledFields.isEmpty {
            if headlineListsFields { return "已填入" + filledFields.joined(separator: "和") }
            if issue != nil || !outcome.rejections.isEmpty || coverStatus?.notice != nil {
                return "部分补全，已填入 \(filledFields.count) 项"
            }
            return "已填入 \(filledFields.count) 项书目信息"
        }
        if !preservedFields.isEmpty { return "已保留表单中的修改" }
        if weRead?.savedReadingFields.isEmpty == false { return "微信读书已更新阅读信息" }
        if coverStatus == .notFound, outcome.originalDraft.missingFields.isEmpty {
            return "书目信息已齐全，封面暂缺"
        }
        if case .unavailable = coverStatus, issue == nil, outcome.rejections.isEmpty {
            return "封面查询未完成"
        }
        if let completedScopeNotice { return completedScopeNotice }
        if outcome.originalDraft.missingFields.isEmpty { return "书目信息已完整，无需补全" }
        if let stage = rejectedContentStage {
            switch stage {
            case .facts: return "AI 返回的书目资料未通过校验"
            case .publication: return "AI 返回的出版资料未通过校验"
            case .introduction: return "简介暂未生成"
            }
        }
        if issue != nil || !outcome.rejections.isEmpty { return "本次未填入新资料" }
        let statuses = outcome.sourceReports.map(\.status) + [outcome.aiStatus]
        if statuses.contains(.noNewFields) { return "已匹配到这本书，来源暂缺所需资料" }
        if statuses.allSatisfy({ $0 == .notAttempted }) { return "本次未查询书目资料" }
        return "未查到可采用的资料，可核对书名、作者或 ISBN 后重试"
    }

    var issue: String? {
        guard !isCancelled else { return nil }
        if !outcome.aiIssues.isEmpty {
            if filledFields.isEmpty, rejectedContentStage != nil {
                return outcome.aiIssues.map { $0.readerExplanation ?? $0.reason }.joined(separator: "\n")
            }
            return outcome.aiIssues.map { issue in
                if let explanation = issue.readerExplanation { return explanation }
                switch issue.stage {
                case .facts: return "有书目资料未能核实。\(issue.reason)"
                case .publication: return "出版资料未能补齐。\(issue.reason)"
                case .introduction: return "AI 简介未生成。\(issue.reason)"
                }
            }.joined(separator: "\n")
        }
        switch outcome.aiStatus {
        case .retryableFailure(let reason):
            return "AI 查询中断，可稍后重试。\(reason)"
        case .fatalFailure(let reason), .error(let reason):
            return "AI 查询中断。\(reason)"
        case .validationRejected(let reason):
            return "未采用的 AI 结果：\(reason)"
        default:
            break
        }
        for report in outcome.sourceReports {
            switch report.status {
            case .retryableFailure(let reason):
                return "\(report.source.rawValue)查询中断，可稍后重试。\(reason)"
            case .fatalFailure(let reason), .error(let reason):
                return "\(report.source.rawValue)查询中断。\(reason)"
            case .validationRejected(let reason):
                return "\(report.source.rawValue)的结果未通过核验。\(reason)"
            default:
                continue
            }
        }
        return nil
    }

    var nextStep: String? {
        guard !isCancelled else { return nil }
        let recoveries = outcome.aiIssues.map(\.recovery)
        if recoveries.contains(.checkBookIdentity) {
            return "请核对书名、作者和 ISBN，再重试「智能补全」。"
        }
        if recoveries.contains(.checkConfiguration) {
            return "请检查 AI 设置中的平台、模型和 API Key，再重试。"
        }
        if recoveries.contains(.retry) {
            return "可重试「智能补全」。若仍失败，请到 AI 设置测试连接。"
        }
        if recoveries.contains(.retryContent) {
            switch rejectedContentStage {
            case .facts: return "可点「智能补全」重新查询书目资料。"
            case .publication: return "可点「智能补全」重新查询出版资料。"
            case .introduction: return nil
            case nil: return "可点「智能补全」重试未完成的步骤。"
            }
        }
        return nil
    }

    var saveNotice: String? {
        filledFields.isEmpty ? nil : "可先点「保存」保留已填资料。"
    }

    var showsConfigurationLink: Bool {
        guard !isCancelled else { return false }
        if outcome.aiIssues.contains(where: { $0.recovery == .checkConfiguration || $0.recovery == .retry }) { return true }
        if case .fatalFailure = outcome.aiStatus { return true }
        return false
    }

    private var rejectedContentStage: AIEnrichmentStage? {
        guard let stage = outcome.aiIssues.first?.stage,
              outcome.aiIssues.allSatisfy({ $0.recovery == .retryContent && $0.stage == stage }) else { return nil }
        return stage
    }

    var aiStatusDetail: String? {
        let details = outcome.aiIssues.filter { $0.readerExplanation != nil }
            .map { "\($0.stage.rawValue) · \($0.reason)" }
        if !details.isEmpty { return details.joined(separator: "\n") }
        guard outcome.aiIssues.isEmpty else { return nil }
        switch outcome.aiStatus {
        case .found, .noNewFields, .notFound, .cancelled:
            return "AI：\(outcome.aiStatus.displayText)"
        default:
            return nil
        }
    }

    var additionalRejections: [EnrichmentRejectionDetail] {
        outcome.rejectionDetails.filter { detail in
            detail.field != .aiIntroduction
                || !outcome.aiIssues.contains { $0.stage == .introduction && $0.reason == detail.reason }
        }
    }

    var isCancelled: Bool {
        outcome.termination == .cancelled || outcome.aiStatus == .cancelled
            || outcome.sourceReports.contains { $0.status == .cancelled }
    }

    var identityComparisonDetails: [String] {
        outcome.aiIssues.compactMap { issue in
            guard let comparison = issue.comparison else { return nil }
            return "\(issue.stage.rawValue) · \(comparison.kind.rawValue)\n当前书目：\(comparison.current)\n候选书目：\(comparison.candidate)"
        }
    }

    var savedReadingNotice: String? {
        guard let fields = weRead?.savedReadingFields, !fields.isEmpty else { return nil }
        let destination = identityDidChange ? "到原书的阅读记录" : "到书库"
        return "微信读书的\(fields.joined(separator: "、"))已保存\(destination)。"
    }
}

struct EnrichmentFactsPreview {
    struct Field: Identifiable {
        let id: EnrichmentField
        let value: String
    }

    let fields: [Field]

    init?(_ pending: EnrichmentOutcome, for form: BookDraft, pageText: String, publicationDateText: String? = nil) {
        guard let applied = form.applyingFormOutcome(pending, pageText: pageText, publicationDateText: publicationDateText) else {
            return nil
        }
        let draft = applied.draft
        let changed = applied.changedFields
        fields = EnrichmentField.allCases.compactMap { field in
            guard changed.contains(field) else { return nil }
            let value: String?
            switch field {
            case .title: value = draft.title
            case .author: value = draft.author
            case .translator: value = draft.translator
            case .publisher: value = draft.publisher
            case .publishDate: value = PublicationDateParser.format(draft.publishDate)
            case .totalPages: value = String(draft.totalPages)
            case .price: value = draft.price
            case .bookDescription: value = draft.bookDescription
            case .authorDescription: value = draft.authorDescription
            case .aiIntroduction: return nil
            }
            return value.map { Field(id: field, value: $0) }
        }
        if fields.isEmpty { return nil }
    }
}

struct EnrichmentFormSection: View {
    static let aiUsageNotice = "使用 AI 会将书名、作者等书目资料发给所选平台，并消耗 Token。评分、备注和划线不会随请求发送。"
    @AppStorage(EnrichmentPreference.storageKey) private var preference = EnrichmentPreference.combined
    @State private var aiMode: EnrichmentMode = .aiOnly
    let canStart: Bool
    let isAIAvailable: Bool
    let progress: String?
    let preview: EnrichmentFactsPreview?
    let result: EnrichmentFormResult?
    let start: (EnrichmentMode) -> Void
    let stop: () -> Void

    var body: some View {
        Section {
            if let progress {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(progress).font(.subheadline)
                    Spacer()
                    if preview == nil {
                        Button("停止补全", role: .cancel, action: stop).fixedSize()
                    }
                }
                if let preview {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("已查到 \(preview.fields.count) 项资料").font(.headline)
                        ForEach(preview.fields) { field in
                            LabeledContent(field.id.displayName, value: field.value)
                                .font(.subheadline)
                                .lineLimit(2)
                        }
                    }
                    Button("停止并填入已查资料", action: stop)
                }
            } else {
                if preference == .ai && isAIAvailable {
                    Picker("AI 补全范围", selection: $aiMode) {
                        Text("书目和简介").tag(EnrichmentMode.aiOnly)
                        Text("仅补书目").tag(EnrichmentMode.aiBibliographyOnly)
                        Text("仅生成简介").tag(EnrichmentMode.aiIntroductionOnly)
                    }
                    .pickerStyle(.menu)
                }
                Button {
                    start(preference.mode(aiScope: aiMode))
                } label: {
                    Label("智能补全", systemImage: "wand.and.stars")
                }
                .disabled(!canStart || (preference == .ai && !isAIAvailable))
                if preference != .traditional && !isAIAvailable {
                    NavigationLink("配置 AI 智能补全") { AISettingsView() }
                }
                if let result { feedback(result) }
            }
        } header: {
            Text("书目信息补全")
        } footer: {
            if !canStart {
                Text("先填写书名或 ISBN，即可查找缺失资料。")
            } else {
                Text("当前方式：\(preference.title)。可在设置的「智能服务」中更改。")
                if preference != .traditional && isAIAvailable {
                    Text(Self.aiUsageNotice)
                } else if preference == .combined {
                    Text("AI 尚不可用，本次仅使用传统搜索。")
                }
            }
        }
    }

    @ViewBuilder
    private func feedback(_ result: EnrichmentFormResult) -> some View {
        let outcome = result.outcome
        VStack(alignment: .leading, spacing: 8) {
            Text(result.headline).font(.headline)
            if !result.headlineListsFields && !result.fieldsWithSources.isEmpty {
                Text(result.fieldsWithSources.joined(separator: "、"))
            }
            if let notice = result.coverStatus?.notice {
                Text(notice)
            }
            if !result.preservedFields.isEmpty {
                Text("已保留表单中的\(result.preservedFields.joined(separator: "、"))。")
            }
            if let readingNotice = result.savedReadingNotice { Text(readingNotice) }
            if let saveIssue = result.weRead?.saveIssue { Text(saveIssue) }
            if let issue = result.issue {
                Label {
                    Text(issue)
                } icon: {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                }
            }
            if let notice = result.saveNotice { Text(notice) }
            if let nextStep = result.nextStep { Text(nextStep).foregroundStyle(.secondary) }
        }
        .font(.subheadline)
        .padding(.vertical, 4)
        if let retryMode = result.retryMode, isAIAvailable {
            Button("仅重试简介") { start(retryMode) }
                .disabled(!canStart)
        }
        if result.showsConfigurationLink && isAIAvailable {
            NavigationLink("查看 AI 配置") { AISettingsView() }
        }
        let attemptedSources = outcome.sourceReports.filter { $0.status != .notAttempted }
        let rejections = result.additionalRejections
        let comparisons = result.identityComparisonDetails
        if result.weRead != nil || result.headlineListsFields || !attemptedSources.isEmpty || result.aiStatusDetail != nil
            || !comparisons.isEmpty || !rejections.isEmpty || !result.sourceLinks.isEmpty || outcome.tokenUsage.total != nil {
            DisclosureGroup(rejections.isEmpty ? "查询详情" : "查询详情及未采用原因（\(rejections.count) 项）") {
                if result.headlineListsFields { Text(result.fieldsWithSources.joined(separator: "、")) }
                if let weRead = result.weRead { Text("微信读书：\(weRead.detail)") }
                ForEach(attemptedSources, id: \.source) { report in
                    Text("\(report.source.rawValue)：\(report.status.displayText)")
                }
                if let detail = result.aiStatusDetail { Text(detail) }
                if !result.sourceLinks.isEmpty {
                    ForEach(result.sourceLinks, id: \.self) { link in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(link.field.displayName)
                            Link(destination: link.url) { Text(verbatim: link.url.absoluteString) }
                                .accessibilityLabel("\(link.field.displayName)来源，\(link.url.absoluteString)")
                        }
                    }
                    Text(AIResearchSourceValidator.verificationDisclaimer).foregroundStyle(.secondary)
                }
                ForEach(comparisons, id: \.self) { Text($0) }
                ForEach(rejections) { rejection in
                    Text("\(rejection.fieldName)：\(rejection.reason)")
                }
                if let total = outcome.tokenUsage.total {
                    Text("本次用量：\(total) Token")
                }
            }
            .font(.footnote)
        }
    }
}
