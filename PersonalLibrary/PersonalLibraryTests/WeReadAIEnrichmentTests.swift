import Foundation
import os
import SwiftData
import Testing
@testable import PersonalLibrary

@Suite("WeRead AI Enrichment Tests")
struct WeReadAIEnrichmentTests {
    @MainActor
    @Test("原设备验证旧 Skill Key 后迁移随机连接归属，换设备换登录方式仍沿用")
    func originalCredentialMigratesLegacyOwnerForRestoredCopies() async throws {
        let container = try makeContainer()
        let oldID = UUID()
        let otherID = UUID()
        let context = ModelContext(container)
        for id in [oldID, otherID] {
            let book = Book(title: "旧版书", author: "作者", bookType: .ebook)
            book.wereadConnectionID = id
            book.wereadBookId = "shared"
            book.wereadProgress = id == oldID ? 75 : 25
            context.insert(book)
        }
        try context.save()
        let device = CredentialStorageFixture()
        device.stored.withLock { $0 = #"{"connectionID":"\#(oldID.uuidString)","credential":"wrk-old"}"# }
        let transport = WeReadMetadataHTTP()
        let skill = WeReadSkillProvider(httpClient: transport, session: device.launch())
        let sync = WeReadSyncService(provider: skill, enrichmentCoordinator: StatusBookEnricher(status: .notAttempted))
        let migrated = await sync.sync(container: container, skipLockCheck: true)
        #expect(migrated.error == nil && migrated.newBooksImported == 0 && migrated.ownerConfirmationCount == 0)
        let stable = try await skill.resolveLibraryOwner()
        let saved = try ModelContext(container).fetch(FetchDescriptor<Book>())
        #expect(saved.count == 2)
        #expect(saved.first { $0.wereadConnectionID == stable.id }?.wereadProgress == 75)
        #expect(saved.first { $0.wereadConnectionID == otherID }?.wereadProgress == 25)

        let items = try await skill.fetchAllBooks()
        await skill.disconnect()
        let replacement = WeReadSkillProvider(httpClient: transport, session: device.launch())
        try await replacement.setApiKey("wrk-new")
        let relogin = WeReadImportSession(provider: replacement, service: WeReadService())
        #expect(try await relogin.importBooks(items, in: context).skipped == 1)
        let web = WeReadService(session: CredentialStorageFixture().launch(key: KeychainService.wereadCookieKey))
        try await web.setCookies("wr_vid=100; wr_skey=other-device")
        #expect(try await WeReadImportSession(provider: web, service: web).importBooks(items, in: context).skipped == 1)
    }

    @MainActor
    @Test("Skill 返回不明确的读者信息时保留书库，可用同一凭据重试")
    func missingReaderIdentityIsRetryable() async throws {
        let context = ModelContext(try makeContainer())
        let transport = WeReadMetadataHTTP()
        let skill = WeReadSkillProvider(httpClient: transport, session: CredentialStorageFixture().launch())
        try await skill.setApiKey("wrk-reader")
        let action = WeReadImportSession(provider: skill, service: WeReadService())
        let items = [WeReadImportItem(id: "shared", title: "旧版书", author: "作者")]
        for response in ["{}", #"{"userVid":true}"#, #"{"userVid":0}"#, #"{"userVid":"invalid"}"#] {
            await transport.setProfile(response)
            do {
                _ = try await action.importBooks(items, in: context)
                Issue.record("未核实身份时不应开始导入")
            } catch WeReadError.readerIdentityUnavailable {}
            #expect(try context.fetchCount(FetchDescriptor<Book>()) == 0)
        }
        await transport.setProfile(#"{"userVid":"100"}"#)
        #expect(try await action.importBooks(items, in: context).imported == 1)
    }

    @MainActor
    @Test("未经本机旧凭据核实的书号需人工确认，只有明确另存才新增副本")
    func restoredUnverifiedOwnerRequiresExplicitIndependentCopy() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let legacy = Book(title: "旧书", author: "旧作者", bookType: .ebook)
        let oldID = UUID()
        legacy.wereadBookId = "shared"
        legacy.wereadConnectionID = oldID
        legacy.wereadHighlights = "旧读者的划线"
        context.insert(legacy)
        try context.save()
        let web = WeReadService(httpClient: WeReadMetadataHTTP(),
                                session: CredentialStorageFixture().launch(key: KeychainService.wereadCookieKey))
        try await web.setCookies("wr_vid=100; wr_skey=new")
        let session = WeReadImportSession(provider: web, service: web)
        let shelf = try await session.loadBooks()
        let sync = WeReadSyncService(provider: web, enrichmentCoordinator: StatusBookEnricher(status: .notAttempted))
        let automatic = await sync.sync(container: container, skipLockCheck: true)
        #expect(automatic.newBooksImported == 0)
        #expect(automatic.ownerConfirmationCount == 1)
        let history = try #require(try ModelContext(container).fetch(FetchDescriptor<SyncHistoryRecord>()).first)
        #expect(history.ownerConfirmationCount == 1 && history.summary.contains("待确认"))
        let pending = try await session.importBooks(shelf, in: context)
        #expect(pending.imported == 0)
        #expect(pending.ownerConfirmationIDs == ["shared"])
        let confirmed = try await session.importBooks(shelf, in: context, separateCopyIDs: pending.ownerConfirmationIDs)
        #expect(confirmed.imported == 1)
        #expect(try await session.importBooks(shelf, in: context).skipped == 1)
        let saved = try ModelContext(container).fetch(FetchDescriptor<Book>())
        #expect(saved.count == 2)
        #expect(saved.first { $0.wereadConnectionID == oldID }?.wereadHighlights == "旧读者的划线")
        #expect(saved.first { $0.wereadConnectionID != oldID }?.wereadHighlights == nil)
    }

    @MainActor
    @Test("导入时独立计算阅读和听书时长，负值不抵消有效数据")
    func importedDurationUsesNonnegativeComponents() async throws {
        let context = ModelContext(try makeContainer())
        let items = [
            WeReadImportItem(id: "duration", title: "时长", author: "作者", readingTime: -3600, ttsTime: 7200),
            WeReadImportItem(id: "long", title: "累计时长", author: "作者", readingTime: .max, ttsTime: .max)
        ]
        let session = WeReadImportSession(provider: MockWeReadDataSource(), service: WeReadService())
        _ = try await session.importBooks(items, in: context)
        let records = try context.fetch(FetchDescriptor<Book>())
        #expect(records.first { $0.wereadBookId == "duration" }?.wereadReadingHours == 2)
        let long = try #require(records.first { $0.wereadBookId == "long" })
        #expect(long.wereadReadingHours.isFinite && long.wereadReadingHours > 0)
    }

    @Test("手选导入的全选和取消全选仅作用于当前筛选")
    func bulkSelectionUsesDisplayedMedium() {
        var items = [
            WeReadImportItem(id: "text", title: "电子", author: "作者", bookType: .ebook),
            WeReadImportItem(id: "audio", title: "有声", author: "作者", bookType: .audiobook)
        ]
        WeReadImportView.BookTypeFilter.all.setSelection(false, in: &items)
        WeReadImportView.BookTypeFilter.audiobook.setSelection(true, in: &items)
        #expect(items.filter(\.isSelected).map(\.id) == ["audio"])
        WeReadImportView.BookTypeFilter.ebook.setSelection(true, in: &items)
        WeReadImportView.BookTypeFilter.audiobook.setSelection(false, in: &items)
        #expect(items.filter(\.isSelected).map(\.id) == ["text"])
    }

    @MainActor
    @Test("恢复书库后同一微信读者可续用记录，不同读者仍分别保留进度")
    func verifiedReaderSurvivesFreshCredentialStorage() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        func login(_ id: String, token: String) async throws -> WeReadService {
            let web = WeReadService(session: CredentialStorageFixture().launch(key: KeychainService.wereadCookieKey))
            try await web.setCookies("wr_vid=" + id + "; wr_skey=" + token)
            return web
        }
        let first = try await login("100", token: "first")
        let restored = try await login("100", token: "second")
        let other = try await login("200", token: "third")
        let items = [WeReadImportItem(id: "shared", title: "同书", author: "同作者")]
        #expect(try await first.importBooks(items, modelContext: context).imported == 1)
        #expect(try await restored.importBooks(items, modelContext: context).skipped == 1)
        #expect(try await other.importBooks(items, modelContext: context).imported == 1)
        #expect(try context.fetchCount(FetchDescriptor<Book>()) == 2)
    }

    @MainActor
    @Test("书架未知载体沿用详情核实的有声书，重复手选和下一次同步均命中原书")
    func unspecifiedShelfTypeRetainsVerifiedAudioEdition() async throws {
        let container = try makeContainer()
        let owner = UUID()
        let provider = MockWeReadDataSource(generation: { owner })
        func shelf(_ progress: Int) throws -> WeReadShelfSnapshot {
            try WeReadShelfSnapshot(response: [
                "books": [["bookId": "audio", "title": "有声版", "author": "作者"]],
                "bookProgress": [["bookId": "audio", "progress": progress]]
            ])
        }
        var detail = WeReadEnrichResult()
        detail.bookType = .audiobook
        await provider.setEnrichResults(["audio": detail])
        await provider.setShelf(try shelf(2))
        let sync = WeReadSyncService(provider: provider, enrichmentCoordinator: StatusBookEnricher(status: .notAttempted))
        #expect(await sync.sync(container: container, skipLockCheck: true).newBooksImported == 1)
        let updated = try shelf(56)
        await provider.setShelf(updated)
        #expect(await sync.sync(container: container, skipLockCheck: true).progressUpdated == 1)
        let context = ModelContext(container)
        let result = try await WeReadImportSession(provider: provider, service: WeReadService())
            .importBooks(updated.items, in: context)
        #expect(result.skipped == 1)
        let saved = try context.fetch(FetchDescriptor<Book>())
        #expect(saved.count == 1)
        #expect(saved.first?.bookType == .audiobook)
        #expect(saved.first?.wereadProgress == 56)
    }

    @Test("微信出版日期与书库共用公历日")
    func publicationDateKeepsCalendarDay() {
        for value in ["2024", "2024-03", "2024-03-17", "2024年3月17日"] {
            #expect(WeReadSyncService.parsePublishDate(value) == PublicationDateParser.parse(value))
        }
    }

    @MainActor
    @Test("微信未关联电子版本按等价 ISBN 匹配，有歧义时保留独立记录")
    func unboundEditionMatchesEquivalentISBN() async throws {
        let context = ModelContext(try makeContainer())
        let original = Book(title: "本地标题", author: "作者", isbn: "0-306-40615-2", bookType: .ebook)
        context.insert(original)
        try context.save()
        let item = WeReadImportItem(id: "edition", title: "远端标题", author: "作者", isbn: "9780306406157")
        let session = WeReadImportSession(provider: MockWeReadDataSource(), service: WeReadService())
        #expect(try await session.importBooks([item], in: context).skipped == 1)
        context.insert(Book(title: "另一本", author: "作者", isbn: "9780306406157", bookType: .ebook))
        try context.save()
        #expect(try await session.importBooks([item], in: context).imported == 1)
    }

    @Test("取消入口能终止由同步服务自身启动的核心任务")
    func cancellationStopsRegisteredCoreTaskWithoutGlobalState() async throws {
        let container = try makeContainer()
        let provider = CancellationProbeWeReadDataSource()
        let runControl = WeReadSyncService.RunControl()
        let service = WeReadSyncService(
            provider: provider,
            enrichmentCoordinator: StatusBookEnricher(status: .notAttempted),
            runControl: runControl
        )

        let syncTask = Task { await service.sync(container: container) }
        await provider.waitUntilFetchStarts()
        await service.cancelCurrentSync()
        let result = await syncTask.value

        #expect(await provider.fetchWasCancelled)
        #expect(result.error == "同步已取消")
        #expect(!result.requiresLogin)
        #expect(!runControl.isSyncing)
    }

    @Test("微信平台书只生成 AI简介，用户导入书走完整补全")
    func choosesModeByBookOrigin() {
        #expect(WeReadEnrichmentPolicy.mode(
            isUserImported: false,
            needsWeReadEnrichment: false,
            aiIntroductionMissing: true
        ) == .aiIntroductionOnly)
        #expect(WeReadEnrichmentPolicy.mode(
            isUserImported: true,
            needsWeReadEnrichment: false,
            aiIntroductionMissing: true
        ) == .full)
        #expect(WeReadEnrichmentPolicy.mode(
            isUserImported: false,
            needsWeReadEnrichment: false,
            aiIntroductionMissing: false
        ) == nil)
    }

    @Test("历史微信书普通补全已完成但 AI简介为空时仍进入处理队列")
    func historicalBookStillQueuesMissingAIIntroduction() {
        #expect(WeReadEnrichmentPolicy.shouldProcess(
            hasCompletedWeReadEnrichment: true,
            hasCompletedAIEnrichment: false,
            aiIntroductionMissing: true,
            notebookChanged: false
        ))

        #expect(!WeReadEnrichmentPolicy.shouldProcess(
            hasCompletedWeReadEnrichment: true,
            hasCompletedAIEnrichment: true,
            aiIntroductionMissing: false,
            notebookChanged: false
        ))
    }

    @Test("微信同步只在相邻的微信网络请求之间限速")
    func throttlesOnlyWeReadNetworkCalls() {
        #expect(WeReadEnrichmentPolicy.shouldDelayBeforeBook(
            hasPreviousWeReadNetworkCall: true,
            needsWeReadEnrichment: true,
            needsBookmarkFetch: false
        ))
        #expect(WeReadEnrichmentPolicy.shouldDelayBeforeBook(
            hasPreviousWeReadNetworkCall: true,
            needsWeReadEnrichment: false,
            needsBookmarkFetch: true
        ))
        #expect(!WeReadEnrichmentPolicy.shouldDelayBeforeBook(
            hasPreviousWeReadNetworkCall: true,
            needsWeReadEnrichment: false,
            needsBookmarkFetch: false
        ))
        #expect(!WeReadEnrichmentPolicy.shouldDelayBeforeBook(
            hasPreviousWeReadNetworkCall: false,
            needsWeReadEnrichment: true,
            needsBookmarkFetch: true
        ))
    }

    @Test("AI 已调用但平台未返回 usage 时仍显示 Token 为未知")
    func displaysUnknownTokenUsageOnlyAfterAnAIAttempt() {
        #expect(WeReadEnrichmentPolicy.shouldDisplayTokenUsage(.unknown))
        #expect(!WeReadEnrichmentPolicy.shouldDisplayTokenUsage(.accumulator))
    }

    @Test("尚未调用 AI 的微信同步进度不显示 Token")
    func initialSyncProgressHasNoTokenSample() {
        let progress = WeReadSyncService.SyncProgress(
            current: 0,
            total: 1,
            phase: "检查登录"
        )

        #expect(!WeReadEnrichmentPolicy.shouldDisplayTokenUsage(progress.tokenUsage))
    }

    @Test("远端删除最后一条划线时清除同步内容并原样保留手记")
    func deletingRemoteHighlightsPreservesNotes() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let book = Book(title: "旧书", author: "作者", bookType: .ebook)
        book.wereadBookId = "legacy"
        book.notes = "【微信读书划线】\n旧版备注和个人补记，不可自动拆分"
        book.wereadHighlights = "远端旧划线"
        book.wereadBookmarkCount = 1
        book.wereadEnrichedDate = .now
        context.insert(book)
        try context.save()
        let provider = MockWeReadDataSource()
        await provider.setBooks([WeReadImportItem(id: "legacy", title: "旧书", author: "作者")])
        await provider.setNotebookCounts(["legacy": 0])
        let sync = WeReadSyncService(provider: provider, enrichmentCoordinator: StatusBookEnricher(status: .notAttempted))
        _ = await sync.sync(container: container, skipLockCheck: true)
        let saved = try #require(try ModelContext(container).fetch(FetchDescriptor<Book>()).first)
        #expect(saved.wereadHighlights == nil)
        #expect(saved.wereadBookmarkCount == 0)
        #expect(saved.notes == book.notes)
    }

    @Test("同步保持远端 ID 与载体的对应关系")
    func syncKeepsDigitalEditionsSeparate() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let bound = Book(title: "同名书", author: "作者", isbn: "123", bookType: .ebook)
        bound.wereadBookId = "previous"
        context.insert(bound)
        let audio = Book(title: "听书", author: "作者", isbn: "456", bookType: .audiobook)
        context.insert(audio)
        try context.save()

        let provider = MockWeReadDataSource()
        await provider.setBooks([
            WeReadImportItem(id: "previous", title: "同名书", author: "作者", isbn: "123"),
            WeReadImportItem(id: "differentID", title: "同名书", author: "作者", isbn: "123"),
            WeReadImportItem(id: "textEdition", title: "听书", author: "作者", isbn: "456")
        ])
        let sync = WeReadSyncService(provider: provider, enrichmentCoordinator: StatusBookEnricher(status: .notAttempted))
        let result = await sync.sync(container: container, skipLockCheck: true)
        let books = try ModelContext(container).fetch(FetchDescriptor<Book>())
        #expect(result.newBooksImported == 2)
        #expect(books.first { $0.persistentModelID == bound.persistentModelID }?.wereadBookId == "previous")
        #expect(books.first { $0.persistentModelID == audio.persistentModelID }?.wereadBookId == nil)
        #expect(books.first { $0.wereadBookId == "textEdition" }?.bookType == .ebook)
    }

    @MainActor
    @Test("手选导入按远端 ID 去重，独立导入同名的其他载体和远端版本")
    func selectedImportKeepsDigitalEditionsSeparate() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let service = WeReadService()
        let bound = Book(title: "旧名称", author: "作者", isbn: "123", bookType: .ebook)
        bound.wereadBookId = "previous"
        bound.wereadConnectionID = service.authorizationGeneration
        context.insert(bound)
        try context.save()
        let items = [
            WeReadImportItem(id: "previous", title: "已改名", author: "作者"),
            WeReadImportItem(id: "audio", title: "旧名称", author: "作者", isbn: "123", bookType: .audiobook),
            WeReadImportItem(id: "differentID", title: "旧名称", author: "作者", isbn: "123")
        ]
        let result = try await service.importBooks(items, modelContext: context)
        let books = try ModelContext(container).fetch(FetchDescriptor<Book>())
        #expect(result.imported == 2)
        #expect(result.skipped == 1)
        #expect(books.filter { $0.wereadBookId == "previous" }.count == 1)
        #expect(books.first { $0.wereadBookId == "audio" }?.bookType == .audiobook)
        #expect(books.first { $0.wereadBookId == "differentID" }?.bookType == .ebook)
    }

    @Test("只有同一连接以前见过的书才能由完整书架归档")
    func completeShelfArchivesAbsentBooks() async throws {
        let container = try makeContainer()
        let ctx = ModelContext(container)
        let legacy = Book(title: "升级前的书", author: "作者", bookType: .ebook)
        legacy.wereadBookId = "removed"
        legacy.wereadHighlights = "旧读者的划线"
        legacy.wereadProgress = 65
        legacy.wereadEnrichedDate = .now
        legacy.lastAIEnrichmentDate = .now
        ctx.insert(legacy)
        try ctx.save()
        let empty = try WeReadShelfSnapshot(response: ["books": [], "albums": [], "bookCount": 0])
        let a = UUID(), b = UUID()
        let readerA = MockWeReadDataSource(generation: { a })
        let readerB = MockWeReadDataSource(generation: { b })
        for provider in [readerA, readerB] { await provider.setNotebookCounts([:]) }
        let enricher = StatusBookEnricher(status: .notAttempted)
        let syncA = WeReadSyncService(provider: readerA, enrichmentCoordinator: enricher)
        let syncB = WeReadSyncService(provider: readerB, enrichmentCoordinator: enricher)

        await readerA.setShelf(empty)
        #expect(await syncA.sync(container: container, skipLockCheck: true).booksArchived == 0)
        let present = try WeReadShelfSnapshot(response: [
            "books": [["bookId": "removed", "title": "升级前的书"]], "albums": [], "bookCount": 1
        ])
        await readerA.setShelf(present)
        #expect(await syncA.sync(container: container, skipLockCheck: true).newBooksImported == 1)
        #expect(await syncA.sync(container: container, skipLockCheck: true).newBooksImported == 0)
        await readerB.setShelf(empty)
        #expect(await syncB.sync(container: container, skipLockCheck: true).booksArchived == 0)
        #expect(try ModelContext(container).fetch(FetchDescriptor<Book>()).first?.isArchived == false)
        await readerA.setShelf(empty)
        #expect(await syncA.sync(container: container, skipLockCheck: true).booksArchived == 1)
        let saved = try ModelContext(container).fetch(FetchDescriptor<Book>())
        #expect(saved.count == 2)
        let original = try #require(saved.first { $0.persistentModelID == legacy.persistentModelID })
        #expect(!original.isArchived)
        #expect(original.wereadConnectionID == nil)
        #expect(original.wereadHighlights == "旧读者的划线")
        #expect(original.wereadProgress == 65)
        let imported = try #require(saved.first { $0.wereadConnectionID == a })
        #expect(imported.isArchived)
        #expect(imported.wereadHighlights == nil)
    }

    @MainActor
    @Test("手选导入将归属未知的旧版记录保留给原读者")
    func selectingLegacyBookLeavesPrivateRecordUntouched() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let legacy = Book(title: "同名书", author: "作者", bookType: .ebook)
        legacy.wereadBookId = "shared"
        legacy.wereadHighlights = "原读者的划线"
        context.insert(legacy)
        try context.save()

        let current = UUID()
        let reader = MockWeReadDataSource(generation: { current })
        await reader.setBooks([WeReadImportItem(id: "shared", title: legacy.title, author: legacy.author, progress: 30)])
        let action = WeReadImportSession(provider: reader, service: WeReadService())
        let selected = try await action.loadBooks()
        #expect(try await action.importBooks(selected, in: context).imported == 1)
        #expect(try await action.importBooks(selected, in: context).skipped == 1)

        let saved = try ModelContext(container).fetch(FetchDescriptor<Book>())
        #expect(saved.count == 2)
        let original = try #require(saved.first { $0.wereadConnectionID == nil })
        #expect(original.wereadHighlights == "原读者的划线")
        let imported = try #require(saved.first { $0.wereadConnectionID == current })
        #expect(imported.wereadProgress == 30)
        #expect(imported.wereadHighlights == nil)
    }

    @Test("不同连接里同一平台书 ID 的进度、划线各自保存")
    func sharedBookKeepsEachReadersData() async throws {
        let container = try makeContainer()
        let a = UUID(), b = UUID()
        let readerA = MockWeReadDataSource(generation: { a })
        let readerB = MockWeReadDataSource(generation: { b })
        for (reader, progress, excerpt) in [(readerA, 20, "甲的摘录"), (readerB, 75, "乙的摘录")] {
            await reader.setBooks([WeReadImportItem(id: "shared", title: "同一本书", author: "作者", progress: progress)])
            await reader.setNotebookCounts(["shared": 1])
            await reader.setBookmarks(["shared": [WeReadBookmark(bookmarkId: "mark", markText: excerpt,
                                                                  chapterName: nil, createTime: nil)]])
            let sync = WeReadSyncService(provider: reader, enrichmentCoordinator: StatusBookEnricher(status: .notAttempted))
            _ = await sync.sync(container: container, skipLockCheck: true)
        }
        let books = try ModelContext(container).fetch(FetchDescriptor<Book>())
        #expect(books.count == 2)
        #expect(books.first { $0.wereadProgress == 20 }?.wereadHighlights?.contains("甲的摘录") == true)
        #expect(books.first { $0.wereadProgress == 75 }?.wereadHighlights?.contains("乙的摘录") == true)
    }

    @MainActor
    @Test("手选导入按展示列表的来源连接去重，并保留其他账号同书")
    func selectedImportsKeepTheirConnection() async throws {
        let container = try makeContainer()
        let a = UUID(), b = UUID()
        let readers = [MockWeReadDataSource(generation: { a }), MockWeReadDataSource(generation: { b })]
        for (index, reader) in readers.enumerated() {
            let scope = WeReadImportSession(provider: reader, service: WeReadService())
            await reader.setBooks([WeReadImportItem(id: "shared", title: "同一本书", author: "作者", progress: index + 1)])
            let selected = try await scope.loadBooks()
            let result = try await scope.importBooks(selected, in: ModelContext(container))
            #expect(result.imported == 1)
            #expect(try await scope.importBooks(selected, in: ModelContext(container)).skipped == 1)
        }
        let empty = try WeReadShelfSnapshot(response: ["books": [], "albums": [], "bookCount": 0])
        await readers[1].setShelf(empty)
        let sync = WeReadSyncService(provider: readers[1], enrichmentCoordinator: StatusBookEnricher(status: .notAttempted))
        #expect(await sync.sync(container: container, skipLockCheck: true).booksArchived == 1)
        let books = try ModelContext(container).fetch(FetchDescriptor<Book>())
        #expect(books.first { $0.wereadProgress == 1 }?.isArchived == false)
        #expect(books.first { $0.wereadProgress == 2 }?.isArchived == true)
    }

    @Test("编辑单本阅读记录前后都核对书籍和连接归属")
    func editingRequiresCurrentOwner() {
        let a = UUID(), b = UUID()
        let selected = OSAllocatedUnfairLock(initialState: a)
        let reader = MockWeReadDataSource(generation: { selected.withLock { $0 } })
        let book = Book(title: "同一本书", author: "作者", bookType: .ebook)
        book.wereadBookId = "shared"
        #expect(!reader.permitsReadingData(for: book, remoteID: "shared", connection: a))
        book.wereadConnectionID = a
        #expect(reader.permitsReadingData(for: book, remoteID: "shared", connection: a))
        selected.withLock { $0 = b }
        #expect(!reader.permitsReadingData(for: book, remoteID: "shared", connection: a))
        #expect(!reader.permitsReadingData(for: book, remoteID: "shared", connection: b))
    }

    @Test("书架解析保留书籍和专辑，并识别缺字段、部分或畸形响应")
    func shelfResponseEvidence() throws {
        let books = [["bookId": "book", "title": "电子书", "finished": 1, "finishReadingTime": 1]] as [[String: Any]]
        let albums = [["albumInfo": ["albumId": "audio", "name": "专辑"]]]
        let complete: [String: Any] = ["books": books, "albums": albums, "bookCount": 1]
        let shelf = try WeReadShelfSnapshot(response: complete)
        #expect(shelf.isComplete)
        #expect(shelf.items.map(\.id) == ["book", "audio"])
        #expect(shelf.items.first?.isFinished == true)
        #expect(shelf.items.last?.bookType == .audiobook)
        for (key, value): (String, Any?) in [
            ("books", nil), ("albums", nil), ("bookCount", nil), ("bookCount", 3), ("hasMore", 1),
            ("full", 0), ("removed", ["obsolete"]), ("books", [["bookId": ""]]), ("albums", [["albumInfo": [:]]]),
            ("albums", [["albumInfo": ["albumId": "book"]]])
        ] {
            var partial = complete
            partial[key] = value
            #expect(try !WeReadShelfSnapshot(response: partial).isComplete)
        }
        let wrongCount = try #require(JSONSerialization.jsonObject(with: Data(
            #"{"books":[],"albums":[],"bookCount":false}"#.utf8
        )) as? [String: Any])
        #expect(try !WeReadShelfSnapshot(response: wrongCount).isComplete)
        #expect(throws: WeReadError.self) { try WeReadShelfSnapshot(response: [:]) }
    }

    @Test("划线列表必须明确返回完整数组才可替换本地划线")
    func malformedBookmarksCannotClearLocalHighlights() throws {
        for json in [#"{}"#, #"{"updated":[{}]}"#, #"{"updated":[],"hasMore":1}"#] {
            #expect(throws: (any Error).self) {
                try JSONDecoder().decode(WeReadBookmarkListResponse.self, from: Data(json.utf8)).highlights
            }
        }
        let empty = Data(#"{"updated":[]}"#.utf8)
        #expect(try JSONDecoder().decode(WeReadBookmarkListResponse.self, from: empty).highlights.isEmpty)
    }

    @MainActor
    @Test("手选导入保持自动同步偏好，并只写勾选的书")
    func manualImportPreservesSyncPreference() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let previous = WeReadSyncService.autoSyncEnabled
        defer { WeReadSyncService.autoSyncEnabled = previous }
        WeReadSyncService.autoSyncEnabled = false
        let provider = MockWeReadDataSource()
        await provider.setConnected(false)
        await provider.setBooks([
            WeReadImportItem(id: "selected", title: "手选", author: "作者"),
            WeReadImportItem(id: "unselected", title: "未选", author: "作者", isSelected: false)
        ])
        let action = WeReadImportSession(provider: provider, service: WeReadService())
        let items = try await action.loadBooks()
        let result = try await action.importBooks(items, in: context)
        #expect(result.imported == 1)
        #expect(!WeReadSyncService.autoSyncEnabled)
        #expect(try ModelContext(container).fetch(FetchDescriptor<Book>()).map(\.wereadBookId) == ["selected"])
    }

    @MainActor
    @Test("自动和手选封面只写回本次新增、URL 未变且仍活动的图书", arguments: [false, true])
    func coversStayWithNewActiveBooks(manual: Bool) async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let paper = Book(title: "同名", author: "作者", bookType: .paper, coverImageURL: "paper")
        let old = Book(title: "早已存在", author: "作者", bookType: .ebook, coverImageURL: "old")
        old.wereadBookId = "old"
        old.wereadConnectionID = manual ? WeReadService().authorizationGeneration : nil
        let archived = Book(title: "已归档", author: "作者", coverImageURL: "archived")
        archived.isArchived = true
        for book in [paper, old, archived] { context.insert(book) }
        try context.save()

        var items = [
            WeReadImportItem(id: "new", title: "同名", author: "作者", cover: "new"),
            WeReadImportItem(id: "old", title: "早已存在", author: "作者", cover: "old"),
            WeReadImportItem(id: "changed", title: "更换地址", author: "作者", cover: "changed"),
            WeReadImportItem(id: "archiving", title: "正在归档", author: "作者", cover: "archiving")
        ]
        let recorder = CoverDownloadRecorder()
        let download: @Sendable (String) async -> Data? = { url in
            await recorder.fetch(url, in: container)
        }
        if manual {
            items.append(WeReadImportItem(id: "unselected", title: "未选", author: "作者", cover: "unselected", isSelected: false))
            let result = try await WeReadService().importBooks(items, modelContext: context, coverDownloader: download)
            await result.coverTask?.value
        } else {
            let provider = MockWeReadDataSource()
            await provider.setBooks(items)
            let sync = WeReadSyncService(provider: provider, enrichmentCoordinator: StatusBookEnricher(status: .notAttempted), coverDownloader: download)
            _ = await sync.sync(container: container, skipLockCheck: true)
        }
        let books = try ModelContext(container).fetch(FetchDescriptor<Book>())
        #expect(await recorder.urls.sorted() == ["archiving", "changed", "new"])
        #expect(books.first { $0.wereadBookId == "new" }?.coverImageData == Data("new".utf8))
        #expect(books.filter { $0.wereadBookId != "new" }.allSatisfy { $0.coverImageData == nil })
        #expect(books.first { $0.wereadBookId == "changed" }?.coverImageURL == "replacement")
        #expect(books.first { $0.wereadBookId == "archiving" }?.isArchived == true)
    }

    @Test("无划线计数的来源每轮最多检查八本历史书，并轮到上次遗漏的书")
    func webBookmarkRefreshRotatesInBoundedBatches() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let provider = MockWeReadDataSource(usesBookmarkPolling: true)
        let items = (0..<9).map { WeReadImportItem(id: "web\($0)", title: "书\($0)", author: "作者") }
        for item in items {
            let book = Book(title: item.title, author: item.author, bookType: .ebook)
            book.wereadBookId = item.id
            book.notes = "历史手记"
            book.wereadEnrichedDate = .now
            book.lastAIEnrichmentDate = .now
            context.insert(book)
        }
        try context.save()
        await provider.setBooks(items)
        let sync = WeReadSyncService(provider: provider, enrichmentCoordinator: StatusBookEnricher(status: .notAttempted))
        _ = await sync.sync(container: container, skipLockCheck: true)
        #expect(await provider.bookmarkCallCount == 8)
        _ = await sync.sync(container: container, skipLockCheck: true)
        #expect(await provider.bookmarkCallCount == 9)
        #expect(try ModelContext(container).fetch(FetchDescriptor<Book>()).allSatisfy { $0.notes == "历史手记" })
    }

    @Test("升级后计数未变也从来源重建独立划线字段")
    func legacyHighlightsRefetchWithoutRewritingNotes() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let book = Book(title: "旧书", author: "作者", bookType: .ebook)
        book.wereadBookId = "legacy"
        book.wereadBookmarkCount = 1
        book.notes = "旧版保留下来的原文"
        book.wereadEnrichedDate = .now
        book.lastAIEnrichmentDate = .now
        context.insert(book)
        try context.save()
        let provider = MockWeReadDataSource()
        await provider.setBooks([WeReadImportItem(id: "legacy", title: "旧书", author: "作者")])
        await provider.setNotebookCounts(["legacy": 1])
        await provider.setBookmarks(["legacy": [WeReadBookmark(bookmarkId: "x", markText: "来源原文", chapterName: nil, createTime: nil)]])
        let sync = WeReadSyncService(provider: provider, enrichmentCoordinator: StatusBookEnricher(status: .notAttempted))
        _ = await sync.sync(container: container, skipLockCheck: true)
        let saved = try #require(try ModelContext(container).fetch(FetchDescriptor<Book>()).first)
        #expect(saved.wereadHighlights?.contains("来源原文") == true)
        #expect(saved.notes == "旧版保留下来的原文")
    }

    @MainActor
    @Test("账号更换后拒绝导入之前展示的勾选列表")
    func accountChangeRejectsPreviouslyDisplayedSelection() async throws {
        let container = try makeContainer()
        let generation = OSAllocatedUnfairLock(initialState: UUID())
        let provider = MockWeReadDataSource(generation: { generation.withLock { $0 } })
        let action = WeReadImportSession(provider: provider, service: WeReadService())
        await provider.setBooks([WeReadImportItem(id: "previous", title: "旧账号", author: "作者")])
        let items = try await action.loadBooks()
        generation.withLock { $0 = UUID() }
        await #expect(throws: WeReadError.self) {
            try await action.importBooks(items, in: ModelContext(container))
        }
        #expect(try ModelContext(container).fetchCount(FetchDescriptor<Book>()) == 0)
    }

    @Test("账号在请求期间更换后，不提交旧账号结果")
    func accountChangeRejectsPendingMetadata() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let book = Book(title: "账号旧书", author: "作者", bookType: .ebook)
        book.wereadBookId = "account"
        let generation = OSAllocatedUnfairLock(initialState: UUID())
        book.wereadConnectionID = generation.withLock { $0 }
        context.insert(book)
        try context.save()
        let provider = MockWeReadDataSource(generation: { generation.withLock { $0 } })
        let item = WeReadImportItem(id: "account", title: "账号旧书", author: "作者")
        await provider.setBooks([item])
        var metadata = WeReadEnrichResult()
        metadata.publisher = "旧请求结果"
        await provider.setEnrichResults(["account": metadata])
        await provider.setEnrichHook { _ in generation.withLock { $0 = UUID() } }
        let sync = WeReadSyncService(provider: provider, enrichmentCoordinator: StatusBookEnricher(status: .notAttempted))
        let result = await sync.sync(container: container, skipLockCheck: true)
        let verification = ModelContext(container)
        let saved = try #require(try verification.fetch(FetchDescriptor<Book>()).first)
        #expect(result.error != nil)
        #expect(try verification.fetch(FetchDescriptor<SyncHistoryRecord>()).first?.errorMessage == result.error)
        #expect(saved.publisher == nil)
        #expect(saved.wereadEnrichedDate == nil)
        #expect(await provider.bookmarkCallCount == 0)
    }

    @Test("未经确认的书架列表可以更新进度，但缺失条目保留在本地")
    func unknownShelfCoveragePreservesMissingBook() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        for id in ["present", "missing"] {
            let book = Book(title: id, author: "作者", bookType: .ebook)
            book.wereadBookId = id
            book.wereadEnrichedDate = .now
            context.insert(book)
        }
        try context.save()
        let provider = MockWeReadDataSource()
        await provider.setBooks([WeReadImportItem(id: "present", title: "present", author: "作者", progress: 55)])
        let sync = WeReadSyncService(provider: provider, enrichmentCoordinator: StatusBookEnricher(status: .notAttempted))
        let result = await sync.sync(container: container, skipLockCheck: true)
        let books = try ModelContext(container).fetch(FetchDescriptor<Book>())
        #expect(result.error == nil)
        #expect(books.first { $0.wereadBookId == "present" }?.wereadProgress == 55)
        #expect(books.first { $0.wereadBookId == "missing" }?.isArchived == false)
        #expect(result.booksArchived == 0)
    }

    @Test("AI 致命失败不阻断当前图书的划线同步")
    func fatalAIFailureDoesNotStopBookmarkSync() async throws {
        let schema = Schema([
            Book.self,
            Bookshelf.self,
            PersonalLibrary.Tag.self,
            ReadingRecord.self,
            ImportRecord.self
        ])
        let container = try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let book = Book(title: "需要划线的书", author: "作者", bookType: .ebook)
        book.wereadBookId = "wr_bookmark_after_ai_failure"
        book.notes = "我的手记"
        book.wereadEnrichedDate = Date()
        context.insert(book)
        try context.save()

        let provider = MockWeReadDataSource()
        await provider.setBooks([
            WeReadImportItem(
                id: "wr_bookmark_after_ai_failure",
                title: book.title,
                author: book.author,
                bookType: .ebook
            )
        ])
        await provider.setNotebookCounts(["wr_bookmark_after_ai_failure": 1])
        await provider.setBookmarks([
            "wr_bookmark_after_ai_failure": [
                WeReadBookmark(
                    bookmarkId: "bookmark-1",
                    markText: "AI 失败后仍应保存的划线",
                    chapterName: "第一章",
                    createTime: nil
                )
            ]
        ])

        let service = WeReadSyncService(
            provider: provider,
            enrichmentCoordinator: FatalBookEnricher()
        )
        _ = await service.sync(container: container, skipLockCheck: true)

        #expect(await provider.bookmarkCallCount == 1)
        let verified = try #require(
            try ModelContext(container).fetch(FetchDescriptor<Book>()).first
        )
        #expect(verified.notes == "我的手记")
        #expect(verified.wereadHighlights?.contains("AI 失败后仍应保存的划线") == true)
        #expect(verified.lastAIEnrichmentDate == nil)
    }

    @Test("AI 致命失败完成当前书划线后中止后续微信同步并报告原因")
    func fatalAIFailureStopsFollowingBooksAndReportsReason() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        for index in 1...2 {
            let book = Book(title: "待同步书 \(index)", author: "作者", bookType: .ebook)
            book.wereadBookId = "wr_fatal_\(index)"
            book.wereadEnrichedDate = Date()
            context.insert(book)
        }
        try context.save()

        let provider = MockWeReadDataSource()
        await provider.setBooks((1...2).map {
            WeReadImportItem(id: "wr_fatal_\($0)", title: "待同步书 \($0)", author: "作者")
        })
        await provider.setNotebookCounts(["wr_fatal_1": 1, "wr_fatal_2": 1])
        await provider.setBookmarks([
            "wr_fatal_1": [WeReadBookmark(bookmarkId: "bookmark-1", markText: "划线 1", chapterName: "第一章", createTime: nil)],
            "wr_fatal_2": [WeReadBookmark(bookmarkId: "bookmark-2", markText: "划线 2", chapterName: "第二章", createTime: nil)]
        ])

        let result = await WeReadSyncService(
            provider: provider,
            enrichmentCoordinator: FatalBookEnricher()
        ).sync(container: container, skipLockCheck: true)

        #expect(await provider.bookmarkCallCount == 1)
        #expect(result.aiStopReason?.contains("认证失败") == true)
        #expect(result.summary.contains("认证失败"))
        // AI 中止只影响 AI，不能让书架/进度同步被当成失败而反复重跑
        #expect(result.error == nil)
        #expect(WeReadSyncService.shouldRecordSyncCompletion(for: result))
        // 同步历史只记录微信读书同步本身的错误，AI 中止不能让成功的同步显示为“失败”
        let history = try ModelContext(container).fetch(FetchDescriptor<SyncHistoryRecord>())
        #expect(history.count == 1)
        #expect(history.first?.errorMessage == nil)
    }

    @Test("只有微信读书同步本身出错才不记录同步时间，AI 中止不算")
    func syncCompletionIgnoresAIStopReason() {
        var aiStopped = WeReadSyncService.SyncResult()
        aiStopped.aiStopReason = "AI 智能补全已中止：失败: 认证失败"
        #expect(WeReadSyncService.shouldRecordSyncCompletion(for: aiStopped))

        var failed = WeReadSyncService.SyncResult()
        failed.error = "同步失败：网络错误"
        #expect(!WeReadSyncService.shouldRecordSyncCompletion(for: failed))
        #expect(WeReadSyncService.shouldRecordSyncCompletion(for: WeReadSyncService.SyncResult()))
    }

    @Test("平台书自动生成 AI简介并累计 Token 到结果和进度")
    func platformBookGeneratesIntroductionAndReportsTokens() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let book = Book(title: "平台书", author: "作者", bookType: .ebook)
        book.wereadBookId = "wr_platform"
        book.wereadEnrichedDate = Date()
        context.insert(book)
        try context.save()

        let provider = MockWeReadDataSource()
        await provider.setBooks([
            WeReadImportItem(id: "wr_platform", title: book.title, author: book.author)
        ])
        await provider.setNotebookCounts(["wr_platform": 0])
        let enricher = SuccessfulBookEnricher()
        let progress = LockedProgressRecorder()

        let result = await WeReadSyncService(
            provider: provider,
            enrichmentCoordinator: enricher
        ).sync(container: container, skipLockCheck: true) { progress.record($0) }

        let verified = try #require(
            try ModelContext(container).fetch(FetchDescriptor<Book>()).first
        )
        #expect(await enricher.modes == [.aiIntroductionOnly])
        #expect(verified.bookIntroduction == "自动生成的 AI简介")
        #expect(verified.lastAIEnrichmentDate != nil)
        #expect(result.tokenUsage == AITokenUsage(input: 7, output: 5, total: 12))
        #expect(progress.values.contains { $0.tokenUsage.total == 12 })
    }

    @Test("AI 未尝试不会覆盖微信同步中已记录的 Token")
    func notAttemptedAIDoesNotEraseRecordedTokens() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let samples = [("wr_tokens", "有 Token"), ("wr_skipped", "AI 未尝试")]
        for (id, title) in samples {
            let book = Book(title: title, author: "作者", bookType: .ebook)
            book.wereadBookId = id
            book.wereadEnrichedDate = Date()
            context.insert(book)
        }
        try context.save()

        let provider = MockWeReadDataSource()
        await provider.setBooks(samples.map { id, title in
            WeReadImportItem(id: id, title: title, author: "作者")
        })
        await provider.setNotebookCounts(["wr_tokens": 0, "wr_skipped": 0])

        let result = await WeReadSyncService(
            provider: provider,
            enrichmentCoordinator: MixedTokenBookEnricher()
        ).sync(container: container, skipLockCheck: true)

        #expect(result.tokenUsage == AITokenUsage(input: 7, output: 5, total: 12))
    }

    @Test("用户导入书走完整补全且不覆盖已有字段")
    func userImportedBookUsesFullModeWithoutOverwrite() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let book = Book(
            title: "用户导入书",
            author: "作者",
            publisher: "用户出版社",
            bookType: .ebook
        )
        book.wereadBookId = "CB_imported"
        book.isWereadUserImported = true
        context.insert(book)
        try context.save()

        let provider = MockWeReadDataSource()
        await provider.setBooks([
            WeReadImportItem(
                id: "CB_imported",
                title: book.title,
                author: book.author,
                isUserImported: true
            )
        ])
        let enricher = SuccessfulBookEnricher()

        _ = await WeReadSyncService(
            provider: provider,
            enrichmentCoordinator: enricher
        ).sync(container: container, skipLockCheck: true)

        let verified = try #require(
            try ModelContext(container).fetch(FetchDescriptor<Book>()).first
        )
        #expect(await enricher.modes == [.full])
        #expect(verified.publisher == "用户出版社")
        #expect(verified.bookIntroduction == "自动生成的 AI简介")
    }

    @Test("划线变化或微信元数据待重试时仍遵守已结束的 AI 任务", arguments: [false, true])
    func terminalAIIsSkippedWhileReadingDataRefreshes(imported: Bool) async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let current = UUID()
        let id = imported ? "CB_book" : "platform"
        let book = Book(title: "书", author: "作者", bookType: .ebook)
        book.wereadBookId = id
        book.wereadConnectionID = current
        book.wereadEnrichedDate = imported ? nil : .now
        book.lastAIEnrichmentDate = .now
        let lastAttempt = book.lastAIEnrichmentDate
        context.insert(book)
        try context.save()

        let provider = MockWeReadDataSource(usesBookmarkPolling: true, generation: { current })
        await provider.setBooks([WeReadImportItem(id: id, title: "书", author: "作者", isUserImported: imported)])
        await provider.setBookmarks([id: [WeReadBookmark(bookmarkId: "1", markText: "新划线", chapterName: nil, createTime: nil)]])
        let enricher = SuccessfulBookEnricher()
        _ = await WeReadSyncService(provider: provider, enrichmentCoordinator: enricher)
            .sync(container: container, skipLockCheck: true)
        let saved = try #require(try ModelContext(container).fetch(FetchDescriptor<Book>()).first)
        #expect(await provider.bookmarkCallCount == 1)
        #expect(saved.wereadHighlights?.contains("新划线") == true)
        #expect(await enricher.modes.isEmpty)
        #expect(saved.lastAIEnrichmentDate == lastAttempt)
        #expect(saved.bookIntroduction == nil)
    }

    @Test("微信详情和进度先失败、再部分成功，全部成功后才停止重试", arguments: WeReadConnectionMode.allCases)
    func failedDetailsAreRetriedUntilComplete(mode: WeReadConnectionMode) async throws {
        let container = try makeContainer()
        let transport = WeReadMetadataHTTP()
        let provider: any WeReadDataSource
        switch mode {
        case .web:
            let web = WeReadService(httpClient: transport, session: CredentialStorageFixture().launch(key: KeychainService.wereadCookieKey))
            try await web.setCookies("wr_vid=100; wr_skey=test")
            provider = web
        case .skill:
            let skill = WeReadSkillProvider(httpClient: transport, session: CredentialStorageFixture().launch())
            try await skill.setApiKey("wrk-test")
            provider = skill
        }
        let service = WeReadSyncService(provider: provider, enrichmentCoordinator: StatusBookEnricher(status: .notAttempted))
        func currentBook() throws -> Book {
            try #require(try ModelContext(container).fetch(FetchDescriptor<Book>()).first)
        }
        let firstSync = await service.sync(container: container, skipLockCheck: true)
        #expect(firstSync.booksEnriched == 0)
        #expect(try currentBook().wereadEnrichedDate == nil)
        #expect(try currentBook().publisher == nil)

        await transport.allow("/book/info")
        let partialSync = await service.sync(container: container, skipLockCheck: true)
        #expect(partialSync.booksEnriched == 0)
        #expect(try currentBook().publisher == "已查到的出版社")
        #expect(try currentBook().wereadEnrichedDate == nil)

        await transport.returnEmptyObject(for: "/book/getprogress")
        #expect(await service.sync(container: container, skipLockCheck: true).booksEnriched == 0)
        #expect(try currentBook().wereadEnrichedDate == nil)

        await transport.allow("/book/getprogress")
        await transport.returnEmptyObject(for: "/book/info")
        #expect(await service.sync(container: container, skipLockCheck: true).booksEnriched == 0)
        #expect(try currentBook().wereadEnrichedDate == nil)
        #expect(try currentBook().startedReadingDate == Date(timeIntervalSince1970: 100))

        await transport.allow("/book/info")
        let completeSync = await service.sync(container: container, skipLockCheck: true)
        #expect(completeSync.booksEnriched == 1)
        #expect(try currentBook().wereadEnrichedDate != nil)
        #expect(try currentBook().startedReadingDate == Date(timeIntervalSince1970: 100))
        #expect(await service.sync(container: container, skipLockCheck: true).booksEnriched == 0)
        #expect(await transport.detailRequests == 5)
    }

    @Test("已有 AI简介的微信书不再调用统一补全")
    func existingIntroductionSkipsEnrichment() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let book = Book(title: "已有简介", author: "作者", bookType: .ebook)
        book.wereadBookId = "wr_existing_intro"
        book.wereadEnrichedDate = Date()
        book.bookIntroduction = "用户已有 AI简介"
        context.insert(book)
        try context.save()

        let provider = MockWeReadDataSource()
        await provider.setBooks([
            WeReadImportItem(id: "wr_existing_intro", title: book.title, author: book.author)
        ])
        await provider.setNotebookCounts(["wr_existing_intro": 0])
        let enricher = SuccessfulBookEnricher()

        _ = await WeReadSyncService(
            provider: provider,
            enrichmentCoordinator: enricher
        ).sync(container: container, skipLockCheck: true)

        #expect(await enricher.modes.isEmpty)
        let verified = try #require(
            try ModelContext(container).fetch(FetchDescriptor<Book>()).first
        )
        #expect(verified.bookIntroduction == "用户已有 AI简介")
    }

    @Test("归档的微信书不会在自动同步中发送给 AI")
    func archivedBookSkipsAIEnrichment() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let book = Book(title: "已归档书", author: "作者", bookType: .ebook)
        book.wereadBookId = "wr_archived"
        book.wereadEnrichedDate = Date()
        book.isArchived = true
        context.insert(book)
        try context.save()

        let provider = MockWeReadDataSource()
        await provider.setBooks([])
        await provider.setNotebookCounts(["wr_archived": 1])
        let enricher = SuccessfulBookEnricher()

        _ = await WeReadSyncService(
            provider: provider,
            enrichmentCoordinator: enricher
        ).sync(container: container, skipLockCheck: true)

        #expect(await enricher.modes.isEmpty)
        #expect(await provider.bookmarkCallCount == 0)
    }

    @Test("拉取书架期间归档的已有书不再接受远端更新")
    func archiveDuringShelfFetchRejectsRemoteUpdates() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let book = Book(title: "书架等待归档", author: "作者", bookType: .ebook)
        book.wereadBookId = "wr_archive_during_shelf"
        book.wereadProgress = 10
        book.wereadEnrichedDate = Date()
        book.lastAIEnrichmentDate = Date()
        book.bookIntroduction = "已有 AI简介"
        context.insert(book)
        try context.save()

        let provider = PausingShelfWeReadDataSource(item: WeReadImportItem(
            id: "wr_archive_during_shelf",
            title: book.title,
            author: book.author,
            progress: 80,
            bookType: .ebook
        ))
        let service = WeReadSyncService(
            provider: provider,
            enrichmentCoordinator: StatusBookEnricher(status: .notAttempted)
        )

        let syncTask = Task {
            await service.sync(container: container, skipLockCheck: true)
        }
        await provider.waitUntilStarted()

        let archiveContext = ModelContext(container)
        let archived = try #require(
            archiveContext.model(for: book.persistentModelID) as? Book
        )
        archived.isArchived = true
        try archiveContext.save()
        await provider.resume()
        _ = await syncTask.value

        let verified = try #require(
            ModelContext(container).model(for: book.persistentModelID) as? Book
        )
        #expect(verified.isArchived)
        #expect(verified.wereadProgress == 10)
    }

    @Test("拉取书架期间删除的已有书不会被重新导入")
    func deletionDuringShelfFetchDoesNotReimportBook() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let book = Book(title: "书架等待删除", author: "作者", bookType: .ebook)
        book.wereadBookId = "wr_delete_during_shelf"
        context.insert(book)
        try context.save()

        let provider = PausingShelfWeReadDataSource(item: WeReadImportItem(
            id: "wr_delete_during_shelf",
            title: book.title,
            author: book.author,
            bookType: .ebook
        ))
        let service = WeReadSyncService(
            provider: provider,
            enrichmentCoordinator: StatusBookEnricher(status: .notAttempted)
        )

        let syncTask = Task {
            await service.sync(container: container, skipLockCheck: true)
        }
        await provider.waitUntilStarted()

        let deleteContext = ModelContext(container)
        let deleted = try #require(
            deleteContext.model(for: book.persistentModelID) as? Book
        )
        deleteContext.delete(deleted)
        try deleteContext.save()
        await provider.resume()

        let result = await syncTask.value
        let remaining = try ModelContext(container).fetch(FetchDescriptor<Book>())
        #expect(remaining.allSatisfy { $0.wereadBookId != "wr_delete_during_shelf" })
        #expect(result.newBooksImported == 0)
    }

    @Test("进入处理队列后被归档的微信书不再发送给 AI 或划线接口")
    func bookArchivedDuringSyncSkipsSubsequentExternalCalls() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let book = Book(title: "同步中归档", author: "作者", bookType: .ebook)
        book.wereadBookId = "wr_archived_during_sync"
        book.wereadEnrichedDate = nil
        book.wereadBookmarkCount = 0
        context.insert(book)
        try context.save()

        let provider = MockWeReadDataSource()
        await provider.setBooks([
            WeReadImportItem(id: "wr_archived_during_sync", title: book.title, author: book.author)
        ])
        var returnedMetadata = WeReadEnrichResult()
        returnedMetadata.publisher = "不应写入的出版社"
        await provider.setEnrichResults(["wr_archived_during_sync": returnedMetadata])
        await provider.setNotebookCounts(["wr_archived_during_sync": 1])
        await provider.setEnrichHook { bookID in
            let archiveContext = ModelContext(container)
            let archived = try? archiveContext.fetch(FetchDescriptor<Book>(
                predicate: #Predicate { $0.wereadBookId == bookID }
            )).first
            archived?.isArchived = true
            try? archiveContext.save()
        }
        let enricher = SuccessfulBookEnricher()

        _ = await WeReadSyncService(
            provider: provider,
            enrichmentCoordinator: enricher
        ).sync(container: container, skipLockCheck: true)

        #expect(await enricher.modes.isEmpty)
        #expect(await provider.bookmarkCallCount == 0)
        let verified = try #require(
            ModelContext(container).model(for: book.persistentModelID) as? Book
        )
        #expect(verified.isArchived)
        #expect(verified.publisher == nil)
        #expect(verified.wereadEnrichedDate == nil)
    }

    @Test("划线请求期间归档的微信书不写回在途结果")
    func archiveDuringBookmarkFetchRejectsCommit() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let book = Book(title: "划线等待归档", author: "作者", bookType: .ebook)
        book.wereadBookId = "wr_archive_during_bookmarks"
        book.wereadEnrichedDate = Date()
        book.lastAIEnrichmentDate = Date()
        book.bookIntroduction = "已有 AI简介"
        context.insert(book)
        try context.save()
        let persistentID = book.persistentModelID

        let provider = ArchiveDuringBookmarkWeReadDataSource(
            bookID: "wr_archive_during_bookmarks"
        ) {
            let archiveContext = ModelContext(container)
            guard let archived = archiveContext.model(for: persistentID) as? Book else { return }
            archived.isArchived = true
            try? archiveContext.save()
        }

        _ = await WeReadSyncService(
            provider: provider,
            enrichmentCoordinator: StatusBookEnricher(status: .notAttempted)
        ).sync(container: container, skipLockCheck: true)

        let verified = try #require(
            ModelContext(container).model(for: persistentID) as? Book
        )
        #expect(verified.isArchived)
        #expect(verified.notes == nil)
        #expect(verified.wereadHighlights == nil)
        #expect(verified.wereadBookmarkCount == 0)
    }

    @Test("AI 验证拒绝是终态并写入同步时间戳")
    func validationRejectionRecordsCompletion() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let book = Book(title: "证据不足", author: "作者", bookType: .ebook)
        book.wereadBookId = "wr_rejected"
        book.wereadEnrichedDate = Date()
        context.insert(book)
        try context.save()

        let provider = MockWeReadDataSource()
        await provider.setBooks([
            WeReadImportItem(id: "wr_rejected", title: book.title, author: book.author)
        ])
        await provider.setNotebookCounts(["wr_rejected": 0])

        _ = await WeReadSyncService(
            provider: provider,
            enrichmentCoordinator: StatusBookEnricher(status: .validationRejected("来源不足"))
        ).sync(container: container, skipLockCheck: true)

        let verified = try #require(
            try ModelContext(container).fetch(FetchDescriptor<Book>()).first
        )
        #expect(verified.lastAIEnrichmentDate != nil)
    }

    @Test("微信 AI 等待期间的手工编辑不会被返回结果覆盖")
    func manualEditDuringAIWaitWinsWhileOtherFieldsCommit() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let book = Book(title: "等待 AI", author: "作者", bookType: .ebook)
        book.wereadBookId = "CB_concurrent_edit"
        book.isWereadUserImported = true
        book.wereadEnrichedDate = Date()
        context.insert(book)
        try context.save()

        let provider = MockWeReadDataSource()
        await provider.setBooks([
            WeReadImportItem(
                id: "CB_concurrent_edit",
                title: book.title,
                author: book.author,
                isUserImported: true
            )
        ])
        await provider.setNotebookCounts(["CB_concurrent_edit": 0])
        let enricher = PausingBookEnricher()
        let service = WeReadSyncService(provider: provider, enrichmentCoordinator: enricher)

        let syncTask = Task {
            await service.sync(container: container, skipLockCheck: true)
        }
        await enricher.waitUntilStarted()

        let editingContext = ModelContext(container)
        let edited = try #require(
            editingContext.model(for: book.persistentModelID) as? Book
        )
        edited.publisher = "用户出版社"
        try editingContext.save()
        await enricher.resume()
        _ = await syncTask.value

        let verified = try #require(
            ModelContext(container).model(for: book.persistentModelID) as? Book
        )
        #expect(verified.publisher == "用户出版社")
        #expect(verified.bookIntroduction == "AI 返回的简介")
    }

    @Test("微信 AI 等待期间归档后不再提交返回结果")
    func archiveDuringAIWaitRejectsCommit() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        let book = Book(title: "等待归档", author: "作者", bookType: .ebook)
        book.wereadBookId = "wr_archive_during_ai"
        book.wereadEnrichedDate = Date()
        context.insert(book)
        try context.save()

        let provider = MockWeReadDataSource()
        await provider.setBooks([
            WeReadImportItem(id: "wr_archive_during_ai", title: book.title, author: book.author)
        ])
        await provider.setNotebookCounts(["wr_archive_during_ai": 1])
        let enricher = PausingBookEnricher()
        let service = WeReadSyncService(provider: provider, enrichmentCoordinator: enricher)

        let syncTask = Task {
            await service.sync(container: container, skipLockCheck: true)
        }
        await enricher.waitUntilStarted()

        let archiveContext = ModelContext(container)
        let archived = try #require(
            archiveContext.model(for: book.persistentModelID) as? Book
        )
        archived.isArchived = true
        try archiveContext.save()
        await enricher.resume()
        _ = await syncTask.value

        let verified = try #require(
            ModelContext(container).model(for: book.persistentModelID) as? Book
        )
        #expect(verified.isArchived)
        #expect(verified.bookIntroduction == nil)
        #expect(verified.lastAIEnrichmentDate == nil)
        #expect(await provider.bookmarkCallCount == 0)
    }

    @Test("AI 致命失败期间归档当前书仍会中止后续书")
    func archiveDuringFatalAIStillStopsFollowingBooks() async throws {
        let container = try makeContainer()
        let context = ModelContext(container)
        for index in 1...2 {
            let book = Book(title: "致命失败书 \(index)", author: "作者", bookType: .ebook)
            book.wereadBookId = "wr_archive_fatal_\(index)"
            book.wereadEnrichedDate = Date()
            context.insert(book)
        }
        try context.save()

        let provider = MockWeReadDataSource()
        await provider.setBooks((1...2).map {
            WeReadImportItem(
                id: "wr_archive_fatal_\($0)",
                title: "致命失败书 \($0)",
                author: "作者"
            )
        })
        await provider.setNotebookCounts([
            "wr_archive_fatal_1": 0,
            "wr_archive_fatal_2": 0
        ])
        let enricher = PausingFatalBookEnricher()
        let service = WeReadSyncService(provider: provider, enrichmentCoordinator: enricher)

        let syncTask = Task {
            await service.sync(container: container, skipLockCheck: true)
        }
        let startedTitle = await enricher.waitUntilStarted()

        let archiveContext = ModelContext(container)
        let archived = try #require(
            try archiveContext.fetch(FetchDescriptor<Book>(
                predicate: #Predicate { $0.title == startedTitle }
            )).first
        )
        archived.isArchived = true
        try archiveContext.save()
        await enricher.resume()

        let result = await syncTask.value
        #expect(await enricher.callCount == 1)
        #expect(result.aiStopReason?.contains("认证失败") == true)
        #expect(result.error == nil)
    }

    private func makeContainer() throws -> ModelContainer {
        let schema = Schema([
            Book.self,
            Bookshelf.self,
            PersonalLibrary.Tag.self,
            ReadingRecord.self,
            ImportRecord.self,
            SyncHistoryRecord.self
        ])
        return try ModelContainer(
            for: schema,
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
    }
}

/// Routes both provider formats to the same synthetic book and allows staged recovery of detail requests.
private actor WeReadMetadataHTTP: HTTPDataClient {
    private var failing = Set(["/book/info", "/book/getprogress"])
    private var emptyObjects: Set<String> = []
    private(set) var detailRequests = 0
    private var profile = #"{"userVid":100}"#

    func setProfile(_ json: String) { profile = json }

    func allow(_ path: String) {
        failing.remove(path)
        emptyObjects.remove(path)
    }

    func returnEmptyObject(for path: String) {
        failing.remove(path)
        emptyObjects.insert(path)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try #require(request.url)
        var route = url.path.lowercased()
        if route == "/api/agent/gateway", let body = request.httpBody {
            let payload = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
            route = try #require(payload["api_name"] as? String)
        } else if route.hasPrefix("/web/") {
            route.removeFirst(4)
        }
        let json: String
        switch route {
        case "/user":
            json = profile
        case "/shelf/sync":
            json = #"{"books":[{"bookId":"shared","title":"资料","author":"作者"}],"albums":[],"bookCount":1}"#
        case "/book/info":
            detailRequests += 1
            json = #"{"bookId":"shared","publisher":"已查到的出版社"}"#
        case "/book/getprogress":
            json = #"{"book":{"startReadingTime":100}}"#
        case "/book/bookmarklist":
            json = #"{"updated":[]}"#
        case "/user/notebooks":
            json = #"{"books":[]}"#
        case "/login/renewal":
            json = "{}"
        default:
            throw URLError(.unsupportedURL)
        }
        let status = failing.contains(route) ? 503 : 200
        let body = emptyObjects.contains(route) ? "{}" : json
        return (Data(body.utf8), try #require(HTTPURLResponse(url: url, statusCode: status,
                                                             httpVersion: nil, headerFields: nil)))
    }
}

private actor CancellationProbeWeReadDataSource: WeReadDataSource {
    private var fetchStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var fetchWasCancelled = false

    func waitUntilFetchStarts() async {
        guard !fetchStarted else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func isConnected() -> Bool { true }
    func disconnect() {}

    func fetchAllBooks() async throws -> [WeReadImportItem] {
        fetchStarted = true
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
        do {
            try await Task.sleep(for: .seconds(1))
            return []
        } catch {
            fetchWasCancelled = true
            throw error
        }
    }

    func enrichBook(bookId: String) async throws -> WeReadEnrichResult {
        WeReadEnrichResult()
    }

    func fetchBookmarks(bookId: String) async throws -> [WeReadBookmark] { [] }

    func fetchBookInfo(bookId: String) async throws -> WeReadShelfBook {
        WeReadShelfBook(
            bookId: bookId,
            title: nil,
            author: nil,
            cover: nil,
            translator: nil,
            category: nil,
            publisher: nil,
            publishTime: nil,
            intro: nil,
            isbn: nil,
            price: nil,
            finished: nil,
            format: nil,
            type: nil,
            readUpdateTime: nil,
            finishReadingTime: nil
        )
    }
}

private actor ArchiveDuringBookmarkWeReadDataSource: WeReadDataSource {
    private let bookID: String
    private let archive: @Sendable () async -> Void

    init(bookID: String, archive: @escaping @Sendable () async -> Void) {
        self.bookID = bookID
        self.archive = archive
    }

    func isConnected() -> Bool { true }
    func disconnect() {}

    func fetchAllBooks() async throws -> [WeReadImportItem] {
        [WeReadImportItem(id: bookID, title: "划线等待归档", author: "作者")]
    }

    func fetchNotebookCounts() async throws -> [String: Int]? { [bookID: 1] }

    func enrichBook(bookId: String) async throws -> WeReadEnrichResult {
        WeReadEnrichResult()
    }

    func fetchBookmarks(bookId: String) async throws -> [WeReadBookmark] {
        await archive()
        return [
            WeReadBookmark(
                bookmarkId: "bookmark-after-archive",
                markText: "不应写入的划线",
                chapterName: "第一章",
                createTime: nil
            )
        ]
    }

    func fetchBookInfo(bookId: String) async throws -> WeReadShelfBook {
        WeReadShelfBook(
            bookId: bookId,
            title: nil,
            author: nil,
            cover: nil,
            translator: nil,
            category: nil,
            publisher: nil,
            publishTime: nil,
            intro: nil,
            isbn: nil,
            price: nil,
            finished: nil,
            format: nil,
            type: nil,
            readUpdateTime: nil,
            finishReadingTime: nil
        )
    }
}

private actor PausingShelfWeReadDataSource: WeReadDataSource {
    private let item: WeReadImportItem
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumeContinuation: CheckedContinuation<Void, Never>?

    init(item: WeReadImportItem) {
        self.item = item
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func resume() {
        resumeContinuation?.resume()
        resumeContinuation = nil
    }

    func isConnected() -> Bool { true }
    func disconnect() {}

    func fetchAllBooks() async throws -> [WeReadImportItem] {
        started = true
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
        await withCheckedContinuation { resumeContinuation = $0 }
        return [item]
    }

    func fetchNotebookCounts() async throws -> [String: Int]? { [:] }
    func enrichBook(bookId: String) async throws -> WeReadEnrichResult { WeReadEnrichResult() }
    func fetchBookmarks(bookId: String) async throws -> [WeReadBookmark] { [] }
    func fetchBookInfo(bookId: String) async throws -> WeReadShelfBook {
        WeReadShelfBook(
            bookId: bookId,
            title: nil,
            author: nil,
            cover: nil,
            translator: nil,
            category: nil,
            publisher: nil,
            publishTime: nil,
            intro: nil,
            isbn: nil,
            price: nil,
            finished: nil,
            format: nil,
            type: nil,
            readUpdateTime: nil,
            finishReadingTime: nil
        )
    }
}

private struct FatalBookEnricher: BookEnriching {
    func enrich(
        _ draft: BookDraft,
        mode: EnrichmentMode,
        localAuthorDescription: String?
    ) async -> EnrichmentOutcome {
        EnrichmentOutcome(
            originalDraft: draft,
            draft: draft,
            aiStatus: .fatalFailure("认证失败")
        )
    }
}

private actor SuccessfulBookEnricher: BookEnriching {
    private(set) var modes: [EnrichmentMode] = []

    func enrich(
        _ draft: BookDraft,
        mode: EnrichmentMode,
        localAuthorDescription: String?
    ) async -> EnrichmentOutcome {
        modes.append(mode)
        let candidate = BookDraft(
            title: "",
            author: "",
            publisher: "AI 出版社",
            aiIntroduction: "自动生成的 AI简介"
        )
        return EnrichmentOutcome(
            originalDraft: draft,
            draft: draft.fillingMissingFields(from: candidate, limitedTo: draft.missingFields),
            aiStatus: .found,
            tokenUsage: AITokenUsage(input: 7, output: 5, total: 12)
        )
    }
}

private actor PausingBookEnricher: BookEnriching {
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var resumeContinuation: CheckedContinuation<Void, Never>?

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func resume() {
        resumeContinuation?.resume()
        resumeContinuation = nil
    }

    func enrich(
        _ draft: BookDraft,
        mode: EnrichmentMode,
        localAuthorDescription: String?
    ) async -> EnrichmentOutcome {
        started = true
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
        await withCheckedContinuation { resumeContinuation = $0 }

        var enriched = draft
        enriched.publisher = "AI 出版社"
        enriched.aiIntroduction = "AI 返回的简介"
        return EnrichmentOutcome(
            originalDraft: draft,
            draft: enriched,
            aiStatus: .found
        )
    }
}

private actor PausingFatalBookEnricher: BookEnriching {
    private var startedTitle: String?
    private var startWaiters: [CheckedContinuation<String, Never>] = []
    private var resumeContinuation: CheckedContinuation<Void, Never>?
    private(set) var callCount = 0

    func waitUntilStarted() async -> String {
        if let startedTitle { return startedTitle }
        return await withCheckedContinuation { startWaiters.append($0) }
    }

    func resume() {
        resumeContinuation?.resume()
        resumeContinuation = nil
    }

    func enrich(
        _ draft: BookDraft,
        mode: EnrichmentMode,
        localAuthorDescription: String?
    ) async -> EnrichmentOutcome {
        callCount += 1
        if callCount == 1 {
            startedTitle = draft.title
            startWaiters.forEach { $0.resume(returning: draft.title) }
            startWaiters.removeAll()
            await withCheckedContinuation { resumeContinuation = $0 }
        }
        return EnrichmentOutcome(
            originalDraft: draft,
            draft: draft,
            aiStatus: .fatalFailure("认证失败")
        )
    }
}

private struct StatusBookEnricher: BookEnriching {
    let status: LookupSourceStatus

    func enrich(
        _ draft: BookDraft,
        mode: EnrichmentMode,
        localAuthorDescription: String?
    ) async -> EnrichmentOutcome {
        EnrichmentOutcome(originalDraft: draft, draft: draft, aiStatus: status)
    }
}

private struct MixedTokenBookEnricher: BookEnriching {
    func enrich(
        _ draft: BookDraft,
        mode: EnrichmentMode,
        localAuthorDescription: String?
    ) async -> EnrichmentOutcome {
        if draft.title == "有 Token" {
            return EnrichmentOutcome(
                originalDraft: draft,
                draft: draft,
                aiStatus: .found,
                tokenUsage: AITokenUsage(input: 7, output: 5, total: 12)
            )
        }
        return EnrichmentOutcome(
            originalDraft: draft,
            draft: draft,
            aiStatus: .notAttempted,
            tokenUsage: .unknown
        )
    }
}

private final class LockedProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [WeReadSyncService.SyncProgress] = []

    var values: [WeReadSyncService.SyncProgress] {
        lock.withLock { storage }
    }

    func record(_ progress: WeReadSyncService.SyncProgress) {
        lock.withLock { storage.append(progress) }
    }
}

private actor CoverDownloadRecorder {
    private(set) var urls: [String] = []

    func fetch(_ url: String, in container: ModelContainer) -> Data {
        urls.append(url)
        if url == "changed" || url == "archiving" {
            let context = ModelContext(container)
            if let book = try? context.fetch(FetchDescriptor<Book>(
                predicate: #Predicate { $0.wereadBookId == url }
            )).first {
                if url == "changed" { book.coverImageURL = "replacement" }
                if url == "archiving" { book.isArchived = true }
                try? context.save()
            }
        }
        return Data(url.utf8)
    }
}
