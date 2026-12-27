import SwiftUI
import SwiftData

struct AddBookView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @Query(sort: \Bookshelf.sortOrder) private var bookshelves: [Bookshelf]

    @AppStorage(EnrichmentPreference.storageKey) private var preference = EnrichmentPreference.combined

    // ISBN 扫描
    @State private var form = AddBookISBNForm()
    @State private var isbnLookupTask: Task<Void, Never>?
    @State private var saveState = AddBookSaveState()
    @State private var scannedISBN: String?
    @State private var showingScanner = false
    var onDuplicate: (Book) -> Void = { _ in }
    /// 同 ISBN 已有其它载体版本时的温和提示（不拦截添加）
    @State private var otherEditionHint: String?

    // 智能补全
    @State private var smartFillID: UUID?
    private var isSmartFilling: Bool { smartFillID != nil }
    @State private var smartFillProgress = ""
    @State private var smartFillResult: EnrichmentFormResult?
    @State private var pendingFacts: EnrichmentOutcome?
    @State private var smartFillTask: Task<Void, Never>?
    @State private var aiAvailability = AIConfigAvailability.shared
    @State private var enrichmentCommitMarkers = EnrichmentManualCommitMarkers()

    // 封面
    @State private var showWebSearch = false

    // 类型 & 状态 & 评分
    @State private var readingStatus: ReadingStatus = .idle
    @State private var rating: Int?

    // 书架 & 标签
    @State private var selectedBookshelf: Bookshelf?
    @State private var selectedTags: Set<String> = []  // 存标签名（与 EditBookView 一致），落库时按名查找或创建

    private let lookupService = ISBNLookupService()

    var body: some View {
        NavigationStack {
            Form {
                // MARK: - ISBN 扫描区域
                Section {
                    HStack {
                        TextField("ISBN", text: $form.fields.isbn)
                            .keyboardType(.numberPad)

                        Button {
                            showingScanner = true
                        } label: {
                            Image(systemName: "barcode.viewfinder")
                                .font(.title2)
                        }
                    }

                    Button {
                        startLookup(isbn: form.fields.isbn)
                    } label: {
                        HStack {
                            if form.isLookingUp {
                                ProgressView()
                                    .controlSize(.small)
                                Text("查询中...")
                            } else {
                                Image(systemName: "magnifyingglass")
                                Text("查询书籍信息")
                            }
                        }
                    }
                    .disabled(form.fields.isbn.isEmpty || form.isLookingUp || isSmartFilling)

                    if form.isWaitingForScanAI {
                        Button("停止查询并保留已查资料") {
                            isbnLookupTask?.cancel()
                            form.invalidate()
                        }
                    }

                    if let error = form.lookupError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    // 同 ISBN 已有其它载体版本：只提示，不拦截
                    if let hint = otherEditionHint {
                        Label(hint, systemImage: "info.circle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                } header: {
                    Text("扫描 / 输入 ISBN")
                } footer: {
                    if preference != .traditional && aiAvailability.isAvailable {
                        Text("扫码后先查书目和封面，再自动用 AI 补书目和简介，会消耗所选平台的 Token。")
                    }
                }

                // MARK: - 封面
                Section("封面") {
                    VStack(spacing: 12) {
                        if let imageData = form.fields.coverImageData,
                           let uiImage = UIImage(data: imageData) {
                            HStack {
                                Spacer()
                                Image(uiImage: uiImage)
                                    .resizable()
                                    .aspectRatio(contentMode: .fit)
                                    .frame(height: 200)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                    .shadow(radius: 2)
                                Spacer()
                            }
                        }

                        // 始终提供手动搜索封面入口（ISBN 没匹配到封面时也能补）
                        Button {
                            showWebSearch = true
                        } label: {
                            Label(form.fields.coverImageData == nil ? "搜索封面" : "重新搜索封面",
                                  systemImage: "magnifyingglass")
                        }
                    }
                }

                // MARK: - 基本信息
                Section("基本信息") {
                    TextField("书名", text: $form.fields.title)
                    TextField("作者", text: $form.fields.author)
                    TextField("译者", text: $form.fields.translator)
                    TextField("出版社", text: $form.fields.publisher)
                    TextField("出版日期（YYYY-MM-DD）", text: $form.fields.publishDateText)
                        .keyboardType(.numbersAndPunctuation)
                    TextField("总页数", text: $form.fields.totalPages)
                        .keyboardType(.numberPad)
                    TextField("价格（如 ¥59.00）", text: $form.fields.price)
                }

                // MARK: - 智能补全
                EnrichmentFormSection(
                    canStart: EnrichmentEntryPolicy.canStart(title: form.fields.title, isbn: form.fields.isbn),
                    isAIAvailable: aiAvailability.isAvailable,
                    progress: isSmartFilling ? smartFillProgress : nil,
                    preview: pendingFacts.flatMap {
                        EnrichmentFactsPreview($0, for: makeEnrichmentDraft(), pageText: form.fields.totalPages,
                                               publicationDateText: form.fields.publishDateText)
                    },
                    result: smartFillResult,
                    start: { startSmartFill(mode: $0) },
                    stop: { smartFillTask?.cancel() }
                )
                .disabled(form.isWaitingForScanAI)

                // MARK: - 类型 & 状态
                Section("类型与状态") {
                    Picker("书籍类型", selection: $form.fields.bookType) {
                        ForEach(BookType.allCases, id: \.self) { type in
                            Text(type.rawValue).tag(type)
                        }
                    }
                    // 改类型后原提示可能已不适用（如从纸质书改成电子书），先清掉
                    .onChange(of: form.fields.bookType) { _, _ in otherEditionHint = nil }

                    Picker("阅读状态", selection: $readingStatus) {
                        ForEach(ReadingStatus.allCases, id: \.self) { status in
                            Text(status.rawValue).tag(status)
                        }
                    }

                    // 评分
                    HStack {
                        Text("评分")
                        Spacer()
                        ForEach(1...5, id: \.self) { star in
                            Button {
                                if rating == star {
                                    rating = nil  // 再次点击取消
                                } else {
                                    rating = star
                                }
                            } label: {
                                Image(systemName: (rating ?? 0) >= star ? "star.fill" : "star")
                                    .foregroundStyle((rating ?? 0) >= star ? .yellow : .gray.opacity(0.3))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // MARK: - 简介
                Section("简介") {
                    DisclosureGroup("书籍简介") {
                        TextEditor(text: $form.fields.bookDescription)
                            .frame(minHeight: 80)
                    }
                    DisclosureGroup("作者简介") {
                        TextEditor(text: $form.fields.authorDescription)
                            .frame(minHeight: 80)
                    }
                    DisclosureGroup("AI简介") {
                        TextEditor(text: $form.fields.bookIntroduction)
                            .frame(minHeight: 120)
                    }
                }

                // MARK: - 书架
                Section("书架") {
                    Picker("选择书架", selection: $selectedBookshelf) {
                        Text("无").tag(nil as Bookshelf?)
                        ForEach(bookshelves) { shelf in
                            Label(shelf.name, systemImage: shelf.icon)
                                .tag(shelf as Bookshelf?)
                        }
                    }
                }

                // MARK: - 标签
                Section("标签") {
                    TagSelectionEditor(selectedTags: $selectedTags)
                }
            }
            .disabled(saveState.isSaving)
            .navigationTitle("添加新书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        isbnLookupTask?.cancel()
                        form.invalidate()
                        smartFillTask?.cancel()
                        dismiss()
                    }
                    .disabled(saveState.isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saveState.isSaving ? "正在保存…" : "保存") { saveBook() }
                        .disabled(!form.canSave || isSmartFilling || saveState.isSaving)
                }
            }
            .interactiveDismissDisabled(isSmartFilling || form.isWaitingForScanAI || saveState.isSaving)
            .alert("添加图书失败", isPresented: Binding(get: { saveState.error != nil }, set: { if !$0 { saveState.error = nil } })) {
                Button("知道了") { saveState.error = nil }
            } message: {
                Text("输入内容已保留，可以再次保存。\n" + (saveState.error ?? ""))
            }
            .sheet(isPresented: $showingScanner) {
                BarcodeScannerView(isPresented: $showingScanner) { code in
                    guard !code.isEmpty else { return }
                    scannedISBN = code
                    form.fields.isbn = code
                    startLookup(isbn: code, scanned: true)
                }
            }
            .sheet(isPresented: $showWebSearch) {
                CoverWebSearchView(bookTitle: form.fields.title, bookAuthor: form.fields.author) { imageData in
                    form.selectCover(imageData)
                    smartFillResult?.coverStatus = nil
                }
            }
            .onDisappear {
                if EnrichmentTaskLifecyclePolicy.shouldCancelOnDisappear(
                    isSceneActive: scenePhase == .active
                ) {
                    smartFillTask?.cancel()
                }
            }
            .onAppear {
                aiAvailability.refresh()
            }

        }
    }

    // MARK: - ISBN Lookup

    private func startLookup(isbn: String, scanned: Bool = false) {
        isbnLookupTask?.cancel()
        form.invalidate()
        if scanned {
            smartFillTask?.cancel()
            smartFillID = nil
            smartFillTask = nil
            smartFillResult = nil
            pendingFacts = nil
        }
        isbnLookupTask = Task { await performLookup(isbn: isbn, scanned: scanned) }
    }

    private func performLookup(isbn requestedISBN: String, scanned: Bool) async {
        guard !requestedISBN.isEmpty, requestedISBN == form.fields.isbn, !Task.isCancelled else { return }

        // ISBN 去重检查：只有"同 ISBN + 同载体"才算重复。
        // 同一本书的纸质版与电子版是两本书（常见于实体书 + 微信读书电子版都收），
        // 不能让已有的电子书拦住纸质书的添加。
        let existing = ISBNDuplicateChecker.findExisting(isbn: requestedISBN, bookType: form.fields.bookType, in: modelContext)
        if let existing {
            openExisting(existing)
            return
        }

        // 存在其它载体的版本 → 放行，但温和提示一下
        let otherEditions = ISBNDuplicateChecker.findOtherEditions(isbn: requestedISBN, excluding: form.fields.bookType, in: modelContext)
        if let other = otherEditions.first {
            otherEditionHint = "你已有这本书的\(other.bookType.rawValue)版「\(other.title)」，本次将新增\(form.fields.bookType.rawValue)。"
        } else {
            otherEditionHint = nil
        }

        await form.lookup(
            isbn: requestedISBN,
            fetch: { try await lookupService.lookup(isbn: $0) },
            download: { await CoverFetchService.shared.downloadWithReferer(urlStr: $0) },
            localAuthorDescription: findLocalAuthorDescription,
            afterScan: scanned && preference != .traditional && aiAvailability.isAvailable ? {
                if aiAvailability.isAvailable {
                    startSmartFill(mode: .aiOnly, scannedCover: form.hasAutomaticCover && form.fields.coverImageData != nil)
                }
            } : nil
        )
    }

    // MARK: - Smart Fill

    private func startSmartFill(mode: EnrichmentMode, scannedCover: Bool = false) {
        guard smartFillTask == nil, !form.isWaitingForScanAI,
              EnrichmentEntryPolicy.canStart(title: form.fields.title, isbn: form.fields.isbn) else { return }
        let id = UUID()
        let generation = form.identityGeneration
        let draft = makeEnrichmentDraft()
        smartFillID = id
        smartFillProgress = "正在检查缺失资料…"
        smartFillResult = nil
        smartFillTask = Task {
            await performSmartFill(mode: mode, draft: draft, id: id, generation: generation, scannedCover: scannedCover)
        }
    }

    private func performSmartFill(mode: EnrichmentMode, draft: BookDraft, id: UUID, generation: UUID, scannedCover: Bool) async {
        func isCurrent() -> Bool { smartFillID == id && form.identityGeneration == generation }
        defer {
            if smartFillID == id {
                smartFillID = nil
                pendingFacts = nil
                smartFillTask = nil
            }
        }
        guard isCurrent(), !Task.isCancelled else { return }

        let (outcome, initialCover) = await EnrichmentBackgroundExecution().run(
            named: "智能补全"
        ) {
            async let cover = form.fetchMissingCover(mode: mode)
            let coordinator = EnrichmentCoordinator.live(
                onVerifiedFacts: { facts in
                    if isCurrent() { pendingFacts = EnrichmentOutcome(originalDraft: draft, draft: facts) }
                },
                onProgress: { progress in
                    if isCurrent() { smartFillProgress = progress }
                }
            )
            let result = await coordinator.enrich(
                draft,
                mode: mode,
                lookupLocalAuthorDescription: findLocalAuthorDescription(for:)
            )
            if isCurrent(), mode != .aiIntroductionOnly, form.fields.coverImageData == nil, !Task.isCancelled {
                smartFillProgress = "正在查询书目封面…"
            }
            return await (result, cover)
        }
        let current = makeEnrichmentDraft()
        guard smartFillID == id else { return }
        guard isCurrent(), var appliedOutcome = current.applyingFormOutcome(
            outcome, pageText: form.fields.totalPages, publicationDateText: form.fields.publishDateText
        ) else {
            smartFillResult = .identityChanged(current: current)
            return
        }
        if Task.isCancelled { appliedOutcome.termination = .cancelled }
        form.applyEnrichedDraft(appliedOutcome)
        enrichmentCommitMarkers.record(appliedOutcome, mode: mode)

        var coverStatus = initialCover
        // 补到作者后，原本只有书名的同名候选现在有机会核实。
        if coverStatus == .notFound, BookIdentityMatcher.normalizedISBN(draft.isbn) == nil,
           appliedOutcome.draft.identity != current.identity, !Task.isCancelled {
            smartFillProgress = "正在按补全后的书目查找封面…"
            coverStatus = await form.fetchMissingCover(mode: mode)
        }
        guard smartFillID == id else { return }
        guard isCurrent(), makeEnrichmentDraft().identity == appliedOutcome.draft.identity else {
            smartFillResult = .identityChanged(current: makeEnrichmentDraft())
            return
        }
        if Task.isCancelled { appliedOutcome.termination = .cancelled }
        var result = EnrichmentFormResult(outcome: outcome, applied: appliedOutcome, mode: mode)
        if form.fields.coverImageData == nil {
            if !Task.isCancelled, coverStatus != .found { result.coverStatus = coverStatus }
        } else if form.hasAutomaticCover, scannedCover || coverStatus == .found {
            result.coverStatus = .found
        }
        smartFillResult = result
    }

    private func makeEnrichmentDraft() -> BookDraft {
        BookDraft(
            title: form.fields.title,
            author: form.fields.author,
            translator: form.fields.translator,
            isbn: form.fields.isbn,
            publisher: form.fields.publisher,
            publishDate: PublicationDateParser.parse(form.fields.publishDateText),
            totalPages: Int(form.fields.totalPages) ?? 0,
            price: form.fields.price,
            bookDescription: form.fields.bookDescription,
            authorDescription: form.fields.authorDescription,
            aiIntroduction: form.fields.bookIntroduction,
            rating: rating
        )
    }

    // MARK: - Local Author Description

    private func findLocalAuthorDescription(for authorName: String) -> String? {
        guard !authorName.isEmpty else { return nil }
        let name = authorName
        var descriptor = FetchDescriptor<Book>(
            predicate: #Predicate { $0.author == name && $0.authorDescription != nil }
        )
        guard let matches = try? modelContext.fetch(descriptor) else { return nil }
        return matches
            .compactMap { $0.authorDescription }
            .filter { !$0.isEmpty }
            .max(by: { $0.count < $1.count })
    }

    // MARK: - Save

    private func openExisting(_ book: Book) {
        smartFillTask?.cancel()
        smartFillID = nil
        onDuplicate(book)
        dismiss()
    }

    private func saveBook() {
        if let existing = ISBNDuplicateChecker.findExisting(
            isbn: form.fields.isbn, bookType: form.fields.bookType, in: modelContext
        ) {
            openExisting(existing)
            return
        }
        isbnLookupTask?.cancel()
        form.invalidate()
        // 在主线程收集值类型字段 + 关系标识（关系对象属于主 context，不能跨 context 传递）。
        // 全部写入放后台 context：主 context 被列表 @Query 注册了全部书，直接在主 context
        // insert/save 会 bridge 所有已注册对象造成卡顿（§4.2）。
        let container = modelContext.container
        let titleVal = form.fields.title.trimmingCharacters(in: .whitespaces)
        let authorVal = form.fields.author.trimmingCharacters(in: .whitespaces)
        let translatorVal = form.fields.translator.trimmingCharacters(in: .whitespacesAndNewlines)
        let isbnVal = form.fields.isbn.isEmpty ? nil : form.fields.isbn
        let publisherVal = form.fields.publisher.isEmpty ? nil : form.fields.publisher
        let publishDateVal = PublicationDateParser.parse(form.fields.publishDateText)
        let totalPagesVal = Int(form.fields.totalPages) ?? 0
        let priceVal = form.fields.price.isEmpty ? nil : form.fields.price
        let doubanURLVal = form.fields.doubanURL
        let bookTypeVal = form.fields.bookType
        let bookDescVal = form.fields.bookDescription.isEmpty ? nil : form.fields.bookDescription
        let authorDescVal = form.fields.authorDescription.isEmpty ? nil : form.fields.authorDescription
        let bookIntroductionVal = form.fields.bookIntroduction.isEmpty ? nil : form.fields.bookIntroduction
        let coverURLVal = form.fields.coverImageURL
        let rawCover = form.fields.coverImageData
        let statusVal = readingStatus
        let ratingVal = rating
        let shelfID = selectedBookshelf?.persistentModelID
        let tagNames = Array(selectedTags)
        let source: AddSource = BookIdentityMatcher.isbnMatches(scannedISBN, isbnVal) ? .scanned : .manual
        let completedAt = Date()
        let markers = enrichmentCommitMarkers.forDraft(makeEnrichmentDraft())
        let lastEnrichmentDateVal = markers.shouldRecordMetadataCompletion
            ? completedAt
            : nil
        let lastAIEnrichmentDateVal = markers.shouldRecordAICompletion
            ? completedAt
            : nil

        saveState.start(onSaved: { dismiss() }) {
            try await Task.detached(priority: .userInitiated) {
                let bg = ModelContext(container)
                bg.autosaveEnabled = false

                let book = Book(
                    title: titleVal,
                    author: authorVal,
                    translator: translatorVal.isEmpty ? nil : translatorVal,
                    isbn: isbnVal,
                    publisher: publisherVal,
                    publishDate: publishDateVal,
                    totalPages: totalPagesVal,
                    price: priceVal,
                    doubanURL: doubanURLVal,
                    bookType: bookTypeVal,
                    bookDescription: bookDescVal,
                    authorDescription: authorDescVal,
                    coverImageURL: coverURLVal
                )
                book.coverImageData = rawCover.map { CoverImageProcessor.thumbnailData(from: $0) }  // 大图先压缩略图（后台线程）
                book.status = statusVal
                book.statusChangedDate = Date()
                book.rating = ratingVal
                book.bookIntroduction = bookIntroductionVal
                book.addSource = source
                book.lastEnrichmentDate = lastEnrichmentDateVal
                book.lastAIEnrichmentDate = lastAIEnrichmentDateVal

                // 书架：来自主 context @Query，按 ID 在后台 context 重新取
                if let shelfID, let shelf = bg.model(for: shelfID) as? Bookshelf {
                    book.bookshelf = shelf
                }
                // 标签：按名字在后台 context 查找或创建（与 BatchTagView.applyTags 一致）
                if !tagNames.isEmpty {
                    let existing = try bg.fetch(FetchDescriptor<Tag>())
                    var tagMap = Dictionary(existing.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
                    var bookTags: [Tag] = []
                    for name in tagNames {
                        if let tag = tagMap[name] {
                            bookTags.append(tag)
                        } else {
                            let tag = Tag(name: name)
                            bg.insert(tag)
                            tagMap[name] = tag
                            bookTags.append(tag)
                        }
                    }
                    book.tags = bookTags
                }

                bg.insert(book)
                bg.insert(ImportRecord(source: source.rawValue, totalCount: 1, successCount: 1))
                try bg.save()
            }.value
        }
    }

}

@MainActor @Observable
final class AddBookSaveState {
    private(set) var isSaving = false
    var error: String?

    @discardableResult
    func start(onSaved: @escaping @MainActor () -> Void, write: @escaping @MainActor () async throws -> Void) -> Task<Void, Never>? {
        guard !isSaving else { return nil }
        isSaving = true
        error = nil
        return Task {
            defer { isSaving = false }
            do {
                try await write()
                onSaved()
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

// MARK: - Tag Chip View

struct TagChip: View {
    let name: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(name)
                .font(.caption)
                .fontWeight(.medium)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(isSelected ? Color.blue : Color(.systemGray5))
                .foregroundStyle(isSelected ? .white : .primary)
                .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Flow Layout

struct FlowLayout: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let result = arrangeSubviews(proposal: proposal, subviews: subviews)
        return result.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let result = arrangeSubviews(proposal: proposal, subviews: subviews)
        for (index, position) in result.positions.enumerated() {
            subviews[index].place(
                at: CGPoint(x: bounds.minX + position.x, y: bounds.minY + position.y),
                proposal: ProposedViewSize(result.sizes[index])
            )
        }
    }

    private func arrangeSubviews(proposal: ProposedViewSize, subviews: Subviews) -> ArrangementResult {
        let maxWidth = proposal.width ?? .infinity
        var positions: [CGPoint] = []
        var sizes: [CGSize] = []
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            sizes.append(size)

            if currentX + size.width > maxWidth, currentX > 0 {
                currentX = 0
                currentY += lineHeight + spacing
                lineHeight = 0
            }

            positions.append(CGPoint(x: currentX, y: currentY))
            lineHeight = max(lineHeight, size.height)
            currentX += size.width + spacing
        }

        let totalHeight = currentY + lineHeight
        return ArrangementResult(
            size: CGSize(width: maxWidth, height: totalHeight),
            positions: positions,
            sizes: sizes
        )
    }

    struct ArrangementResult {
        var size: CGSize
        var positions: [CGPoint]
        var sizes: [CGSize]
    }
}

#Preview {
    AddBookView()
        .modelContainer(for: [Book.self, Bookshelf.self, Tag.self, ReadingRecord.self], inMemory: true)
}
