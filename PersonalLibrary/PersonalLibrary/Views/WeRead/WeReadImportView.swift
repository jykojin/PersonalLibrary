import SwiftUI
import SwiftData

/// 微信读书导入主视图
/// 流程：登录 → 加载书单 → 选择书籍 → 导入
struct WeReadImportView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss

    @State private var showingLogin = false
    @State private var needsWebLogin = false
    @State private var shelfError: String?
    @State private var isLoading = true
    @State private var items: [WeReadImportItem] = []
    @State private var loadedSession: WeReadImportSession?
    @State private var errorMessage: String?
    @State private var showingError = false
    @State private var isImporting = false
    @State private var importResult: WeReadService.ImportSummary?
    @State private var showingResult = false
    @State private var filterType: BookTypeFilter = .all
    @State private var reviewingOwnership = false
    @State private var confirmingSeparateCopies = false
    private let initialOwnershipReview: Set<String>?

    init(initialOwnershipReview: Set<String>? = nil) {
        self.initialOwnershipReview = initialOwnershipReview
    }

    private let webService = WeReadService()
    private let skillService = WeReadSkillProvider()
    private var isSkillMode: Bool { WeReadConnectionMode.current == .skill }
    private var importSession: WeReadImportSession {
        WeReadImportSession(provider: isSkillMode ? skillService : webService, service: webService)
    }

    enum BookTypeFilter: String, CaseIterable {
        case all = "全部"
        case ebook = "电子书"
        case audiobook = "有声书"

        func includes(_ item: WeReadImportItem) -> Bool {
            switch self {
            case .all: return true
            case .ebook: return item.bookType == .ebook
            case .audiobook: return item.bookType == .audiobook
            }
        }

        func setSelection(_ selected: Bool, in items: inout [WeReadImportItem]) {
            for index in items.indices where includes(items[index]) {
                items[index].isSelected = selected
            }
        }
    }

    private var filteredItems: [WeReadImportItem] {
        items.filter(filterType.includes)
    }

    private var selectedCount: Int {
        items.filter(\.isSelected).count
    }

    private var ebookCount: Int {
        items.filter { $0.bookType == .ebook }.count
    }

    private var audiobookCount: Int {
        items.filter { $0.bookType == .audiobook }.count
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    loadingView
                } else if needsWebLogin {
                    loginPromptView
                } else if let shelfError {
                    ContentUnavailableView {
                        Label("书架未能载入", systemImage: "exclamationmark.circle")
                    } description: {
                        Text(shelfError)
                    } actions: {
                        Button("重试") { Task { await loadBooks() } }
                    }
                } else if reviewingOwnership && items.isEmpty {
                    ContentUnavailableView("待核对的书已移出远端书架", systemImage: "books.vertical")
                } else if items.isEmpty {
                    emptyView
                } else {
                    bookListView
                }
            }
            .navigationTitle(reviewingOwnership ? "核对旧记录归属" : "微信读书导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if !items.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(reviewingOwnership ? "另存 (\(selectedCount))" : "导入 (\(selectedCount))") {
                            if reviewingOwnership { confirmingSeparateCopies = true }
                            else { Task { await performImport() } }
                        }
                        .disabled(selectedCount == 0 || isImporting)
                    }
                }
            }
            .sheet(isPresented: $showingLogin) {
                WeReadLoginView { cookies in
                    Task {
                        do {
                            try await webService.setCookies(cookies)
                            await loadBooks()
                        } catch {
                            errorMessage = error.localizedDescription
                            showingError = true
                        }
                    }
                }
            }
            .alert("导入结果", isPresented: $showingResult) {
                if let result = importResult, !result.ownerConfirmationIDs.isEmpty {
                    Button("核对待确认的书") { reviewOwnership(result.ownerConfirmationIDs) }
                }
                Button("完成") { dismiss() }
            } message: {
                if let result = importResult {
                    Text("成功导入 \(result.imported) 本书" +
                         (result.skipped > 0 ? "\n跳过 \(result.skipped) 本（已存在）" : "") +
                         (result.ownerConfirmationIDs.isEmpty ? "" : "\n旧记录归属待确认 \(result.ownerConfirmationIDs.count) 本，已暂缓导入。"))
                }
            }
            .alert("为当前微信读者另存 \(selectedCount) 本独立副本？", isPresented: $confirmingSeparateCopies) {
                Button("取消", role: .cancel) {}
                Button("另存独立副本") { Task { await performImport(separateCopies: true) } }
            } message: {
                Text("旧记录与新副本将分别保留各自读者的进度和划线。")
            }
            .alert("错误", isPresented: $showingError) {
                Button("好的") {}
            } message: {
                Text(errorMessage ?? "未知错误")
            }
        }
        .task { await loadBooks() }
    }

    // MARK: - 子视图

    private var loginPromptView: some View {
        VStack(spacing: 20) {
            Image(systemName: "book.and.wreath")
                .font(.system(size: 60))
                .foregroundStyle(.blue)

            Text("导入微信读书书单")
                .font(.title2)
                .fontWeight(.bold)

            Text("使用微信扫码登录微信读书网页版\n即可导入你的电子书和有声书记录")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            VStack(alignment: .leading, spacing: 8) {
                Label("电子书将标记为「电子书」类型", systemImage: "ipad")
                Label("有声书将标记为「有声书」类型", systemImage: "headphones")
                Label("不影响你的纸质书记录", systemImage: "book.closed")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding()
            .background(Color(.systemGray6))
            .clipShape(RoundedRectangle(cornerRadius: 10))

            Button {
                showingLogin = true
            } label: {
                Label("扫码登录", systemImage: "qrcode")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(32)
    }

    private var loadingView: some View {
        VStack(spacing: 16) {
            ProgressView()
                .controlSize(.large)
            Text("正在加载书单...")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var emptyView: some View {
        VStack(spacing: 12) {
            Image(systemName: "tray")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("微信读书书架为空")
                .font(.headline)
            Text("你的微信读书中暂无书籍")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    private var bookListView: some View {
        VStack(spacing: 0) {
            // 统计与筛选
            VStack(spacing: 8) {
                if reviewingOwnership {
                    Text("以下书号与旧记录相同，读者归属尚待核实。若出自同一读者，请在保有原登录的设备同步后再恢复书库。若需各自保留，请选中相应书籍另存独立副本。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal)
                }
                HStack {
                    Text("共 \(items.count) 本")
                        .font(.subheadline)
                    Spacer()
                    Text("电子书已选 \(items.filter { $0.bookType == .ebook && $0.isSelected }.count)/\(ebookCount)")
                        .font(.caption)
                        .foregroundStyle(.blue)
                    Text("有声书已选 \(items.filter { $0.bookType == .audiobook && $0.isSelected }.count)/\(audiobookCount)")
                        .font(.caption)
                        .foregroundStyle(.purple)
                }
                .padding(.horizontal)

                // 类型筛选
                Picker("筛选", selection: $filterType) {
                    ForEach(BookTypeFilter.allCases, id: \.self) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)

                // 全选/取消全选
                HStack {
                    Button("全选") { filterType.setSelection(true, in: &items) }
                    Button("取消全选") { filterType.setSelection(false, in: &items) }
                    Spacer()
                    if isImporting {
                        ProgressView()
                            .controlSize(.small)
                        Text("导入中...")
                            .font(.caption)
                    }
                }
                .font(.caption)
                .padding(.horizontal)
            }
            .padding(.vertical, 8)
            .background(Color(.systemGroupedBackground))

            // 书籍列表
            List {
                ForEach(filteredItems) { item in
                    WeReadBookRow(item: item, onToggle: {
                        toggleSelection(id: item.id)
                    })
                }
            }
            .listStyle(.plain)
        }
    }

    // MARK: - Actions

    private func loadBooks() async {
        isLoading = true
        defer { isLoading = false }

        shelfError = nil
        needsWebLogin = false
        items = []
        loadedSession = nil
        reviewingOwnership = false
        let session = importSession
        let result = await session.openShelf(mode: WeReadConnectionMode.current)
        guard !Task.isCancelled else { return }
        switch result {
        case .needsLogin:
            needsWebLogin = true
        case .loaded(let books):
            items = books
            loadedSession = session
            if let initialOwnershipReview { reviewOwnership(initialOwnershipReview) }
        case .failed(let message):
            shelfError = message
        }
    }

    private func reviewOwnership(_ ids: Set<String>) {
        items = items.filter { ids.contains($0.id) }
        BookTypeFilter.all.setSelection(false, in: &items)
        filterType = .all
        reviewingOwnership = true
    }

    private func performImport(separateCopies: Bool = false) async {
        isImporting = true
        defer { isImporting = false }

        do {
            guard let loadedSession, loadedSession.generation == importSession.generation else {
                throw WeReadError.authFailed
            }
            let separateIDs = separateCopies ? Set(items.filter(\.isSelected).map(\.id)) : []
            importResult = try await loadedSession.importBooks(items, in: modelContext, separateCopyIDs: separateIDs)
            showingResult = true
        } catch WeReadError.authFailed {
            await loadBooks()
        } catch {
            errorMessage = "导入失败: \(error.localizedDescription)"
            showingError = true
        }
    }

    private func toggleSelection(id: String) {
        if let idx = items.firstIndex(where: { $0.id == id }) {
            items[idx].isSelected.toggle()
        }
    }
}

struct WeReadImportSession {
    private let provider: any WeReadDataSource
    private let service: WeReadService
    let generation: UUID?

    init(provider: any WeReadDataSource, service: WeReadService) {
        self.provider = provider
        self.service = service
        generation = provider.authorizationGeneration
    }

    enum Shelf {
        case needsLogin
        case loaded([WeReadImportItem])
        case failed(String)
    }

    func openShelf(mode: WeReadConnectionMode) async -> Shelf {
        guard await provider.isConnected() else {
            return mode == .web ? .needsLogin : .failed("请先在微信读书同步设置中配置 Skill API Key。")
        }
        do {
            return .loaded(try await loadBooks())
        } catch let error as WeReadError {
            guard provider.authorizationGeneration == generation else {
                return .failed("微信读书连接已更改，请重新载入书架。")
            }
            if mode == .web {
                switch error {
                case .cookieExpired, .authFailed, .httpError(401), .httpError(403):
                    return .needsLogin
                default:
                    break
                }
            }
            return .failed(error.localizedDescription)
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    func loadBooks() async throws -> [WeReadImportItem] {
        let items = try await provider.fetchAllBooks()
        guard provider.authorizationGeneration == generation else { throw WeReadError.authFailed }
        return items
    }

    @MainActor
    func importBooks(_ items: [WeReadImportItem], in context: ModelContext,
                     separateCopyIDs: Set<String> = []) async throws -> WeReadService.ImportSummary {
        guard provider.authorizationGeneration == generation else { throw WeReadError.authFailed }
        let owner = try await provider.resolveLibraryOwner()
        return try await service.importBooks(items, modelContext: context,
            isCurrent: { provider.authorizationGeneration == generation && !Task.isCancelled }, owner: owner, separateCopyIDs: separateCopyIDs)
    }
}

// MARK: - Book Row

struct WeReadBookRow: View {
    let item: WeReadImportItem
    var downloadCover: @MainActor (String) async -> Data? = { await BookService.downloadImage(from: $0) }
    let onToggle: () -> Void
    @State private var preview: (url: String, image: UIImage)?

    var body: some View {
        HStack(spacing: 12) {
            // 选择框
            Button(action: onToggle) {
                Image(systemName: item.isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(item.isSelected ? .blue : .gray)
                    .font(.title3)
            }
            .buttonStyle(.plain)

            // 封面
            Group {
                if let preview, preview.url == item.cover {
                    Image(uiImage: preview.image).resizable().aspectRatio(contentMode: .fit)
                } else {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color(.systemGray5))
                        .overlay { Image(systemName: bookTypeIcon).foregroundStyle(.gray) }
                }
            }
            .frame(width: 44, height: 60)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .task(id: item.cover) {
                preview = nil
                guard let url = item.cover, !Task.isCancelled,
                      let data = await downloadCover(url), !Task.isCancelled,
                      let image = UIImage(data: data) else { return }
                preview = (url, image)
            }

            // 信息
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .lineLimit(1)

                Text(item.author)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 8) {
                    // 类型标签
                    Text(item.bookType.rawValue)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(bookTypeBadgeColor.opacity(0.15))
                        .foregroundStyle(bookTypeBadgeColor)
                        .clipShape(Capsule())

                    // 进度
                    if item.isFinished {
                        Text("已读完")
                            .font(.caption2)
                            .foregroundStyle(.green)
                    } else if item.progress > 0 {
                        Text("\(item.progress)%")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    // 阅读时长
                    let totalMinutes = Int(item.totalReadingSeconds / 60)
                    if totalMinutes > 0 {
                        Text(formatDuration(totalMinutes))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()
        }
        .padding(.vertical, 4)
    }

    private var bookTypeIcon: String {
        switch item.bookType {
        case .ebook: return "ipad"
        case .audiobook: return "headphones"
        case .paper: return "book.closed"
        }
    }

    private var bookTypeBadgeColor: Color {
        switch item.bookType {
        case .ebook: return .blue
        case .audiobook: return .purple
        case .paper: return .brown
        }
    }

    private func formatDuration(_ minutes: Int) -> String {
        if minutes >= 60 {
            let hours = minutes / 60
            let mins = minutes % 60
            return mins > 0 ? "\(hours)h\(mins)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }
}
