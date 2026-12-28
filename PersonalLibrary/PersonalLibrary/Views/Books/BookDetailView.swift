import SwiftUI
import SwiftData

struct BookDetailView: View {
    @State private var session: BookDetailSession
    private var book: Book { session.book }

    init(book: Book) {
        _session = State(initialValue: BookDetailSession(book: book))
    }
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @State private var showingAddRecord = false
    @State private var showingEditBook = false
    @State private var showArchiveAlert = false
    @State private var coverImage: UIImage?
    @State private var coverRevision = 0
    @State private var displayedCover: BookCoverSnapshot?
    @State private var clearedCover: BookCoverSnapshot?
    @State private var detailSaveError: String?
    @State private var notesSaveFailed = false
    @State private var saveTask: Task<Void, Never>?

    private var bookTypeIcon: String {
        switch book.bookType {
        case .paper: return "book.closed"
        case .ebook: return "ipad"
        case .audiobook: return "headphones"
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // 书籍基本信息
                bookInfoSection

                // AI简介
                if let intro = book.bookIntroduction, !intro.isEmpty {
                    descriptionSection(title: "AI简介", text: intro)
                }

                // 书籍简介
                if let desc = book.bookDescription, !desc.isEmpty {
                    descriptionSection(title: "书籍简介", text: desc)
                }

                // 作者简介
                if let desc = book.authorDescription, !desc.isEmpty {
                    descriptionSection(title: "作者简介", text: desc)
                }

                // 备注
                notesSection

                if let highlights = book.wereadHighlights, !highlights.isEmpty {
                    descriptionSection(title: "微信读书划线", text: highlights)
                        .textSelection(.enabled)
                }

                // 阅读记录
                readingRecordsSection
            }
            .padding()
        }
        .navigationTitle(book.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                HStack(spacing: 12) {
                    Button {
                        showingEditBook = true
                    } label: {
                        Image(systemName: "pencil")
                    }

                    Menu {
                        // 阅读状态
                        ForEach(ReadingStatus.allCases, id: \.self) { status in
                            Button {
                                session.newStatus = (status, .now)
                                _ = saveDetail()
                            } label: {
                                if book.status == status {
                                    Label(status.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(status.rawValue)
                                }
                            }
                        }

                        Divider()

                        // 评分
                        Menu("评分") {
                            ForEach(1...5, id: \.self) { stars in
                                Button {
                                    session.rating = .set(stars)
                                    _ = saveDetail()
                                } label: {
                                    if book.rating == stars {
                                        Label(String(repeating: "★", count: stars), systemImage: "checkmark")
                                    } else {
                                        Text(String(repeating: "★", count: stars))
                                    }
                                }
                            }
                            Button("清除评分") {
                                session.rating = .set(nil)
                                _ = saveDetail()
                            }
                        }

                        Divider()

                        Button(role: .destructive) {
                            showArchiveAlert = true
                        } label: {
                            Label("取消收藏", systemImage: "heart.slash")
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .sheet(isPresented: $showingEditBook) {
            EditBookView(book: book)
                .modelContext(session.context ?? modelContext)
        }
        .onChange(of: showingEditBook) { _, editing in
            if !editing { try? session.reload(in: modelContext.container) }
            coverRevision += 1
        }
        .onBookCoverChange(book) { coverRevision += 1 }
        .sheet(isPresented: $showingAddRecord) {
            AddReadingRecordView(session: session)
        }
        .alert("取消收藏", isPresented: $showArchiveAlert) {
            Button("取消收藏", role: .destructive) {
                if saveDetail(archive: true) { dismiss() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("取消收藏后，此书将不再显示在藏书列表中。\n你可以通过高级搜索找回并恢复收藏。")
        }
        .alert("图书修改未保存", isPresented: Binding(get: { detailSaveError != nil }, set: { if !$0 { detailSaveError = nil } })) {
            Button("好", role: .cancel) {}
        } message: { Text(detailSaveError ?? "") }
        .task(id: coverRevision) {
            if !showingEditBook { await loadCover() }
        }
    }

    private var bookInfoSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            // 封面 + 标题区
            HStack(alignment: .top, spacing: 16) {
                // 封面：由 @State coverImage 驱动，避免 externalStorage 观察问题
                if let coverImage {
                    Image(uiImage: coverImage)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 100)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .shadow(radius: 2)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text(book.title)
                        .font(.title2)
                        .fontWeight(.bold)

                    Text(book.author)
                        .font(.title3)
                        .foregroundStyle(.secondary)

                    if let publisher = book.publisher {
                        Label(publisher, systemImage: "building.2")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 12) {
                        if book.totalPages > 0 {
                            Label("\(book.totalPages) 页", systemImage: "doc")
                                .font(.caption)
                        }
                        if let price = book.price {
                            Label(price, systemImage: "yensign.circle")
                                .font(.caption)
                        }
                        if let date = book.publishDate {
                            Label(String(PublicationDateParser.format(date).prefix(7)), systemImage: "calendar")
                                .font(.caption)
                        }
                    }
                    .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        StatusBadge(status: book.status)
                        Label(book.bookType.rawValue, systemImage: bookTypeIcon)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    // 评分
                    if let rating = book.rating {
                        HStack(spacing: 2) {
                            ForEach(1...5, id: \.self) { star in
                                Image(systemName: star <= rating ? "star.fill" : "star")
                                    .font(.caption)
                                    .foregroundStyle(star <= rating ? .yellow : .gray.opacity(0.3))
                            }
                        }
                    }
                }
            }

            // 书架
            if let shelf = book.bookshelf {
                Label(shelf.name, systemImage: shelf.icon)
                    .font(.subheadline)
                    .foregroundStyle(.blue)
            }

            // 标签
            if let tags = book.tags, !tags.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(tags) { tag in
                        Text(tag.name)
                            .font(.caption2)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.blue.opacity(0.1))
                            .foregroundStyle(.blue)
                            .clipShape(Capsule())
                    }
                }
            }
        }
    }

    private func descriptionSection(title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemGray6))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - 备注

    private var notesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("备注")
                .font(.headline)

            TextEditor(text: Binding(get: { displayedNotes }, set: updateNotes))
                .frame(minHeight: 80, maxHeight: 200)
                .padding(8)
                .background(Color(.systemGray6))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(alignment: .topTrailing) {
                    Text("\(displayedNotes.count) 字")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .padding(8)
                }
                .onDisappear {
                    saveTask?.cancel()
                    saveNotesIfNeeded()
                }

            if notesSaveFailed {
                Button("备注保存失败，点此重试") { saveNotesIfNeeded() }
                    .font(.caption)
            }
            if displayedNotes.isEmpty {
                Text("点击上方输入备注...")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding()
        .background(Color(.systemGray6).opacity(0.5))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var displayedNotes: String { session.notes ?? book.notes ?? "" }

    private func saveDetail(archive: Bool = false) -> Bool {
        do {
            try session.save(archive: archive, in: modelContext.container)
            notesSaveFailed = false
            return true
        } catch {
            detailSaveError = error.localizedDescription
            return false
        }
    }

    private func updateNotes(_ text: String) {
        guard text != displayedNotes else { return }
        session.notes = text
        saveTask?.cancel()
        saveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            saveNotesIfNeeded()
        }
    }

    private func saveNotesIfNeeded() {
        guard session.notes != nil else { return }
        do {
            try session.save(in: modelContext.container)
            notesSaveFailed = false
        } catch {
            notesSaveFailed = true
            AppLogger.error("详情页备注保存失败", category: "Storage")
        }
    }

    private var readingRecordsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("阅读记录")
                    .font(.headline)
                Spacer()
                Button("记录阅读") {
                    showingAddRecord = true
                }
                .font(.subheadline)
            }

            // 阅读时间线：加入 → 开始阅读 → 累计时长 → 读完
            VStack(alignment: .leading, spacing: 4) {
                Label("加入于 \(Self.addedDateFormatter.string(from: book.addedDate))", systemImage: "plus.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let startDate = book.startedReadingDate {
                    Label("开始阅读于 \(startDate, style: .date)", systemImage: "play.circle")
                        .font(.subheadline)
                        .foregroundStyle(.blue)
                }
                if let summary = book.readingSummaryText {
                    Label(summary, systemImage: "clock")
                        .font(.subheadline)
                        .foregroundStyle(.blue)
                }
                if book.status == .finished, let date = book.finishedDate {
                    Label("读完于 \(date, style: .date)", systemImage: "checkmark.circle")
                        .font(.subheadline)
                        .foregroundStyle(.green)
                }
            }
            .padding(.vertical, 4)

            if (book.readingRecords ?? []).isEmpty {
                if book.wereadReadingHours == 0 {
                    Text("还没有阅读记录，开始读书吧！")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                }
            } else {
                ForEach((book.readingRecords ?? []).sorted(by: { $0.date > $1.date })) { record in
                    ReadingRecordRow(record: record)
                }
            }
        }
    }

    // MARK: - Formatters

    private static let addedDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    // MARK: - 封面加载（@State 驱动，绕过 externalStorage 观察问题）

    private func loadCover() async {
        let current = await BookCoverSnapshot.read(for: book)
        guard !Task.isCancelled else { return }
        guard let snapshot = current else {
            coverImage = nil
            displayedCover = nil
            return
        }
        if let previous = displayedCover, previous.id == snapshot.id, previous.hasLocalCover, !snapshot.hasLocalCover,
           previous.title == snapshot.title, previous.author == snapshot.author, previous.isbn == snapshot.isbn,
           previous.doubanURL == snapshot.doubanURL, previous.coverImageURL == snapshot.coverImageURL {
            clearedCover = snapshot
        }
        displayedCover = snapshot
        if clearedCover == snapshot {
            coverImage = nil
            return
        }

        let data: Data
        if let image = snapshot.image {
            coverImage = image
            guard !snapshot.hasLocalCover, let cached = snapshot.displayData else { return }
            data = cached
        } else {
            coverImage = nil
            guard let fetched = await snapshot.download(for: book), !Task.isCancelled,
                  let image = UIImage(data: fetched) else { return }
            data = fetched
            coverImage = image
        }

        // A lookup may finish after an edit or a background save on a different context.
        let target: Book
        let context: ModelContext
        if book.hasChanges || book.modelContext == nil {
            target = book
            context = modelContext
        } else {
            context = ModelContext(modelContext.container)
            let id = snapshot.id
            var query = FetchDescriptor<Book>(predicate: #Predicate { $0.persistentModelID == id })
            query.fetchLimit = 1
            guard let saved = try? context.fetch(query).first else { return }
            target = saved
        }
        guard !Task.isCancelled, BookCoverSnapshot(target) == snapshot else { return }
        target.coverImageData = data
        try? context.save()
    }

}

struct ReadingRecordRow: View {
    let record: ReadingRecord

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(record.date, style: .date)
                    .font(.subheadline)
                    .fontWeight(.medium)

                Text("第 \(record.startPage) - \(record.endPage) 页（\(record.pagesRead) 页）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if record.durationMinutes > 0 {
                Text("\(record.durationMinutes) 分钟")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }
}
