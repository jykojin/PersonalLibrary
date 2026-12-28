import Foundation
import SwiftData

/// 微信读书同步服务
/// 负责增量同步：新书导入 + 已有书进度更新
actor WeReadSyncService {

    private let weReadService: any WeReadDataSource
    private let enrichmentCoordinator: any BookEnriching
    private let runControl: RunControl
    private let coverDownloader: @Sendable (String) async -> Data?
    private let recordCompletion: @Sendable (ModelContainer, Date) -> Void

    /// 生产环境共享一个控制器来协调自动/手工同步；测试可注入隔离实例。
    final class RunControl: @unchecked Sendable {
        static let shared = RunControl()

        private struct ActiveSync {
            let id: UUID
            var task: Task<SyncResult, Never>?
            var cancellationRequested = false
        }

        private let syncLock = NSLock()
        private var activeSync: ActiveSync?
        private let progressLock = NSLock()
        private var progress: SyncProgress?

        var isSyncing: Bool {
            syncLock.lock()
            defer { syncLock.unlock() }
            return activeSync != nil
        }

        var currentProgress: SyncProgress? {
            progressLock.lock()
            defer { progressLock.unlock() }
            return progress
        }

        func claimSync() -> UUID? {
            syncLock.lock()
            defer { syncLock.unlock() }
            guard activeSync == nil else { return nil }
            let id = UUID()
            activeSync = ActiveSync(id: id)
            return id
        }

        func registerCoreTask(_ task: Task<SyncResult, Never>, for id: UUID) {
            var shouldCancel = false
            syncLock.lock()
            if var current = activeSync, current.id == id {
                current.task = task
                shouldCancel = current.cancellationRequested
                activeSync = current
            }
            syncLock.unlock()
            if shouldCancel { task.cancel() }
        }

        func finishSync(id: UUID) {
            syncLock.lock()
            if activeSync?.id == id {
                activeSync = nil
            }
            syncLock.unlock()
        }

        func setProgress(_ newValue: SyncProgress?) {
            progressLock.lock()
            progress = newValue
            progressLock.unlock()
        }

        func resetForTesting() {
            var task: Task<SyncResult, Never>?
            syncLock.lock()
            task = activeSync?.task
            activeSync = nil
            syncLock.unlock()
            task?.cancel()
            setProgress(nil)
        }

        func cancelCurrentSync() {
            var task: Task<SyncResult, Never>?
            syncLock.lock()
            if var current = activeSync {
                current.cancellationRequested = true
                task = current.task
                activeSync = current
            }
            syncLock.unlock()
            task?.cancel()
        }
    }

    static var isSyncing: Bool {
        RunControl.shared.isSyncing
    }

    /// 当前同步进度（供 UI 轮询读取，无论是否传了 onProgress 回调）
    static var currentProgress: SyncProgress? {
        RunControl.shared.currentProgress
    }

    /// 纯函数版本：是否放行本次同步。仅依赖显式入参，不读取全局状态。
    /// 便于在并行测试中无副作用地验证判定逻辑（与 shouldAutoSync 同样的做法）。
    static func shouldProceed(isSyncing: Bool, skipLockCheck: Bool) -> Bool {
        skipLockCheck || !isSyncing
    }

    /// 仅供测试使用：重置同步锁状态
    static func resetSyncLockForTesting() {
        RunControl.shared.resetForTesting()
    }

    /// Cancel the currently running sync task (if any)
    static func cancelCurrentSync() {
        RunControl.shared.cancelCurrentSync()
    }

    init(
        provider: any WeReadDataSource = WeReadService(),
        enrichmentCoordinator: any BookEnriching = EnrichmentCoordinator.live(),
        runControl: RunControl = .shared,
        recordCompletion: @escaping @Sendable (ModelContainer, Date) -> Void = { _, date in
            WeReadSyncService.lastSyncDate = date
        },
        coverDownloader: @escaping @Sendable (String) async -> Data? = { await BookService.downloadImage(from: $0) }
    ) {
        self.weReadService = provider
        self.enrichmentCoordinator = enrichmentCoordinator
        self.runControl = runControl
        self.coverDownloader = coverDownloader
        self.recordCompletion = recordCompletion
    }

    func cancelCurrentSync() {
        runControl.cancelCurrentSync()
    }

    // MARK: - Sync Settings (UserDefaults)

    /// 自动同步开关
    static var autoSyncEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "weread_auto_sync_enabled") }
        set { UserDefaults.standard.set(newValue, forKey: "weread_auto_sync_enabled") }
    }

    /// 上次同步时间
    static var lastSyncDate: Date? {
        get { UserDefaults.standard.object(forKey: "weread_last_sync_date") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "weread_last_sync_date") }
    }

    /// 重置同步状态：清除所有微信读书的 wereadEnrichedDate，使下次同步重新补全
    /// 返回值：下次同步时将重新补全的书数（即所有有 wereadBookId 的书）
    static func resetEnrichmentState(container: ModelContainer) throws -> Int {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let descriptor = FetchDescriptor<Book>(
            predicate: #Predicate { $0.wereadBookId != nil }
        )
        let books = try context.fetch(descriptor)
        var clearedCount = 0
        for book in books {
            if book.wereadEnrichedDate != nil {
                book.wereadEnrichedDate = nil
                clearedCount += 1
            }
        }
        if clearedCount > 0 { try context.save() }

        // 总数 = 下次同步将处理的书数（包括之前从未补全过的，它们也在重新补全范围内）
        let totalCount = books.count

        let record = SyncHistoryRecord(eventType: SyncHistoryRecord.EventType.resetState, triggeredBy: SyncHistoryRecord.Trigger.user)
        record.endTime = .now
        record.newImported = totalCount
        context.insert(record)
        try context.save()

        return totalCount
    }

    /// 同步间隔（秒），默认 12 小时
    static let syncInterval: TimeInterval = 43200

    /// 纯函数：微信读书同步本身无错误即记录同步时间。AI 中止（aiStopReason）不阻止记录，
    /// 否则同步时间永不更新，每次回到前台都会重跑全量同步（2026-11-01 真机日志 49 次）。
    static func shouldRecordSyncCompletion(for result: SyncResult) -> Bool {
        result.error == nil
    }

    /// 是否应该触发自动同步（已开启 + 距上次同步超过 1 小时 + 已登录）
    static func shouldAutoSync() -> Bool {
        shouldAutoSync(enabled: autoSyncEnabled, lastSync: lastSyncDate, now: Date())
    }

    /// 纯函数版本：仅依赖显式入参，不读取全局状态。
    /// 便于在并行测试中无副作用地验证判定逻辑。
    static func shouldAutoSync(enabled: Bool, lastSync: Date?, now: Date) -> Bool {
        guard enabled else { return false }
        guard let lastSync else { return true }
        return now.timeIntervalSince(lastSync) > syncInterval
    }

    // MARK: - Sync Result

    struct SyncResult {
        var newBooksImported: Int = 0
        var progressUpdated: Int = 0
        var statusUpdated: Int = 0
        var ownerConfirmationIDs: Set<String> = []
        var ownerConfirmationCount: Int { ownerConfirmationIDs.count }
        var booksArchived: Int = 0
        var booksEnriched: Int = 0
        var totalRemote: Int = 0
        var tokenUsage: AITokenUsage = .accumulator
        var error: String?
        var requiresLogin = false
        /// AI 补全被中止的原因。只影响 AI，不代表微信读书同步失败（不阻止记录同步时间）。
        var aiStopReason: String?

        var hasChanges: Bool {
            newBooksImported > 0 || progressUpdated > 0 || statusUpdated > 0 || booksArchived > 0 || booksEnriched > 0
        }

        var summary: String {
            if let error { return error }
            var parts: [String] = []
            if !hasChanges && ownerConfirmationCount == 0 { parts.append("已是最新，无需更新") }
            if newBooksImported > 0 { parts.append("新增 \(newBooksImported) 本") }
            if booksEnriched > 0 { parts.append("补全 \(booksEnriched) 本") }
            if progressUpdated > 0 { parts.append("进度更新 \(progressUpdated) 本") }
            if statusUpdated > 0 { parts.append("状态更新 \(statusUpdated) 本") }
            if booksArchived > 0 { parts.append("移除 \(booksArchived) 本") }
            if ownerConfirmationCount > 0 { parts.append("旧记录归属待确认 \(ownerConfirmationCount) 本") }
            if let total = tokenUsage.total { parts.append("Token \(total)") }
            if let aiStopReason { parts.append(aiStopReason) }
            return parts.joined(separator: "，")
        }
    }

    // MARK: - Core Sync

    /// 同步进度信息
    struct SyncProgress: Sendable {
        let current: Int
        let total: Int
        let phase: String  // "检查登录" / "拉取书架" / "处理书籍" / "下载封面" / "补全信息" / "拉取划线"
        let detail: String?  // 当前正在处理的书名
        let tokenUsage: AITokenUsage

        init(
            current: Int,
            total: Int,
            phase: String,
            detail: String? = nil,
            tokenUsage: AITokenUsage = .accumulator
        ) {
            self.current = current
            self.total = total
            self.phase = phase
            self.detail = detail
            self.tokenUsage = tokenUsage
        }
    }

    /// 执行增量同步（带进度回调）
    /// 使用 background ModelContext 避免频繁 save 触发主线程 @Query 刷新
    func sync(modelContext: ModelContext, skipLockCheck: Bool = false, triggeredBy: String = SyncHistoryRecord.Trigger.user, onProgress: (@Sendable (SyncProgress) -> Void)? = nil) async -> SyncResult {
        return await sync(container: modelContext.container, skipLockCheck: skipLockCheck, triggeredBy: triggeredBy, onProgress: onProgress)
    }

    /// 执行增量同步（container 版本，内部创建 background context）
    func sync(container: ModelContainer, skipLockCheck: Bool = false, triggeredBy: String = SyncHistoryRecord.Trigger.user, onProgress: (@Sendable (SyncProgress) -> Void)? = nil) async -> SyncResult {
        guard !skipLockCheck else {
            return await performSync(
                container: container,
                triggeredBy: triggeredBy,
                onProgress: onProgress
            )
        }

        guard let runID = runControl.claimSync() else {
            AppLogger.warning("[SYNC-LOCK] 被锁拦住，当前已有 sync 在运行", category: "WeReadSync")
            var result = SyncResult()
            result.error = "同步正在进行中，请稍候"
            return result
        }

        AppLogger.warning("[SYNC-LOCK] 获得锁，开始同步", category: "WeReadSync")
        let coreTask = Task {
            await self.performSync(
                container: container,
                triggeredBy: triggeredBy,
                onProgress: onProgress
            )
        }
        runControl.registerCoreTask(coreTask, for: runID)

        let result = await withTaskCancellationHandler {
            await coreTask.value
        } onCancel: {
            coreTask.cancel()
        }

        runControl.setProgress(nil)
        runControl.finishSync(id: runID)
        AppLogger.warning("[SYNC-LOCK] 释放锁，同步结束", category: "WeReadSync")
        return result
    }

    private func performSync(
        container: ModelContainer,
        triggeredBy: String,
        onProgress: (@Sendable (SyncProgress) -> Void)?
    ) async -> SyncResult {
        var result = SyncResult()

        let eventType = triggeredBy == SyncHistoryRecord.Trigger.system
            ? SyncHistoryRecord.EventType.autoSync
            : SyncHistoryRecord.EventType.manualSync
        let syncStartTime = Date.now

        defer {
            let historyContext = ModelContext(container)
            let record = SyncHistoryRecord(eventType: eventType, triggeredBy: triggeredBy, startTime: syncStartTime)
            record.endTime = .now
            record.totalRemote = result.totalRemote
            record.newImported = result.newBooksImported
            record.progressUpdated = result.progressUpdated
            record.statusUpdated = result.statusUpdated
            record.ownerConfirmationCount = result.ownerConfirmationCount
            record.booksArchived = result.booksArchived
            record.booksEnriched = result.booksEnriched
            record.errorMessage = result.error
            historyContext.insert(record)
            try? historyContext.save()
        }

        // 使用 background context，减少对主线程 UI 的影响
        let modelContext = ModelContext(container)
        modelContext.autosaveEnabled = false

        let provider = weReadService
        let generation = provider.authorizationGeneration
        let isCurrent: @Sendable () -> Bool = { provider.authorizationGeneration == generation && !Task.isCancelled }
        func interrupted() -> SyncResult {
            result.error = Task.isCancelled ? "同步已取消" : "微信读书连接已变更，同步已停止"
            return result
        }

        func requestFailed(_ error: Error) -> SyncResult {
            guard isCurrent(), !(error is CancellationError) else { return interrupted() }
            if let error = error as? WeReadError, error.requiresLogin {
                result.requiresLogin = true
                result.error = "登录已过期，请重新连接微信读书"
            } else {
                result.error = "同步失败：\(error.localizedDescription)"
            }
            return result
        }

        // 1. 检查连接状态
        let p1 = SyncProgress(current: 0, total: 0, phase: "检查登录")
        onProgress?(p1)
        runControl.setProgress(p1)
        guard await weReadService.isConnected() else {
            result.error = "未连接微信读书"
            result.requiresLogin = true
            return result
        }

        // 2. 尝试续期（仅 Web 模式需要，Skill 模式无需此步骤）
        if let webProvider = weReadService as? WeReadService {
            do {
                _ = try await webProvider.renewCookie()
            } catch {
                AppLogger.warning("Cookie renewal error: \(error), trying anyway", category: "WeReadSync")
            }
        }

        guard isCurrent() else { return interrupted() }

        let owner: WeReadLibraryOwner
        do { owner = try await provider.resolveLibraryOwner() }
        catch { return requestFailed(error) }
        guard isCurrent() else { return interrupted() }

        // Capture remote identities already known locally before the shelf request.
        // If one is deleted while that request is in flight, do not resurrect it as a new import.
        let preflightWeReadBookIDs: Set<String>
        let preflightOwnedRecords: Set<PersistentIdentifier>
        do {
            let descriptor = FetchDescriptor<Book>(
                predicate: #Predicate { $0.wereadBookId != nil }
            )
            let local = try modelContext.fetch(descriptor)
            preflightWeReadBookIDs = Set(local.filter {
                owner.contains($0.wereadConnectionID)
            }.compactMap(\.wereadBookId))
            preflightOwnedRecords = Set(local.filter {
                owner.id != nil && owner.contains($0.wereadConnectionID)
            }.map(\.persistentModelID))
        } catch {
            result.error = "读取本地数据失败: \(error.localizedDescription)"
            return result
        }

        // 3. 拉取微信读书书架
        let p3 = SyncProgress(current: 0, total: 0, phase: "拉取书架")
        onProgress?(p3)
        runControl.setProgress(p3)
        let shelf: WeReadShelfSnapshot
        do {
            shelf = try await weReadService.fetchShelfSnapshot()
        } catch {
            return requestFailed(error)
        }

        guard isCurrent() else { return interrupted() }
        let remoteBooks = shelf.items
        result.totalRemote = remoteBooks.count

        // 4. 获取本地已有的微信读书书籍
        let localWeReadBooks: [Book]
        do {
            let descriptor = FetchDescriptor<Book>(
                predicate: #Predicate { $0.wereadBookId != nil }
            )
            localWeReadBooks = try modelContext.fetch(descriptor)
        } catch {
            result.error = "读取本地数据失败: \(error.localizedDescription)"
            return result
        }

        // 公共书号不能证明读者归属。旧版无连接信息的书保留原样。
        let eligibleRecords = localWeReadBooks.filter {
            owner.contains($0.wereadConnectionID)
        }
        for book in eligibleRecords where book.wereadConnectionID != owner.id {
            book.wereadConnectionID = owner.id
        }
        let localBookMap = Dictionary(grouping: eligibleRecords, by: \.wereadBookId)
        let unresolvedIDs = Set(localWeReadBooks.filter {
            owner.requiresConfirmation(for: $0.wereadConnectionID)
        }.compactMap(\.wereadBookId))

        // 5. 获取或创建"微信读书"标签和书架
        let wereadTag: Tag
        let wereadShelf: Bookshelf
        do {
            wereadTag = try findOrCreateTag(name: "微信读书", modelContext: modelContext)
            wereadShelf = try findOrCreateBookshelf(name: "微信读书", icon: "iphone", modelContext: modelContext)
        } catch {
            result.error = "创建标签/书架失败"
            return result
        }

        // 6. 批量处理（减少 MainActor 切换次数，避免卡顿）
        let totalRemoteCount = remoteBooks.count
        let p6 = SyncProgress(current: 0, total: totalRemoteCount, phase: "处理书籍")
        onProgress?(p6)
        runControl.setProgress(p6)

        // 分离已存在和需要匹配的书
        var existingItems: [(Book, WeReadImportItem)] = []
        var unmatchedItems: [WeReadImportItem] = []
        for item in remoteBooks {
            let candidates = (localBookMap[item.id] ?? []).filter(item.matchesBoundMedium)
            if let existingBook = candidates.first {
                guard candidates.count == 1, !existingBook.isArchived else { continue }
                existingItems.append((existingBook, item))
            } else if unresolvedIDs.contains(item.id) {
                result.ownerConfirmationIDs.insert(item.id)
            } else if preflightWeReadBookIDs.contains(item.id) {
                // The user or CloudKit deleted this known record while the shelf request waited.
                continue
            } else {
                unmatchedItems.append(item)
            }
        }

        // 6a. 批量更新已存在的书
        var progressCount = 0
        var statusCount = 0
        for (book, item) in existingItems {
            // 同步用户导入标识（老数据补全）
            // 优先用 type 字段，兜底用 CB_ 前缀
            if !book.isWereadUserImported {
                if item.isUserImported || item.id.hasPrefix("CB_") {
                    book.isWereadUserImported = true
                }
            }
            // 补充书架/标签（仅缺失时）
            if book.bookshelf == nil {
                book.bookshelf = wereadShelf
            }
            if book.tags?.contains(where: { $0.name == "微信读书" }) != true {
                var tags = book.tags ?? []
                tags.append(wereadTag)
                book.tags = tags
            }
            // 更新进度（有不同就更新，防止0值覆盖）
            if item.progress != book.wereadProgress && item.progress > 0 {
                book.wereadProgress = item.progress
                progressCount += 1
            }
            // 更新阅读时长（有不同就更新，防止0值覆盖，使用容差避免浮点精度问题）
            let newHours = item.readingHours
            if abs(newHours - book.wereadReadingHours) > 0.001 && newHours > 0 {
                book.wereadReadingHours = newHours
            }
            // 补充价格（仅空时填充）
            if (book.price == nil || book.price!.isEmpty), let p = item.price, p > 0, p.isFinite {
                book.price = "¥\(String(format: "%.2f", p))"
            }
            // 补充出版时间（仅空时填充）
            if book.publishDate == nil, let pt = item.publishTime, !pt.isEmpty {
                book.publishDate = Self.parsePublishDate(pt)
            }
            // 补充加入时间
            if let addedTime = item.addedTime, book.addedDate > addedTime {
                book.addedDate = addedTime
            }
            // 状态更新
            if item.isFinished && book.status != .finished && book.status != .dropped {
                book.status = .finished
                book.statusChangedDate = Date()
                if book.finishedDate == nil {
                    book.finishedDate = item.finishedTime ?? Date()
                }
                statusCount += 1
            } else if !item.isFinished && item.progress > 0 &&
                      (book.status == .idle || book.status == .wishlist) {
                book.status = .reading
                book.statusChangedDate = Date()
                statusCount += 1
            }
        }
        let existingResults = (progressCount, statusCount)
        result.progressUpdated = existingResults.0
        result.statusUpdated = existingResults.1

        let p6a = SyncProgress(current: existingItems.count, total: totalRemoteCount, phase: "处理书籍")
        onProgress?(p6a)
        runControl.setProgress(p6a)

        var addedBooks: [Book] = []
        // 6b. 批量匹配未绑定的本地版本。
        let unboundIndex: WeReadUnboundBookIndex?
        do {
            unboundIndex = unmatchedItems.isEmpty ? nil : try WeReadUnboundBookIndex(in: modelContext)
        } catch {
            result.error = "读取本地数据失败: \(error.localizedDescription)"
            return result
        }
        for (index, item) in unmatchedItems.enumerated() {
            guard !Task.isCancelled else { break }
            if index % 20 == 0 {
                let p6b = SyncProgress(current: existingItems.count + index, total: totalRemoteCount, phase: "处理书籍")
                onProgress?(p6b)
                runControl.setProgress(p6b)
            }
            if let existingBook = unboundIndex?.uniqueMatch(for: item) {
                existingBook.wereadBookId = item.id
                existingBook.wereadConnectionID = owner.id
                if existingBook.bookshelf == nil {
                    existingBook.bookshelf = wereadShelf
                }
                if existingBook.tags?.contains(where: { $0.name == "微信读书" }) != true {
                    var tags = existingBook.tags ?? []
                    tags.append(wereadTag)
                    existingBook.tags = tags
                }
                let updated = updateExistingBook(book: existingBook, item: item)
                if updated.progressChanged { result.progressUpdated += 1 }
                if updated.statusChanged { result.statusUpdated += 1 }
            } else {
                let newBook = importNewBook(item: item, tag: wereadTag, shelf: wereadShelf, modelContext: modelContext)
                newBook.wereadConnectionID = owner.id
                addedBooks.append(newBook)
                result.newBooksImported += 1
            }
        }

        // 6c. 删除检测：本地有 wereadBookId 但远程书架中不存在 → 逻辑删除
        let remoteBookIds = Set(remoteBooks.map(\.id))
        var archivedCount = 0
        for book in localWeReadBooks where shelf.isComplete && !Task.isCancelled {
            guard let ownerID = owner.id, book.wereadConnectionID == ownerID,
                  let wid = book.wereadBookId, preflightOwnedRecords.contains(book.persistentModelID) else { continue }
            if !remoteBookIds.contains(wid) && !book.isArchived {
                book.isArchived = true
                archivedCount += 1
            }
        }
        result.booksArchived = archivedCount

        guard isCurrent() else { return interrupted() }
        // 7. 最终保存
        do {
            try modelContext.save()
        } catch {
            result.error = "保存数据失败: \(error.localizedDescription)"
            return result
        }

        // 8. 记录导入历史（仅当有新书导入时）
        if result.newBooksImported > 0 {
            let record = ImportRecord(
                source: "微信读书导入",
                totalCount: result.newBooksImported,
                successCount: result.newBooksImported,
                note: "自动同步"
            )
            modelContext.insert(record)
            try? modelContext.save()
        }

        // 9. 串行执行：封面下载 → 信息补全 → 划线拉取（带进度回调，支持取消）

        // 9a. 封面下载（每 3 本暂停 1 秒）
        let targets = addedBooks.compactMap(WeReadCoverTarget.init)
        for (index, target) in targets.enumerated() {
            guard !Task.isCancelled else { break }
            let progress = SyncProgress(current: index + 1, total: targets.count, phase: "下载封面", detail: target.title)
            onProgress?(progress)
            runControl.setProgress(progress)
            if index > 0 && index % 3 == 0 {
                try? await Task.sleep(for: .seconds(1))
            }
            await target.download(in: container, isCurrent: isCurrent, using: coverDownloader)
        }

        guard isCurrent() else { return interrupted() }
        // 9b. 逐本处理：补全 + 划线（增量：用 notebooks 划线数变化驱动划线重拉，支持取消传播）
        if !Task.isCancelled {
            let bgContext = ModelContext(container)
            bgContext.autosaveEnabled = false

            // 所有微信读书来源的书（不仅是未补全的——老书也要检查划线是否有更新）
            let allDescriptor = FetchDescriptor<Book>(
                predicate: #Predicate<Book> { $0.wereadBookId != nil }
            )
            let allWeReadBooks = ((try? bgContext.fetch(allDescriptor)) ?? []).filter { book in
                book.wereadConnectionID == owner.id && book.wereadBookId.map(remoteBookIds.contains) == true
            }

            if !allWeReadBooks.isEmpty {
                // Skill 用划线计数判断变化，Web 没有计数，每轮只检查一小批。
                let notebookCountMap = (try? await weReadService.fetchNotebookCounts()).flatMap { $0 }

                guard isCurrent() else { return interrupted() }
                let polling = notebookCountMap == nil && provider.usesBookmarkPolling
                let pollingIDs = polling ? Self.bookmarkPollingIDs(in: allWeReadBooks, onShelf: remoteBookIds) : []
                func needsBookmarks(_ book: Book, id: String) -> Bool {
                    if let counts = notebookCountMap {
                        let remoteCount = counts[id] ?? 0
                        return remoteCount != book.wereadBookmarkCount ||
                            (remoteCount > 0 && book.wereadHighlights == nil && book.wereadHighlightsCheckedAt == nil)
                    }
                    return polling ? pollingIDs.contains(id) : book.wereadEnrichedDate == nil
                }

                // 预筛选真正需要处理的书：需补全 或（Skill 模式下）划线数有变化。
                // 无变化的书直接排除，既不发请求也不计入进度，避免发烫和无意义遍历。
                let booksToProcess = allWeReadBooks.filter { book in
                    guard let bookId = book.wereadBookId else { return false }
                    let notebookChanged = needsBookmarks(book, id: bookId)
                    return WeReadEnrichmentPolicy.shouldProcess(
                        isArchived: book.isArchived,
                        hasCompletedWeReadEnrichment: book.wereadEnrichedDate != nil,
                        hasCompletedAIEnrichment: book.lastAIEnrichmentDate != nil,
                        aiIntroductionMissing: BookDraft(book: book).missingFields.contains(.aiIntroduction),
                        notebookChanged: notebookChanged
                    )
                }

                if !booksToProcess.isEmpty {
                    // 一次性拉取书架进度数据（缓存，仅 Web 模式 enrich 需要）
                    var progressMap: [String: WeReadBookProgress]?
                    if let webService = weReadService as? WeReadService {
                        do {
                            let shelfData = try await webService.fetchShelf()
                            var map: [String: WeReadBookProgress] = [:]
                            if let progressList = shelfData.bookProgress {
                                for p in progressList { map[p.bookId] = p }
                            }
                            progressMap = map
                        } catch {
                            AppLogger.warning("预拉取书架进度失败: \(error)", category: "WeReadSync")
                        }
                    }

                    // 只在"做过网络请求的书"之间限速，避免无变化书拖慢整体节奏
                    var madeWeReadNetworkCall = false
                    for (index, book) in booksToProcess.enumerated() {
                        guard isCurrent() else { return interrupted() }
                        let persistentID = book.persistentModelID
                        var shouldStopAfterCurrentBook = false
                        let p9b = SyncProgress(
                            current: index + 1,
                            total: booksToProcess.count,
                            phase: "补全同步",
                            detail: book.title,
                            tokenUsage: result.tokenUsage
                        )
                        onProgress?(p9b)
                        runControl.setProgress(p9b)
                        guard let bookId = book.wereadBookId else { continue }

                        // 并发保护：用独立 context 读取最新归档和补全状态。
                        // 归档是隐私边界；读取失败时也不继续向外部服务发送图书信息。
                        @Sendable func ownedBook(in context: ModelContext) -> Book? {
                            Self.activeBook(for: persistentID, in: context, remoteID: bookId, connection: owner.id)
                        }
                        guard let freshBook = ownedBook(in: ModelContext(container)) else {
                            continue
                        }
                        let needsEnrich = freshBook.wereadEnrichedDate == nil
                        let needsAIIntroduction = freshBook.lastAIEnrichmentDate == nil
                            && BookDraft(book: freshBook).missingFields.contains(.aiIntroduction)

                        let remoteNoteCount = notebookCountMap?[bookId] ?? 0
                        let needsBookmarkFetch = needsBookmarks(freshBook, id: bookId)

                        // 都不需要（并发场景下可能发生）→ 跳过，不限速
                        if !needsEnrich && !needsBookmarkFetch && !needsAIIntroduction { continue }

                        // 限速：只在微信读书补全/划线请求之间间隔 2 秒；纯 AI 补全不另外等待。
                        if WeReadEnrichmentPolicy.shouldDelayBeforeBook(
                            hasPreviousWeReadNetworkCall: madeWeReadNetworkCall,
                            needsWeReadEnrichment: needsEnrich,
                            needsBookmarkFetch: needsBookmarkFetch
                        ) {
                            try? await Task.sleep(for: .seconds(2))
                            guard isCurrent() else { return interrupted() }
                        }
                        if needsEnrich || needsBookmarkFetch {
                            madeWeReadNetworkCall = true
                        }

                        // (1) 补全书籍信息（仅未补全的书）
                        var enrichSucceeded = false
                        if needsEnrich {
                            do {
                                let enrichResult: WeReadEnrichResult
                                if let webService = weReadService as? WeReadService, let map = progressMap {
                                    enrichResult = try await webService.enrichBook(bookId: bookId, cachedProgress: map)
                                } else {
                                    enrichResult = try await weReadService.enrichBook(bookId: bookId)
                                }
                                guard isCurrent() else { return interrupted() }
                                guard try Self.commitWeReadMetadata(
                                    enrichResult,
                                    to: persistentID,
                                    in: container, remoteID: bookId, connection: owner.id
                                ) else { continue }
                                enrichSucceeded = enrichResult.isComplete
                            } catch {
                                AppLogger.warning("微信读书补全失败 (\(book.title)): \(error)", category: "WeReadSync")
                            }

                        }

                        // 微信补全期间可能被用户或 CloudKit 归档；AI 调用前必须读取最新快照。
                        guard isCurrent() else { return interrupted() }
                        guard let aiBook = ownedBook(in: ModelContext(container)) else { continue }
                        let aiDraft = BookDraft(book: aiBook)

                        // (1b) 统一补全：平台书只生成 AI简介；用户导入书走完整来源链与 AI 兜底。
                        let isUserImported = aiBook.isWereadUserImported || bookId.hasPrefix("CB_")
                        if aiBook.lastAIEnrichmentDate == nil, let mode = WeReadEnrichmentPolicy.mode(
                            isUserImported: isUserImported,
                            needsWeReadEnrichment: needsEnrich,
                            aiIntroductionMissing: aiDraft.missingFields.contains(.aiIntroduction)
                        ) {
                            let outcome = await EnrichmentRequestEligibility.$current.withValue({
                                guard isCurrent(), let current = ownedBook(in: ModelContext(container)) else { return false }
                                return BookDraft(book: current).hasSameBookIdentity(as: aiDraft)
                            }) {
                                await enrichmentCoordinator.enrich(aiDraft, mode: mode, localAuthorDescription: nil)
                            }
                            guard isCurrent() else { return interrupted() }
                            if outcome.aiStatus != .notAttempted {
                                result.tokenUsage.add(outcome.tokenUsage)
                            }
                            if ownedBook(in: ModelContext(container)) != nil {
                                let committed = try? EnrichmentBookPersistence.commitWeRead(
                                    outcome, to: persistentID, in: container
                                )
                                if committed?.changedFields.isEmpty == false && !enrichSucceeded {
                                    result.booksEnriched += 1
                                }
                            }
                            if AIEnrichmentAttemptPolicy.shouldStopBatch(for: outcome.aiStatus) {
                                result.aiStopReason = "AI 智能补全已中止：\(outcome.aiStatus.displayText)"
                                shouldStopAfterCurrentBook = true
                            }
                            let tokenProgress = SyncProgress(
                                current: index + 1,
                                total: booksToProcess.count,
                                phase: "补全同步",
                                detail: book.title,
                                tokenUsage: result.tokenUsage
                            )
                            onProgress?(tokenProgress)
                            runControl.setProgress(tokenProgress)
                        }

                        // (2) 拉取划线（仅当划线数有变化 / 首次补全）
                        guard !Task.isCancelled else { break }
                        // AI 调研可能持续较久，划线请求前再次执行归档隐私闸门。
                        var fetchedBookmarks: [WeReadBookmark]?
                        var bookmarkFetchSucceeded = false
                        if needsBookmarkFetch {
                            guard ownedBook(in: ModelContext(container)) != nil else {
                                if shouldStopAfterCurrentBook { break }
                                continue
                            }
                            do {
                                fetchedBookmarks = try await weReadService.fetchBookmarks(bookId: bookId)
                                bookmarkFetchSucceeded = true
                            } catch {
                                AppLogger.warning("拉取划线失败 (\(book.title)): \(error)", category: "WeReadSync")
                                // 失败不更新 count，下次 sync 重试
                            }
                        }

                        // 所有异步请求完成后重新读取，归档/删除时不写回任何在途结果。
                        guard isCurrent() else { return interrupted() }
                        let finalContext = ModelContext(container)
                        finalContext.autosaveEnabled = false
                        guard let finalBook = ownedBook(in: finalContext) else {
                            if shouldStopAfterCurrentBook { break }
                            continue
                        }
                        if bookmarkFetchSucceeded || (polling && needsBookmarkFetch) {
                            finalBook.wereadHighlightsCheckedAt = .now
                        }
                        if bookmarkFetchSucceeded {
                            if let fetchedBookmarks {
                                finalBook.wereadHighlights = fetchedBookmarks.isEmpty
                                    ? nil : Self.formatBookmarksStatic(fetchedBookmarks)
                            }
                            if notebookCountMap != nil {
                                finalBook.wereadBookmarkCount = remoteNoteCount
                            }
                        }

                        // (3) 仅当补全成功时标记已完成（失败的书下次 sync 会重试）
                        if enrichSucceeded {
                            finalBook.wereadEnrichedDate = Date()
                            result.booksEnriched += 1
                        }

                        try? finalContext.save()
                        if shouldStopAfterCurrentBook { break }
                    }
                }
            }
        }

        guard isCurrent() else { return interrupted() }
        // 12. 记录同步时间
        if Self.shouldRecordSyncCompletion(for: result) {
            recordCompletion(container, Date())
        }

        return result
    }

    private static func bookmarkPollingIDs(in books: [Book], onShelf: Set<String>) -> Set<String> {
        let cutoff = Date.now.addingTimeInterval(-syncInterval)
        let due = books.filter { book in
            guard !book.isArchived, let id = book.wereadBookId, onShelf.contains(id) else { return false }
            return (book.wereadHighlightsCheckedAt ?? .distantPast) < cutoff
        }.sorted { left, right in
            let lhs = left.wereadHighlightsCheckedAt ?? .distantPast
            let rhs = right.wereadHighlightsCheckedAt ?? .distantPast
            return lhs == rhs ? (left.wereadBookId ?? "") < (right.wereadBookId ?? "") : lhs < rhs
        }
        return Set(due.prefix(8).compactMap(\.wereadBookId))
    }

    private static func isArchived(bookId: String, in container: ModelContainer) -> Bool {
        let context = ModelContext(container)
        var descriptor = FetchDescriptor<Book>(
            predicate: #Predicate { $0.wereadBookId == bookId }
        )
        descriptor.fetchLimit = 1
        guard let book = try? context.fetch(descriptor).first else {
            return true
        }
        return book.isArchived
    }

    private static func commitWeReadMetadata(
        _ result: WeReadEnrichResult,
        to id: PersistentIdentifier,
        in container: ModelContainer,
        remoteID: String, connection: UUID?
    ) throws -> Bool {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        guard let book = activeBook(for: id, in: context, remoteID: remoteID, connection: connection) else { return false }
        result.applyToBook(book)
        try context.save()
        return true
    }

    private static func activeBook(
        for id: PersistentIdentifier,
        in context: ModelContext, remoteID: String, connection: UUID?
    ) -> Book? {
        var descriptor = FetchDescriptor<Book>(
            predicate: #Predicate { $0.persistentModelID == id }
        )
        descriptor.fetchLimit = 1
        guard let book = try? context.fetch(descriptor).first,
              !book.isArchived, book.wereadBookId == remoteID, book.wereadConnectionID == connection else {
            return nil
        }
        return book
    }

    // MARK: - Update Existing Book

    private struct UpdateResult {
        var progressChanged = false
        var statusChanged = false
    }

    private func updateExistingBook(book: Book, item: WeReadImportItem) -> UpdateResult {
        var result = UpdateResult()

        // 同步用户导入标识（老数据补全）— 用 type 字段或 CB_ 前缀
        if !book.isWereadUserImported {
            if item.isUserImported || item.id.hasPrefix("CB_") {
                book.isWereadUserImported = true
            }
        }

        // 更新进度（有不同就更新，防止0值覆盖）
        if item.progress != book.wereadProgress && item.progress > 0 {
            book.wereadProgress = item.progress
            result.progressChanged = true
        }
        // 更新阅读时长（有不同就更新，防止0值覆盖，使用容差避免浮点精度问题）
        let newHours = item.readingHours
        if abs(newHours - book.wereadReadingHours) > 0.001 && newHours > 0 {
            book.wereadReadingHours = newHours
        }

        // 补充价格（仅空时填充）
        if (book.price == nil || book.price!.isEmpty), let p = item.price, p > 0, p.isFinite {
            book.price = "¥\(String(format: "%.2f", p))"
        }
        // 补充出版时间（仅空时填充）
        if book.publishDate == nil, let pt = item.publishTime, !pt.isEmpty {
            book.publishDate = Self.parsePublishDate(pt)
        }

        // 补充加入时间（如果本地是默认的当前时间、远端有真实时间）
        if let addedTime = item.addedTime, book.addedDate > addedTime {
            book.addedDate = addedTime
        }

        // 状态更新逻辑：
        // - 微信读书标记"已读完" → 本地也标记已读（除非用户已手动设为弃读）
        // - 微信读书有进度但本地还是"闲置/想读" → 更新为"正在读"
        if item.isFinished && book.status != .finished && book.status != .dropped {
            book.status = .finished
            book.statusChangedDate = Date()
            if book.finishedDate == nil {
                book.finishedDate = item.finishedTime ?? Date()
            }
            result.statusChanged = true
        } else if !item.isFinished && item.progress > 0 &&
                  (book.status == .idle || book.status == .wishlist) {
            book.status = .reading
            book.statusChangedDate = Date()
            result.statusChanged = true
        }

        return result
    }

    // MARK: - Import New Book

    private func importNewBook(
        item: WeReadImportItem,
        tag: Tag,
        shelf: Bookshelf,
        modelContext: ModelContext
    ) -> Book {
        let book = Book(
            title: item.title,
            author: item.author,
            translator: item.translator,
            isbn: item.isbn,
            publisher: item.publisher,
            bookType: item.bookType,
            bookDescription: item.intro,
            coverImageURL: item.cover
        )

        book.wereadBookId = item.id
        book.wereadProgress = item.progress
        book.wereadReadingHours = item.readingHours
        book.addSource = .wereadImported
        book.isWereadUserImported = item.isUserImported || item.id.hasPrefix("CB_")

        // 价格
        if let p = item.price, p > 0, p.isFinite {
            book.price = "¥\(String(format: "%.2f", p))"
        }
        // 出版时间
        if let pt = item.publishTime, !pt.isEmpty {
            book.publishDate = Self.parsePublishDate(pt)
        }

        // 加入时间：优先微信读书的加入书架时间
        if let addedTime = item.addedTime {
            book.addedDate = addedTime
        }

        // 阅读状态
        if item.isFinished {
            book.status = .finished
            book.finishedDate = item.finishedTime ?? Date()
        } else if item.progress > 0 || item.readingTime > 0 || item.ttsTime > 0 {
            book.status = .reading
        } else {
            book.status = .idle
        }
        book.statusChangedDate = Date()

        // 书架
        book.bookshelf = shelf

        // 标签
        var bookTags: [Tag] = [tag]
        if let category = item.category, !category.isEmpty {
            if let categoryTag = try? findOrCreateTag(name: category, modelContext: modelContext) {
                bookTags.append(categoryTag)
            }
        }
        book.tags = bookTags

        modelContext.insert(book)
        return book
    }

    // MARK: - Helpers

    /// 解析出版日期字符串（微信读书格式如 "2020-01" 或 "2020-01-15" 或 "2020"）
    static func parsePublishDate(_ dateString: String) -> Date? {
        PublicationDateParser.parse(dateString)
    }

    /// 将划线列表格式化为可读文本（static 版本，供 Task.detached 调用）
    static func formatBookmarksStatic(_ bookmarks: [WeReadBookmark]) -> String {
        var sections: [String: [String]] = [:]
        var noChapter: [String] = []

        for bm in bookmarks {
            guard let text = bm.markText, !text.isEmpty else { continue }
            if let chapter = bm.chapterName, !chapter.isEmpty {
                sections[chapter, default: []].append(text)
            } else {
                noChapter.append(text)
            }
        }

        var lines: [String] = []

        for (chapter, texts) in sections.sorted(by: { $0.key < $1.key }) {
            lines.append("## \(chapter)")
            for text in texts {
                lines.append("· \(text)")
            }
            lines.append("")
        }

        if !noChapter.isEmpty {
            for text in noChapter {
                lines.append("· \(text)")
            }
            lines.append("")
        }

        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 将划线列表格式化为可读文本（实例方法，委托给 static 版本）
    nonisolated private func formatBookmarks(_ bookmarks: [WeReadBookmark]) -> String {
        Self.formatBookmarksStatic(bookmarks)
    }


    /// 查找或创建标签（委托给 BookService）
    nonisolated private func findOrCreateTag(name: String, modelContext: ModelContext) throws -> Tag {
        try BookService.findOrCreateTag(name: name, modelContext: modelContext)
    }

    /// 查找或创建书架（委托给 BookService）
    nonisolated private func findOrCreateBookshelf(name: String, icon: String, modelContext: ModelContext) throws -> Bookshelf {
        try BookService.findOrCreateBookshelf(name: name, icon: icon, modelContext: modelContext)
    }
}
