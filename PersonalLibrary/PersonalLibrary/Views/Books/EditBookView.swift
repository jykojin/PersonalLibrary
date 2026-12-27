import SwiftUI
import SwiftData
import PhotosUI
import WebKit

/// 编辑书籍信息 — 支持编辑所有字段，封面可从相册/相机/网络搜索获取
struct EditBookView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var book: Book
    @Query(sort: \Bookshelf.sortOrder) private var bookshelves: [Bookshelf]

    // 基本信息
    @State private var title: String = ""
    @State private var author: String = ""
    @State private var translator: String = ""
    @State private var publisher: String = ""
    @State private var isbn: String = ""
    @State private var price: String = ""
    @State private var totalPages: String = ""
    @State private var publishDate: Date?
    @State private var showDatePicker = false
    @State private var doubanURL: String = ""

    // 类型与状态
    @State private var bookType: BookType = .paper
    @State private var status: ReadingStatus = .idle
    @State private var rating: Int = 0

    // 描述
    @State private var bookIntroduction: String = ""
    @State private var bookDescription: String = ""
    @State private var authorDescription: String = ""
    @State private var notes: String = ""

    // 书架与标签
    @State private var selectedShelf: Bookshelf?
    @State private var selectedTags: Set<String> = []

    // 封面
    @State private var coverData: Data?
    @State private var coverWasEdited = false
    @State private var automaticCoverSource: EditBookCoverPreview?
    @State private var coverRevision = 0
    @State private var coverLookup: (identity: BookDraft.Identity, revision: Int, task: Task<EnrichmentCoverStatus?, Never>)?
    @State private var photoTask: Task<Void, Never>?
    @State private var saveTask: Task<Void, Never>?
    @State private var showCamera = false
    @State private var showWebSearch = false
    @State private var selectedPhotoItem: PhotosPickerItem?
    /// 选定/搜到的原图，进裁剪编辑器；裁剪确定后才落地为封面
    @State private var cropTarget: CropTarget?

    // 智能补全
    @State private var isAutoFilling = false
    @State private var autoFillMessage: String = ""
    @State private var fillResult: EnrichmentFormResult?
    @State private var pendingFacts: EnrichmentOutcome?
    @State private var autoFillTask: Task<Void, Never>?
    @State private var aiAvailability = AIConfigAvailability.shared
    @State private var enrichmentCommitMarkers = EnrichmentManualCommitMarkers()
    @State private var originalValues: EditBookValues?
    @State private var saveError: String?

    var body: some View {
        NavigationStack {
            Form {
                smartFillSection
                coverSection
                basicInfoSection
                typeAndStatusSection
                descriptionSection
                shelfAndTagsSection
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("编辑图书")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        stopSmartFill()
                        saveTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { saveTask = Task { await saveChanges() } }
                        .disabled(
                            title.trimmingCharacters(in: .whitespaces).isEmpty
                            || isAutoFilling || saveTask != nil
                        )
                }
            }
            .interactiveDismissDisabled(isAutoFilling || saveTask != nil)
            .alert("未能保存修改", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
                Button("知道了") { saveError = nil }
            } message: { Text(saveError ?? "") }
            .onBookCoverChange(book) { if !coverWasEdited { coverRevision += 1 } }
            .task(id: coverRevision) {
                let identity = originalValues == nil ? BookDraft(book: book).identity : makeEnrichmentDraft().identity
                _ = await loadCover(for: identity)
            }
            .onChange(of: makeEnrichmentDraft().identity) { _, identity in
                if let preview = automaticCoverSource, preview.identity != identity {
                    automaticCoverSource = nil
                    coverData = nil
                }
                if let lookup = coverLookup, lookup.identity != identity { lookup.task.cancel() }
            }
            .onDisappear {
                photoTask?.cancel()
                saveTask?.cancel()
                if EnrichmentTaskLifecyclePolicy.shouldCancelOnDisappear(
                    isSceneActive: scenePhase == .active
                ) {
                    stopSmartFill()
                }
            }
            .onAppear {
                if originalValues == nil { loadBookData() }
                aiAvailability.refresh()
            }
            .sheet(isPresented: $showWebSearch) {
                CoverWebSearchView(bookTitle: title, bookAuthor: author) { imageData in
                    selectCover(imageData)
                }
            }
            .fullScreenCover(item: $cropTarget) { target in
                CoverCropView(image: target.image) { cropped in
                    applyCroppedCover(cropped)
                }
            }
            .sheet(isPresented: $showDatePicker) {
                EditBookDatePicker(title: "出版日期", date: $publishDate)
            }
        }
    }

    // MARK: - 封面

    private var coverSection: some View {
        Section("封面") {
            HStack {
                Spacer()
                VStack(spacing: 12) {
                    if let data = coverData, let uiImage = UIImage(data: data) {
                        Image(uiImage: uiImage)
                            .resizable()
                            .scaledToFit()
                            .frame(height: 160)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .shadow(radius: 3)
                    } else {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Color(.systemGray5))
                            .frame(width: 110, height: 160)
                            .overlay {
                                Image(systemName: "book.closed")
                                    .font(.largeTitle)
                                    .foregroundStyle(.secondary)
                            }
                    }

                    HStack(spacing: 16) {
                        // 相册
                        PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                            Label("相册", systemImage: "photo")
                                .font(.caption)
                        }
                        .onChange(of: selectedPhotoItem) { _, newItem in
                            photoTask?.cancel()
                            photoTask = Task {
                                guard let data = try? await newItem?.loadTransferable(type: Data.self),
                                      !Task.isCancelled, selectedPhotoItem == newItem else { return }
                                presentCrop(data)
                            }
                        }

                        // 相机
                        Button {
                            photoTask?.cancel()
                            showCamera = true
                        } label: {
                            Label("拍照", systemImage: "camera")
                                .font(.caption)
                        }

                        // 网络搜索
                        Button {
                            photoTask?.cancel()
                            showWebSearch = true
                        } label: {
                            Label("搜索", systemImage: "magnifyingglass")
                                .font(.caption)
                        }

                        // 清除
                        if coverData != nil {
                            Button(role: .destructive) {
                                selectCover(nil)
                            } label: {
                                Label("清除", systemImage: "xmark")
                                    .font(.caption)
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Spacer()
            }
            .padding(.vertical, 8)
            .fullScreenCover(isPresented: $showCamera) {
                CameraCaptureView { imageData in
                    presentCrop(imageData)
                }
            }
        }
    }

    // MARK: - 基本信息

    private var basicInfoSection: some View {
        Section("基本信息") {
            EditLabeledField(label: "书名", text: $title, required: true)
            EditLabeledField(label: "作者", text: $author)
            EditLabeledField(label: "译者", text: $translator)
            EditLabeledField(label: "出版社", text: $publisher)
            EditLabeledField(label: "ISBN", text: $isbn)
            EditLabeledField(label: "定价", text: $price)
            EditLabeledField(label: "总页数", text: $totalPages)
                .keyboardType(.numberPad)

            // 出版日期
            HStack {
                Text("出版日期")
                    .foregroundStyle(.secondary)
                    .frame(width: 70, alignment: .leading)
                Spacer()
                if let date = publishDate {
                    Text(date, format: .dateTime.year().month())
                        .foregroundStyle(.primary)
                    Button {
                        publishDate = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                    }
                } else {
                    Button("选择") {
                        showDatePicker = true
                    }
                    .foregroundStyle(.orange)
                }
            }
        }
    }

    // MARK: - 类型与状态

    private var typeAndStatusSection: some View {
        Section("类型与状态") {
            Picker("书籍类型", selection: $bookType) {
                ForEach(BookType.allCases, id: \.self) { type in
                    Text(type.rawValue).tag(type)
                }
            }

            Picker("阅读状态", selection: $status) {
                ForEach(ReadingStatus.allCases, id: \.self) { s in
                    Text(s.rawValue).tag(s)
                }
            }

            // 开始阅读时间
            if let startDate = book.startedReadingDate {
                HStack {
                    Text("开始阅读")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(startDate, format: .dateTime.year().month().day())
                        .foregroundStyle(.primary)
                }
            }

            // 读完时间
            if let finishDate = book.finishedDate {
                HStack {
                    Text("读完时间")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(finishDate, format: .dateTime.year().month().day())
                        .foregroundStyle(.primary)
                }
            }

            // 微信读书阅读时长
            if book.wereadReadingHours > 0 {
                HStack {
                    Text("阅读时长")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(String(format: "%.1f 小时", book.wereadReadingHours))
                        .foregroundStyle(.primary)
                }
            }

            // 评分
            HStack {
                Text("评分")
                Spacer()
                HStack(spacing: 4) {
                    ForEach(1...5, id: \.self) { star in
                        Image(systemName: star <= rating ? "star.fill" : "star")
                            .font(.title3)
                            .foregroundStyle(star <= rating ? .yellow : .gray.opacity(0.3))
                            .onTapGesture {
                                if rating == star {
                                    rating = 0  // 再次点击清除
                                } else {
                                    rating = star
                                }
                            }
                    }
                }
            }
        }
    }

    // MARK: - 描述

    private var descriptionSection: some View {
        Section("描述") {
            VStack(alignment: .leading, spacing: 4) {
                Text("AI简介")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $bookIntroduction)
                    .frame(minHeight: 100)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("书籍简介")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $bookDescription)
                    .frame(minHeight: 80)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("作者简介")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $authorDescription)
                    .frame(minHeight: 60)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("备注")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: $notes)
                    .frame(minHeight: 60)
            }
        }
    }

    // MARK: - 书架与标签

    private var shelfAndTagsSection: some View {
        Section("书架与标签") {
            // 书架
            Picker("书架", selection: $selectedShelf) {
                Text("无").tag(nil as Bookshelf?)
                ForEach(bookshelves) { shelf in
                    Text(shelf.name).tag(shelf as Bookshelf?)
                }
            }

            // 标签
            TagSelectionEditor(selectedTags: $selectedTags)
        }
    }

    // MARK: - 封面裁剪

    /// 任意来源拿到原图字节后，先进裁剪编辑器。
    /// 用限尺寸解码（≤maxCropPixel）防 pixel-bomb OOM；解码失败则直接压缩原图兜底（不丢数据）。
    private func presentCrop(_ data: Data?) {
        guard let data, let image = CoverCropGeometry.decodeForCropping(data) else {
            if let data { selectCover(CoverImageProcessor.thumbnailData(from: data)) }
            return
        }
        cropTarget = CropTarget(image: image)
    }

    /// 裁剪确定后，统一压成缩略图（§4.1）再落地为封面
    private func applyCroppedCover(_ image: UIImage) {
        guard let jpeg = image.jpegData(compressionQuality: 0.9) else { return }
        selectCover(CoverImageProcessor.thumbnailData(from: jpeg))
    }

    // MARK: - 数据加载与保存

    private func loadBookData() {
        title = book.title
        author = book.author
        translator = book.translator ?? ""
        publisher = book.publisher ?? ""
        isbn = book.isbn ?? ""
        price = book.price ?? ""
        totalPages = book.totalPages > 0 ? String(book.totalPages) : ""
        publishDate = book.publishDate
        doubanURL = book.doubanURL ?? ""
        bookType = book.bookType
        status = book.status
        rating = book.rating ?? 0
        bookIntroduction = book.bookIntroduction ?? ""
        bookDescription = book.bookDescription ?? ""
        authorDescription = book.authorDescription ?? ""
        notes = book.notes ?? ""
        selectedShelf = book.bookshelf
        selectedTags = Set((book.tags ?? []).map(\.name))
        originalValues = editValues
    }

    private func selectCover(_ data: Data?) {
        photoTask?.cancel()
        coverLookup?.task.cancel()
        coverWasEdited = true
        automaticCoverSource = nil
        fillResult?.coverStatus = nil
        coverRevision += 1
        coverData = data
    }

    private func loadCover(for identity: BookDraft.Identity) async -> EnrichmentCoverStatus? {
        guard !Task.isCancelled, !coverWasEdited else { return nil }
        if let lookup = coverLookup, lookup.identity == identity, lookup.revision == coverRevision,
           !lookup.task.isCancelled { return await lookup.task.value }
        coverLookup?.task.cancel()
        let task = Task { await resolveCover(for: identity) }
        coverLookup = (identity, coverRevision, task)
        let result = await task.value
        if coverLookup?.task == task { coverLookup = nil }
        return result
    }

    private func resolveCover(for identity: BookDraft.Identity) async -> EnrichmentCoverStatus? {
        let snapshot = await BookCoverSnapshot.read(for: book)
        guard !Task.isCancelled, !coverWasEdited, makeEnrichmentDraft().identity == identity else { return nil }
        if let snapshot, !snapshot.isArchived, automaticCoverSource == EditBookCoverPreview(source: snapshot, identity: identity),
           coverData != nil { return .found }
        automaticCoverSource = nil
        coverData = nil
        guard let snapshot else { return nil }
        let preview = EditBookCoverPreview(source: snapshot, identity: identity)
        let resolved = await preview.resolve(for: book, allowDownload: originalValues?.draft.identity == snapshot.identity)
        guard !Task.isCancelled, !coverWasEdited, makeEnrichmentDraft().identity == identity else { return nil }
        switch resolved {
        case .stored(let data):
            coverData = data
            fillResult?.coverStatus = nil
            return nil
        case .fetched(let data):
            automaticCoverSource = preview
            coverData = data
            if fillResult?.coverStatus?.notice != nil { fillResult?.coverStatus = .found }
            return .found
        case .notFound: return .notFound
        case .unavailable(let issue): return .unavailable(issue)
        case nil: return nil
        }
    }

    // MARK: - 智能补全

    private var smartFillSection: some View {
        EnrichmentFormSection(
            canStart: EnrichmentEntryPolicy.canStart(title: title, isbn: isbn),
            isAIAvailable: aiAvailability.isAvailable,
            progress: isAutoFilling ? autoFillMessage : nil,
            preview: pendingFacts.flatMap { EnrichmentFactsPreview($0, for: makeEnrichmentDraft(), pageText: totalPages) },
            result: fillResult,
            start: startSmartFill,
            stop: stopSmartFill
        )
    }

    private func stopSmartFill() {
        autoFillTask?.cancel()
        coverLookup?.task.cancel()
    }

    private func startSmartFill(mode: EnrichmentMode) {
        guard autoFillTask == nil, EnrichmentEntryPolicy.canStart(title: title, isbn: isbn) else { return }
        autoFillTask = Task { await performSmartFill(mode: mode) }
    }

    private func performSmartFill(mode: EnrichmentMode) async {
        isAutoFilling = true
        autoFillMessage = "正在检查缺失资料…"
        fillResult = nil
        defer {
            isAutoFilling = false
            pendingFacts = nil
            autoFillTask = nil
        }

        let original = makeEnrichmentDraft()
        let originalBookType = bookType
        async let initialCover = mode == .aiIntroductionOnly ? nil : loadCover(for: original.identity)
        var weReadReport: WeReadFormReport?
        if mode == .full, original.hasSameBookIdentity(as: BookDraft(book: book)),
           let wereadId = book.wereadBookId, !wereadId.isEmpty {
            weReadReport = await fillFromWeRead(bookId: wereadId, original: original)
        }

        let beforeLookup = makeEnrichmentDraft()
        guard original.hasSameBookIdentity(as: beforeLookup) else {
            fillResult = .identityChanged(current: beforeLookup, weRead: weReadReport)
            return
        }
        let draft = beforeLookup.includingWeReadFormMetadata(weReadReport?.metadata, requestedFor: original)
        let outcome = await EnrichmentBackgroundExecution().run(
            named: mode == .full ? "智能补全缺失信息" : "AI智能补全"
        ) {
            let coordinator = EnrichmentCoordinator.live(
                onVerifiedFacts: { pendingFacts = EnrichmentOutcome(originalDraft: beforeLookup, draft: $0) },
                onProgress: { autoFillMessage = $0 }
            )
            return await coordinator.enrich(
                draft,
                mode: mode,
                lookupLocalAuthorDescription: findLocalAuthorDescription(for:)
            )
        }
        if mode != .aiIntroductionOnly, coverLookup != nil {
            autoFillMessage = "正在从书目来源查找封面…"
        }
        var coverStatus = await initialCover
        let current = makeEnrichmentDraft()
        let withWeRead = current.includingWeReadFormMetadata(weReadReport?.metadata, requestedFor: original)
        guard original.hasSameBookIdentity(as: current),
              var appliedOutcome = withWeRead.applyingFormOutcome(outcome, pageText: totalPages) else {
            fillResult = .identityChanged(current: current, weRead: weReadReport)
            return
        }
        let weReadChanges = EnrichmentOutcome(originalDraft: current, draft: withWeRead).changedFields
        weReadReport?.filledFields = EnrichmentField.allCases.filter(weReadChanges.contains).map(\.displayName)
        if let newISBN = withWeRead.isbn, newISBN != isbn {
            isbn = newISBN
            weReadReport?.filledFields.append("ISBN")
        }
        if weReadReport?.metadata?.bookType == .audiobook, bookType == originalBookType, bookType != .audiobook {
            bookType = .audiobook
            weReadReport?.filledFields.append("书籍类型")
        }
        let enrichedIdentity = appliedOutcome.draft.identity
        let priorISBN = BookIdentityMatcher.normalizedISBN(current.isbn)
        let sameEdition = priorISBN != nil && priorISBN == BookIdentityMatcher.normalizedISBN(enrichedIdentity.isbn)
        let recheckCover = coverStatus != nil && current.identity != enrichedIdentity
            && (coverStatus == .notFound || !sameEdition)
        if automaticCoverSource?.identity == current.identity {
            if recheckCover {
                automaticCoverSource = nil
                coverData = nil
            } else {
                automaticCoverSource?.identity = enrichedIdentity
            }
        }
        applyEnrichedDraft(EnrichmentOutcome(originalDraft: current, draft: appliedOutcome.draft))
        if recheckCover, !Task.isCancelled {
            autoFillMessage = "正在按补全后的书目查找封面…"
            coverStatus = await loadCover(for: enrichedIdentity)
        }
        if Task.isCancelled { appliedOutcome.termination = .cancelled }
        enrichmentCommitMarkers.record(appliedOutcome, mode: mode, original: original)
        var result = EnrichmentFormResult(outcome: outcome, applied: appliedOutcome, weRead: weReadReport, mode: mode)
        if !Task.isCancelled, !coverWasEdited, makeEnrichmentDraft().identity == appliedOutcome.draft.identity {
            if coverData == nil {
                result.coverStatus = coverStatus == .found ? nil : coverStatus
            } else if automaticCoverSource != nil, coverStatus != nil {
                result.coverStatus = .found
            }
        }
        fillResult = result
    }

    private func makeEnrichmentDraft() -> BookDraft {
        BookDraft(
            title: title,
            author: author,
            translator: translator,
            isbn: isbn,
            publisher: publisher,
            publishDate: publishDate,
            totalPages: Int(totalPages) ?? 0,
            price: price,
            bookDescription: bookDescription,
            authorDescription: authorDescription,
            aiIntroduction: bookIntroduction,
            rating: rating > 0 ? rating : nil,
            notes: notes
        )
    }

    private func applyEnrichedDraft(_ outcome: EnrichmentOutcome) {
        let draft = outcome.draft
        for field in outcome.changedFields {
            switch field {
            case .title: title = draft.title
            case .author: author = draft.author
            case .translator: translator = draft.translator ?? ""
            case .publisher: publisher = draft.publisher ?? ""
            case .publishDate: publishDate = draft.publishDate
            case .totalPages: totalPages = String(draft.totalPages)
            case .price: price = draft.price ?? ""
            case .bookDescription: bookDescription = draft.bookDescription ?? ""
            case .authorDescription: authorDescription = draft.authorDescription ?? ""
            case .aiIntroduction: bookIntroduction = draft.aiIntroduction ?? ""
            }
        }
    }

    /// 从微信读书 API 补全书籍信息 + 阅读时长（使用统一 enrichBook 方法）
    private func fillFromWeRead(bookId: String, original: BookDraft) async -> WeReadFormReport {
        var report = WeReadFormReport()
        var changedReadingFields: [String] = []
        func saveReadingChanges() {
            do {
                try modelContext.save()
                report.savedReadingFields = changedReadingFields
                report.saveIssue = nil
            } catch {
                report.saveIssue = "微信读书的同步信息保存失败。\(error.localizedDescription)"
            }
        }
        let mode = WeReadConnectionMode.current
        AppLogger.warning("fillFromWeRead START: bookId=\(bookId), mode=\(mode.rawValue)", category: "EditBook")

        let service: any WeReadDataSource = mode == .skill
            ? WeReadSkillProvider()
            : WeReadService()
        let connection = service.authorizationGeneration
        func canRead() -> Bool {
            WeReadConnectionMode.current == mode && service.permitsReadingData(for: book, remoteID: bookId, connection: connection)
        }
        let connected = await service.isConnected()
        AppLogger.warning("fillFromWeRead: connected=\(connected)", category: "EditBook")
        guard connected else {
            AppLogger.warning("fillFromWeRead: NOT connected, returning", category: "EditBook")
            return report
        }

        guard original.hasSameBookIdentity(as: makeEnrichmentDraft()) else { return report }
        guard canRead() else {
            report.detail = "此藏书与当前微信读书连接不匹配，已跳过阅读记录。"
            return report
        }
        autoFillMessage = "正在从微信读书补全..."

        // Step 1: enrichBook
        AppLogger.warning("fillFromWeRead: calling enrichBook...", category: "EditBook")
        do {
            let result = try await service.enrichBook(bookId: bookId)
            guard canRead(), original.hasSameBookIdentity(as: makeEnrichmentDraft()) else { return report }
            report.detail = result.isComplete
                ? "已查询书目与阅读记录"
                : "部分微信读书资料查询失败，已保留取得的资料，可再次补全。"
            AppLogger.warning("fillFromWeRead: enrichBook OK, isUserImported=\(String(describing: result.isUserImported)), publisher=\(result.publisher ?? "nil"), isbn=\(result.isbn ?? "nil")", category: "EditBook")

            // 查询期间仅暂存书目候选，等后续来源返回并核对表单身份后一起填入。
            report.metadata = result
            // 用户导入标识：enrichBook 从 /book/info 获取
            if let imported = result.isUserImported, imported {
                book.isWereadUserImported = true
                AppLogger.warning("fillFromWeRead: set isWereadUserImported=true from enrichBook", category: "EditBook")
            }
            // 阅读时长（有不同就更新，防止0值覆盖）
            if abs(result.readingHours - book.wereadReadingHours) > 0.001 && result.readingHours > 0 {
                book.wereadReadingHours = result.readingHours
                changedReadingFields.append("阅读时长")
            }
            // 阅读进度（有不同就更新，防止0值覆盖）
            if result.progress != book.wereadProgress && result.progress > 0 {
                book.wereadProgress = result.progress
                changedReadingFields.append("阅读进度")
            }
            // 开始阅读时间（真实值覆盖，估算值填空或更新已有估算）
            if let st = result.startedReadingTime {
                let previousDate = book.startedReadingDate
                let wasEstimated = book.isStartedReadingDateEstimated
                if !result.isStartedReadingTimeEstimated {
                    book.startedReadingDate = st
                    book.isStartedReadingDateEstimated = false
                } else if book.startedReadingDate == nil || book.isStartedReadingDateEstimated {
                    book.startedReadingDate = st
                    book.isStartedReadingDateEstimated = true
                }
                if previousDate != book.startedReadingDate || wasEstimated != book.isStartedReadingDateEstimated {
                    changedReadingFields.append("开始阅读时间")
                }
            }
            // 完成时间（有不同就覆盖）
            if let ft = result.finishedTime, book.finishedDate != ft {
                book.finishedDate = ft
                changedReadingFields.append("读完时间")
            }
            if result.isComplete { book.wereadEnrichedDate = Date() }
            saveReadingChanges()
        } catch is CancellationError {
            report.detail = "已停止查询"
            AppLogger.warning("fillFromWeRead: enrichBook CANCELLED (CancellationError)", category: "EditBook")
            return report
        } catch {
            report.detail = "查询失败。\(error.localizedDescription)"
            AppLogger.warning("fillFromWeRead: enrichBook FAILED: \(error)", category: "EditBook")
        }

        guard canRead(), original.hasSameBookIdentity(as: makeEnrichmentDraft()) else { return report }

        // Step 2: 如果 enrichBook 没能确定用户导入状态，用 bookId 前缀判断
        // CB_ 前缀是微信读书用户导入书籍的固定标识
        if !book.isWereadUserImported && bookId.hasPrefix("CB_") {
            book.isWereadUserImported = true
            saveReadingChanges()
            AppLogger.warning("fillFromWeRead: set isWereadUserImported=true from CB_ prefix", category: "EditBook")
        }

        // Step 3: 仍未确定时，从书架列表查找（兜底）
        if !book.isWereadUserImported {
            autoFillMessage = "正在确认书籍来源..."
            AppLogger.warning("fillFromWeRead: calling fetchAllBooks for type check...", category: "EditBook")
            do {
                let allBooks = try await service.fetchAllBooks()
                guard canRead(), original.hasSameBookIdentity(as: makeEnrichmentDraft()) else { return report }
                AppLogger.warning("fillFromWeRead: fetchAllBooks returned \(allBooks.count) items", category: "EditBook")
                if let item = allBooks.first(where: { $0.id == bookId }) {
                    AppLogger.warning("fillFromWeRead: found book in shelf, isUserImported=\(item.isUserImported)", category: "EditBook")
                    if item.isUserImported {
                        book.isWereadUserImported = true
                        saveReadingChanges()
                    }
                } else {
                    report.detail += "。书架中未查到该书"
                    AppLogger.warning("fillFromWeRead: book NOT found in shelf by id=\(bookId)", category: "EditBook")
                }
            } catch is CancellationError {
                report.detail += "。书架查询已停止"
                AppLogger.warning("fillFromWeRead: fetchAllBooks CANCELLED", category: "EditBook")
            } catch {
                report.detail += "。书架查询失败。\(error.localizedDescription)"
                AppLogger.warning("fillFromWeRead: fetchAllBooks FAILED: \(error)", category: "EditBook")
            }
        }
        AppLogger.warning("fillFromWeRead END, isWereadUserImported=\(book.isWereadUserImported)", category: "EditBook")
        return report
    }

    /// 从本地数据库查找同名作者的最详细简介
    private func findLocalAuthorDescription(for authorName: String) -> String? {
        let descriptor = FetchDescriptor<Book>()
        guard let allBooks = try? modelContext.fetch(descriptor) else { return nil }

        let bestDesc = allBooks
            .filter { $0.author == authorName && $0.persistentModelID != book.persistentModelID }
            .compactMap { $0.authorDescription }
            .filter { !$0.isEmpty }
            .max(by: { $0.count < $1.count })

        return bestDesc
    }

    static func applyCoverChanges(to book: Book, data: Data?, edited: Bool,
                                  preview: EditBookCoverPreview?, fresh: BookCoverSnapshot?) {
        if edited {
            let selected = data.map { CoverImageProcessor.thumbnailData(from: $0) }
            if book.coverImageData != selected { book.coverImageData = selected }
            return
        }
        // 普通的书目信息保存无需修改封面字段，其他 context 仍可独立更新它。
        guard !book.isArchived, let preview, preview.source == fresh, preview.storedCover == nil,
              preview.identity == BookDraft(book: book).identity, preview.source.doubanURL == book.doubanURL,
              preview.source.coverImageURL == book.coverImageURL, let data, data != book.coverImageData else { return }
        book.coverImageData = data
    }

    private var editValues: EditBookValues {
        var draft = makeEnrichmentDraft()
        draft.translator = translator.isEmpty ? nil : translator
        draft.publisher = publisher.isEmpty ? nil : publisher
        draft.isbn = isbn.isEmpty ? nil : isbn
        draft.price = price.isEmpty ? nil : price
        draft.bookDescription = bookDescription.isEmpty ? nil : bookDescription
        draft.authorDescription = authorDescription.isEmpty ? nil : authorDescription
        draft.aiIntroduction = bookIntroduction.isEmpty ? nil : bookIntroduction
        draft.notes = notes.isEmpty ? nil : notes
        return EditBookValues(draft: draft, doubanURL: doubanURL.isEmpty ? nil : doubanURL,
                              bookType: bookType, status: status, shelfID: selectedShelf?.persistentModelID,
                              tagNames: selectedTags)
    }

    private func saveChanges() async {
        defer { saveTask = nil }
        guard let originalValues, !Task.isCancelled else { return }
        do {
            try editValues.save(changedFrom: originalValues, id: book.persistentModelID, in: modelContext,
                                markers: enrichmentCommitMarkers.forDraft(makeEnrichmentDraft()), coverData: coverData,
                                coverWasEdited: coverWasEdited, coverSource: automaticCoverSource)
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}

struct EditBookCoverPreview: Equatable {
    let source: BookCoverSnapshot
    var identity: BookDraft.Identity

    var storedCover: Data? {
        guard let data = source.data, CoverImageProcessor.isUsableStoredCover(data) else { return nil }
        return data
    }

    enum Resolution: Equatable { case stored(Data), fetched(Data), notFound, unavailable(CatalogCoverAccessIssue) }

    @MainActor
    func resolve(for book: Book, allowDownload: Bool = true, using service: CoverFetchService = .shared) async -> Resolution? {
        guard !Task.isCancelled else { return nil }
        if let storedCover { return .stored(storedCover) }
        guard allowDownload, !source.isArchived else { return nil }
        if source.data == nil, identity == source.identity, let cached = source.displayData {
            return .fetched(cached)
        }
        switch await source.lookupCover(for: book, matching: identity, using: service) {
        case .found(let data): return .fetched(data)
        case .noVerifiedCover: return .notFound
        case .unavailable(let issue): return .unavailable(issue)
        case .cancelled: return nil
        }
    }
}


/// 编辑页打开时和保存时的用户可编辑值，关系仅以标识跨 context 传递。
struct EditBookValues {
    var draft: BookDraft
    var doubanURL: String?
    var bookType: BookType
    var status: ReadingStatus
    var shelfID: PersistentIdentifier?
    var tagNames: Set<String>

    @MainActor
    func save(changedFrom original: Self, id: PersistentIdentifier, in viewContext: ModelContext,
              markers: EnrichmentManualCommitMarkers = .init(), coverData: Data? = nil,
              coverWasEdited: Bool = false, coverSource: EditBookCoverPreview? = nil) throws {
        let context = ModelContext(viewContext.container)
        context.autosaveEnabled = false
        var request = FetchDescriptor<Book>(predicate: #Predicate { $0.persistentModelID == id })
        request.fetchLimit = 1
        guard let book = try context.fetch(request).first else {
            throw BookEditError.unavailable
        }
        guard original.draft.hasSameBookIdentity(as: BookDraft(book: book)) else {
            throw BookEditError.identityChanged
        }
        let freshCover = coverSource.map { _ in BookCoverSnapshot(book) }
        let before = original.draft
        if draft.title != before.title { book.title = draft.title.trimmingCharacters(in: .whitespaces) }
        if draft.author != before.author { book.author = draft.author.trimmingCharacters(in: .whitespaces) }
        if draft.translator != before.translator { book.translator = draft.translator }
        if draft.publisher != before.publisher { book.publisher = draft.publisher }
        if draft.isbn != before.isbn { book.isbn = draft.isbn }
        if draft.price != before.price { book.price = draft.price }
        if draft.totalPages != before.totalPages { book.totalPages = draft.totalPages }
        if draft.publishDate != before.publishDate { book.publishDate = draft.publishDate }
        if draft.rating != before.rating { book.rating = draft.rating }
        if draft.aiIntroduction != before.aiIntroduction { book.bookIntroduction = draft.aiIntroduction }
        if draft.bookDescription != before.bookDescription { book.bookDescription = draft.bookDescription }
        if draft.authorDescription != before.authorDescription { book.authorDescription = draft.authorDescription }
        if draft.notes != before.notes { book.notes = draft.notes }
        if doubanURL != original.doubanURL { book.doubanURL = doubanURL }
        if bookType != original.bookType { book.bookType = bookType }
        let now = Date()
        if status != original.status && status != book.status {
            book.status = status
            book.statusChangedDate = now
            if status == .finished && book.finishedDate == nil { book.finishedDate = now }
        }
        if shelfID != original.shelfID {
            if let shelfID {
                var shelves = FetchDescriptor<Bookshelf>(predicate: #Predicate { $0.persistentModelID == shelfID })
                shelves.fetchLimit = 1
                guard let shelf = try context.fetch(shelves).first else { throw BookEditError.shelfRemoved }
                book.bookshelf = shelf
            } else {
                book.bookshelf = nil
            }
        }
        if tagNames != original.tagNames {
            let removed = original.tagNames.subtracting(tagNames)
            var tags = (book.tags ?? []).filter { !removed.contains($0.name) }
            let added = tagNames.subtracting(original.tagNames).subtracting(tags.map(\.name))
            for name in added.sorted() {
                tags.append(try BookService.findOrCreateTag(name: name, modelContext: context))
            }
            book.tags = tags
        }
        if markers.shouldRecordMetadataCompletion { book.lastEnrichmentDate = now }
        if markers.shouldRecordAICompletion { book.lastAIEnrichmentDate = now }
        EditBookView.applyCoverChanges(to: book, data: coverData, edited: coverWasEdited, preview: coverSource, fresh: freshCover)
        try context.save()
        // 详情页绑定的是原 context 中的对象；定向重取让本次修改立即可见。
        _ = try? viewContext.fetch(request)
    }
}

private enum BookEditError: LocalizedError {
    case unavailable, identityChanged, shelfRemoved

    var errorDescription: String? {
        switch self {
        case .unavailable: return "这本书已删除。请返回书库查看。"
        case .identityChanged: return "这本书的书名、作者或 ISBN 已发生更改。请重新打开图书，核对后再编辑。"
        case .shelfRemoved: return "所选书架已删除，请重新选择书架。"
        }
    }
}

// MARK: - 带标签的输入行

private struct EditLabeledField: View {
    let label: String
    @Binding var text: String
    var required: Bool = false

    var body: some View {
        HStack {
            HStack(spacing: 2) {
                Text(label)
                    .foregroundStyle(.secondary)
                if required {
                    Text("*")
                        .foregroundStyle(.red)
                        .font(.caption)
                }
            }
            .frame(width: 70, alignment: .leading)
            TextField(label, text: $text)
                .multilineTextAlignment(.trailing)
        }
    }
}

// MARK: - 日期选择器

private struct EditBookDatePicker: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    @Binding var date: Date?
    @State private var pickedDate = Date()

    var body: some View {
        NavigationStack {
            DatePicker(
                title,
                selection: $pickedDate,
                displayedComponents: .date
            )
            .datePickerStyle(.graphical)
            .padding()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("确定") {
                        date = pickedDate
                        dismiss()
                    }
                }
            }
        }
    }
}

// MARK: - 相机拍照

struct CameraCaptureView: UIViewControllerRepresentable {
    let onCapture: (Data?) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(onCapture: onCapture, dismiss: dismiss)
    }

    class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onCapture: (Data?) -> Void
        let dismiss: DismissAction

        init(onCapture: @escaping (Data?) -> Void, dismiss: DismissAction) {
            self.onCapture = onCapture
            self.dismiss = dismiss
        }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage {
                onCapture(image.jpegData(compressionQuality: 0.8))
            }
            dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            dismiss()
        }
    }
}

// MARK: - 封面网络搜索（内置浏览器 + 长按取图）

/// 封面网络搜索：内置浏览器加载 Google/百度/Bing 图片搜索真实网页，
/// 用户长按图片选"选做封面"。相比自己抓 URL，排序由搜索引擎负责、缩略图在真实会话内渲染，
/// 相关性与防盗链问题都不复存在。
struct CoverWebSearchView: View {
    @Environment(\.dismiss) private var dismiss
    let bookTitle: String
    let bookAuthor: String
    let onSelect: (Data) -> Void

    enum SearchEngine: String, CaseIterable, Identifiable {
        case google = "Google"
        case baidu = "百度"
        case bing = "Bing"
        var id: String { rawValue }
    }

    @State private var engine: SearchEngine?
    /// 长按选中、下载好的原图，进裁剪窗；取消则回到搜索结果（不关搜索页）
    @State private var cropTarget: CropTarget?

    /// 搜索关键词（书名 + 作者，避免泛词稀释相关性）
    private var query: String {
        "\(bookTitle) \(bookAuthor)".trimmingCharacters(in: .whitespaces)
    }

    var body: some View {
        NavigationStack {
            Group {
                if let engine {
                    CoverBrowser(url: CoverSearchURL.make(engine: engine, query: query)) { data in
                        // 下载到原图，限尺寸解码后进裁剪窗（不在此压缩，保留分辨率给裁剪）
                        if let image = CoverCropGeometry.decodeForCropping(data) {
                            cropTarget = CropTarget(image: image)
                        }
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .navigationTitle(bookTitle.isEmpty ? "搜索封面" : bookTitle)
                    .navigationBarTitleDisplayMode(.inline)
                } else {
                    enginePicker
                        .navigationTitle("搜索封面")
                        .navigationBarTitleDisplayMode(.inline)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                if engine != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button("换引擎") { engine = nil }
                    }
                }
            }
            // 裁剪窗在搜索页内部弹出：取消 → 回搜索结果；确定 → 压缩回传并关闭搜索页
            .fullScreenCover(item: $cropTarget) { target in
                CoverCropView(image: target.image) { cropped in
                    if let jpeg = cropped.jpegData(compressionQuality: 0.9) {
                        onSelect(CoverImageProcessor.thumbnailData(from: jpeg))
                        dismiss()
                    }
                }
            }
        }
    }

    // 引擎选择页
    private var enginePicker: some View {
        VStack(spacing: 16) {
            Image(systemName: "magnifyingglass.circle")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("选择搜索来源")
                .font(.headline)
            Text("打开网页后，长按目标封面图片，选「选做封面」")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            ForEach(SearchEngine.allCases) { e in
                Button {
                    engine = e
                } label: {
                    Text(e.rawValue)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .padding(.horizontal, 40)
            }
        }
        .padding(.top, 40)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - 封面搜索 URL 构造（独立出来便于单测）

enum CoverSearchURL {
    /// RFC3986 unreserved 字符集；其余（含 & ? # = 等保留字）全部编码，避免关键词被 URL 解析截断
    private static let unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    static func make(engine: CoverWebSearchView.SearchEngine, query: String) -> URL {
        let q = query.addingPercentEncoding(withAllowedCharacters: unreserved) ?? query
        let s: String
        switch engine {
        case .google:
            s = "https://www.google.com/search?q=\(q)&tbm=isch"
        case .baidu:
            // 移动端图片搜索入口：版式响应式、对非标准 UA 的风控比 PC 站宽松。
            // tn=vsearch&atn=page 必带，否则 m.baidu.com 会把请求重定向回首页、不执行搜索。
            s = "https://m.baidu.com/sf/vsearch?pd=image_content&tn=vsearch&atn=page&word=\(q)"
        case .bing:
            s = "https://www.bing.com/images/search?q=\(q)"
        }
        return URL(string: s) ?? URL(string: "https://www.bing.com")!
    }
}

// MARK: - 封面字节解析（独立出来便于单测，不依赖网络/WebView）

enum CoverImageBytes {
    /// 原图最大 10MB，防超大图 OOM
    static let maxBytes = 10 * 1024 * 1024

    /// data:image/...;base64,xxxx → 解码后的二进制；非 data-uri 或解码失败返回 nil
    static func decodeDataURI(_ src: String) -> Data? {
        guard src.hasPrefix("data:"),
              let comma = src.range(of: "base64,") else { return nil }
        let encoded = src[comma.upperBound...]
        // 解码前先卡 base64 串长度，防超大 payload 在解码时撑爆内存。
        // base64 长度 = 4*ceil(n/3)，对 n=maxBytes 取上界并留余量（padding/换行），
        // 避免把恰好 maxBytes 的合法数据误判为超限。
        guard encoded.count <= (maxBytes + 2) / 3 * 4 + 16 else { return nil }
        guard let data = Data(base64Encoded: String(encoded),
                              options: .ignoreUnknownCharacters),
              data.count > 100, data.count <= maxBytes else { return nil }
        return data
    }

    /// 校验通过网络下载的数据是否可用作封面（大小区间）
    static func isAcceptable(_ data: Data) -> Bool {
        data.count > 100 && data.count <= maxBytes
    }

    /// 从页面 URL 推导下载时该带的 Referer（防盗链）
    static func referer(for pageURL: URL?) -> String {
        guard let pageURL, let host = pageURL.host else { return "" }
        return "\(pageURL.scheme ?? "https")://\(host)/"
    }

    /// 校验图片 src 是否可安全下载：仅 https + 阻断内网/本地/特殊主机（SSRF 防护）。
    /// 不做域名白名单——搜索引擎图床域名无法穷举，白名单会误杀真实封面；
    /// 改为阻断内网目标，兼顾安全与可用。
    static func isDownloadable(_ src: String) -> Bool {
        guard let url = URL(string: src), url.scheme == "https",
              let rawHost = url.host?.lowercased(), !rawHost.isEmpty,
              // host 不能只由点组成（"." / ".jpg" 等畸形 host）
              !rawHost.allSatisfy({ $0 == "." }), rawHost.first != "." else { return false }
        // 先把十进制/八进制/十六进制等非点分 IPv4 编码规范化成点分十进制，
        // 否则 "2130706433"/"0x7f.0.0.1" 这类会绕过下面的 hasPrefix 网段检查（SSRF）。
        let host = canonicalizedIPv4(rawHost) ?? rawHost
        // localhost / .local
        if host == "localhost" || host.hasSuffix(".local") { return false }
        // IPv4 回环 / 任意地址 / 内网网段 / link-local
        if host == "127.0.0.1" || host == "0.0.0.0" { return false }
        if host.hasPrefix("127.") { return false }   // 整个 127/8 回环段
        if host.hasPrefix("10.") || host.hasPrefix("192.168.")
            || host.hasPrefix("169.254.") { return false }
        // 172.16.0.0–172.31.255.255
        if host.hasPrefix("172.") {
            let parts = host.split(separator: ".")
            if parts.count >= 2, let second = Int(parts[1]), (16...31).contains(second) { return false }
        }
        // IPv6（URL.host 已去掉方括号）：回环 ::1、link-local fe80::/10、ULA fc00::/7、IPv4 映射
        if host == "::1" || host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") { return false }
        if host.hasPrefix("::ffff:") { return false }   // IPv4-mapped IPv6，避免映射内网地址绕过
        return true
    }

    /// 把任意合法 IPv4 表示（十进制 2130706433 / 十六进制 0xc0a80101 / 八进制 / 点分混合）
    /// 规范化成点分十进制 "a.b.c.d"；非 IPv4 主机（域名/IPv6）返回 nil。
    /// 用 inet_aton（支持所有历史 IPv4 写法），再用 inet_ntop 转回标准点分。
    static func canonicalizedIPv4(_ host: String) -> String? {
        // 必须全部由 IPv4 允许的字符组成，排除域名（含字母 g-z、连字符等）
        guard !host.isEmpty,
              host.allSatisfy({ $0.isHexDigit || $0 == "." || $0 == "x" || $0 == "X" }) else { return nil }
        var addr = in_addr()
        guard inet_aton(host, &addr) == 1 else { return nil }
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { return nil }
        return String(cString: buf)
    }

    /// 剥离 HTTP 头值里的 CR/LF 与控制字符，防止页面可控的 navigator.userAgent
    /// 注入额外请求头（CRLF injection）。
    static func sanitizeHeaderValue(_ value: String) -> String {
        value.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }
            .reduce(into: "") { $0.unicodeScalars.append($1) }
    }
}

// MARK: - WKWebView 封装（长按图片 → 选做封面）

extension WKWebView {
    /// 在搜索结果页命中用户长按的图片，或带图片的链接、按钮。
    func coverImageSource(at point: CGPoint) async throws -> String? {
        guard bounds.width > 0, bounds.height > 0 else { return nil }
        let script = """
        const el = document.elementFromPoint(x * window.innerWidth, y * window.innerHeight);
        if (!el) return '';
        const link = el.closest('a[href], button, [role="link"]');
        const img = el.closest('img') || link?.querySelector('img');
        return img?.currentSrc || img?.src || el.dataset?.src || '';
        """
        let result = try await callAsyncJavaScript(
            script, arguments: ["x": point.x / bounds.width, "y": point.y / bounds.height], contentWorld: .page
        )
        guard let source = result as? String, !source.isEmpty else { return nil }
        return source
    }
}

private struct CoverBrowser: UIViewRepresentable {
    let url: URL
    let onPick: (Data) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()  // 隔离会话，不持久化第三方 cookie（与 WeReadLoginView 一致）
        // 抑制 img 长按的系统存图菜单，让我们的长按手势接管
        cfg.userContentController.addUserScript(WKUserScript(
            source: Self.calloutSuppressionJS,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: false))

        let web = WKWebView(frame: .zero, configuration: cfg)
        web.allowsBackForwardNavigationGestures = true
        // 不设 customUserAgent：用系统默认 Safari UA，更像真实浏览器，降低被风控/弹验证码概率
        web.load(URLRequest(url: url))

        // iOS WKWebView 不触发 JS contextmenu，改用原生长按手势 + elementFromPoint 取 img src
        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:)))
        longPress.delegate = context.coordinator
        web.addGestureRecognizer(longPress)

        context.coordinator.webView = web
        return web
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    /// 注入 CSS 抑制 img 的系统长按菜单（存储图片等）
    static let calloutSuppressionJS = """
    (function() {
      var s = document.createElement('style');
      s.textContent = 'img { -webkit-touch-callout: none !important; }';
      (document.head || document.documentElement).appendChild(s);
    })();
    """

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let onPick: (Data) -> Void
        weak var webView: WKWebView?

        init(onPick: @escaping (Data) -> Void) { self.onPick = onPick }

        // 与 WebView 内部手势共存
        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
            guard gesture.state == .began, let webView else { return }
            let point = gesture.location(in: webView)
            Task { @MainActor [weak self] in
                guard let src = try? await webView.coverImageSource(at: point) else { return }
                self?.confirmSelection(src: src, at: point)
            }
        }

        /// 长按命中图片后，弹「选做封面 / 取消」确认菜单，确认才下载
        private func confirmSelection(src: String, at point: CGPoint) {
            guard let webView, let presenter = webView.findViewController(),
                  presenter.presentedViewController == nil else { return }  // 防连续长按重复弹出
            let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
            sheet.addAction(UIAlertAction(title: "选做封面", style: .default) { [weak self] _ in
                self?.handle(src: src)
            })
            sheet.addAction(UIAlertAction(title: "取消", style: .cancel))
            // iPad：actionSheet 需锚点，锚到长按位置避免崩溃
            if let pop = sheet.popoverPresentationController {
                pop.sourceView = webView
                pop.sourceRect = CGRect(origin: point, size: .zero)
            }
            presenter.present(sheet, animated: true)
        }

        // 三层取字节：data-uri 直接解码 / 否则带 Referer 下载
        private func handle(src: String) {
            if src.hasPrefix("data:") {
                if let data = CoverImageBytes.decodeDataURI(src) { deliver(data) }
                return
            }
            guard CoverImageBytes.isDownloadable(src), let url = URL(string: src) else { return }
            let referer = CoverImageBytes.referer(for: webView?.url)
            // 取浏览器真实 UA，保持下载与浏览一致（防盗链/风控对 UA 不一致敏感）
            webView?.evaluateJavaScript("navigator.userAgent") { [weak self] ua, _ in
                self?.download(url: url, referer: referer, userAgent: ua as? String)
            }
        }

        private func download(url: URL, referer: String, userAgent: String?) {
            var req = URLRequest(url: url)
            req.setValue(CoverImageBytes.sanitizeHeaderValue(referer), forHTTPHeaderField: "Referer")
            // userAgent 取自页面可控的 navigator.userAgent，剥离 CRLF 防头注入
            if let userAgent {
                req.setValue(CoverImageBytes.sanitizeHeaderValue(userAgent), forHTTPHeaderField: "User-Agent")
            }
            req.timeoutInterval = 15
            URLSession.shared.dataTask(with: req) { [weak self] data, _, _ in
                guard let self, let data, CoverImageBytes.isAcceptable(data) else { return }
                self.deliver(data)
            }.resume()
        }

        private func deliver(_ data: Data) {
            DispatchQueue.main.async { self.onPick(data) }
        }
    }
}

private extension UIView {
    /// 沿响应链找到承载本视图的 UIViewController，用于 present 确认菜单
    func findViewController() -> UIViewController? {
        var responder: UIResponder? = self
        while let next = responder?.next {
            if let vc = next as? UIViewController { return vc }
            responder = next
        }
        return nil
    }
}

#Preview {
    let config = ModelConfiguration(isStoredInMemoryOnly: true)
    let container = try! ModelContainer(for: Book.self, Bookshelf.self, Tag.self, configurations: config)
    let book = Book(title: "测试书籍", author: "测试作者")
    container.mainContext.insert(book)
    return EditBookView(book: book)
        .modelContainer(container)
}
