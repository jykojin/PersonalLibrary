import SwiftUI
import SwiftData

@main
struct PersonalLibraryApp: App {
    @Environment(\.scenePhase) private var scenePhase
    let modelContainer: ModelContainer
    /// 启动时主容器创建失败的错误（非 nil 表示已进入内存安全模式）
    private let startupError: Error?

    init() {
        _ = FileLogger.shared  // 即使日志关闭，升级后仍须清理旧版共享目录里的日志。
        // 失败不再 fatalError 闪退：降级为内存安全模式让 app 能起来，由 UI 提示用户
        let result = StorageManager.makeContainerOrFallback()
        modelContainer = result.container
        startupError = result.startupError
        // 仅在主容器正常时做封面迁移（安全模式下数据是临时内存，迁移无意义）
        if startupError == nil {
            let container = result.container
            Task.detached(priority: .utility) {
                do { try await StorageManager.shared.migrateOversizedCoversIfNeeded(container) }
                catch { AppLogger.error("封面迁移未完成，下次启动重试：\(error)", category: "Migration") }
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(startupError: startupError)
                .task {
                    guard startupError == nil else { return }
                    do { try StartupLibraryMigrations(modelContainer: modelContainer).run() }
                    catch { AppLogger.error("启动数据修复失败，下次启动重试：\(error)", category: "Migration") }
                }
                .task { if startupError == nil { await backgroundCoverRefresh() } }
        }
        .modelContainer(modelContainer)
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                triggerAutoSyncIfNeeded()
            }
        }
    }

    /// App 回到前台时检查是否需要自动同步微信读书
    @MainActor
    private func triggerAutoSyncIfNeeded() {
        Task {
            await Self.runAutoSyncIfNeeded(in: modelContainer, startupError: startupError) {
                let provider: any WeReadDataSource = WeReadConnectionMode.current == .skill
                    ? WeReadSkillProvider()
                    : WeReadService()
                let service = WeReadSyncService(provider: provider, recordCompletion: { container, date in
                    BackupService.shared.withActiveLibrary(container) { WeReadSyncService.lastSyncDate = date }
                })
                let result = await service.sync(container: modelContainer, triggeredBy: SyncHistoryRecord.Trigger.system)
                if result.hasChanges {
                    AppLogger.info("自动同步完成: \(result.summary)", category: "WeReadSync")
                }
            }
        }
    }

    @MainActor
    static func runAutoSyncIfNeeded(
        in container: ModelContainer, startupError: Error?, backups: BackupService = .shared,
        isDue: () -> Bool = WeReadSyncService.shouldAutoSync, sync: @escaping @MainActor () async -> Void
    ) async {
        guard startupError == nil, isDue() else { return }
        await backups.runAutomaticSync(in: container, sync: sync)
    }

    /// 后台静默补全缺失封面
    /// 启动后延迟 5s 开始，低优先级逐本下载，每本间隔 2s，不阻塞 UI
    @MainActor
    private func backgroundCoverRefresh() async {
        do { try await Task.sleep(for: .seconds(5)) } catch { return }
        let container = modelContainer
        let tasks = await Task.detached(priority: .utility) {
            let context = ModelContext(container)
            let request = FetchDescriptor<Book>(predicate: #Predicate {
                !$0.isArchived && ($0.coverImageURL != nil || $0.isbn != nil || $0.doubanURL != nil)
            })
            var tasks: [StartupCoverTarget] = []
            do {
                try context.enumerate(request, batchSize: 32) { book in
                    if let candidate = StartupCoverTarget(book) { tasks.append(candidate) }
                }
            } catch {
                AppLogger.error("读取待补封面的书目失败：\(error)", category: "BackgroundCover")
            }
            return tasks
        }.value
        guard !tasks.isEmpty else { return }
        var fetched = 0
        for task in tasks {
            if await BatchEnrichmentState.shared.current() { break }
            do { try await Task.sleep(for: .seconds(2)) } catch { break }
            if await task.download(in: container) { fetched += 1 }
        }
        if fetched > 0 {
            AppLogger.info("后台补全完成：\(fetched)/\(tasks.count) 本", category: "BackgroundCover")
        }
    }
}

struct StartupCoverTarget: Equatable, Sendable {
    let id: PersistentIdentifier
    let coverURL: String?
    let isbn: String?
    let doubanURL: String?
    let title: String
    let author: String

    init?(_ book: Book) {
        guard !book.isArchived, book.coverImageURL != nil || book.isbn != nil || book.doubanURL != nil,
              !book.hasCoverData else { return nil }
        id = book.persistentModelID
        coverURL = book.coverImageURL
        isbn = book.isbn
        doubanURL = book.doubanURL
        title = book.title
        author = book.author
    }

    private func matchingBook(in context: ModelContext) -> Book? {
        let id = self.id
        var request = FetchDescriptor<Book>(predicate: #Predicate { $0.persistentModelID == id })
        request.fetchLimit = 1
        guard let book = try? context.fetch(request).first, StartupCoverTarget(book) == self else { return nil }
        return book
    }

    func download(in container: ModelContainer, using service: CoverFetchService = .shared) async -> Bool {
        guard !Task.isCancelled, matchingBook(in: ModelContext(container)) != nil else { return false }
        let downloaded = await EnrichmentRequestEligibility.$current.withValue({
            matchingBook(in: ModelContext(container)) != nil
        }) {
            await service.fetchCoverThrottled(
                coverImageURL: coverURL, isbn: isbn, doubanURL: doubanURL, title: title, author: author
            )
        }
        guard let data = downloaded, data.count > 100 else { return false }
        return await save(data, in: container)
    }

    @MainActor
    private func save(_ data: Data, in container: ModelContainer) -> Bool {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        guard !Task.isCancelled, let book = matchingBook(in: context) else { return false }
        book.coverImageData = data
        do {
            try context.save()
            return true
        } catch {
            AppLogger.error("后台封面保存失败：\(error)", category: "BackgroundCover")
            return false
        }
    }
}
