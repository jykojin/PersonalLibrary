import Foundation
import Testing
import SwiftData
import UIKit
import SwiftUI
@testable import PersonalLibrary

@Suite("列表和启动时的封面读取")
@MainActor
struct CatalogCoverFetchTests {
    @Test("归档列表的缺失封面保持本地显示")
    func archivedRowSkipsCatalog() async throws {
        let book = Book(title: "归档样本", author: "作者", coverImageURL: "https://img1.doubanio.com/cover.jpg")
        book.isArchived = true
        let snapshot = try #require(await BookCoverSnapshot.read(for: book))
        let server = CatalogFixtureServer([:])
        let service = CoverFetchService(hostResolver: CatalogFixtureDNS(), transport: server, waitForDouban: {})
        _ = await snapshot.lookupCover(for: book, using: service)
        #expect(await server.visits.isEmpty)
    }

    @Test("目录首跳期间归档的书不继续访问图片重定向或书名搜索", arguments: [false, true])
    func archiveDuringCoverRequest(startsInBackground: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try StorageManager.openDiskContainer(at: root.appendingPathComponent("PersonalLibrary.store"), cloud: .none)
        let first = "https://img1.doubanio.com/first.jpg"
        let next = "https://img2.doubanio.com/next.jpg"
        let book = Book(title: "合成书目", author: "作者", coverImageURL: first)
        library.mainContext.insert(book)
        try library.mainContext.save()
        let server = CatalogFixtureServer([first: .redirect(next), next: .body(makeCover())]) {
            book.isArchived = true
            do { try library.mainContext.save() } catch { Issue.record(error) }
        }
        let service = CoverFetchService(hostResolver: CatalogFixtureDNS(), transport: server, waitForDouban: {})
        if startsInBackground {
            let target = try #require(StartupCoverTarget(book))
            #expect(await target.download(in: library, using: service) == false)
        } else {
            let snapshot = try #require(await BookCoverSnapshot.read(for: book))
            #expect(await snapshot.lookupCover(for: book, using: service) == .cancelled)
        }
        #expect(await server.visits.map(\.url) == [first])
    }

    @Test("书单的目录路由不包含通用文件存储，换站时仍检查目的地")
    func automaticCatalogRoutes() async {
        let direct = "https://img1.doubanio.com/cover.jpg"
        let storage = "https://storage.googleapis.com/sample-catalog/demo.jpg"
        let server = CatalogFixtureServer([direct: .redirect(storage), storage: .body(makeCover())])
        let service = CoverFetchService(hostResolver: CatalogFixtureDNS(), transport: server, waitForDouban: {})
        _ = await service.lookupCover(coverImageURL: storage, isbn: nil, doubanURL: nil, title: nil, author: nil)
        _ = await service.lookupCover(coverImageURL: direct, isbn: nil, doubanURL: nil, title: nil, author: nil)
        #expect(await server.visits.map(\.url) == [direct])
    }
    enum StartupEdit: CaseIterable { case archive, title, author, isbn, doubanURL, coverURL, photo, deletion, none }

    @Test("排队后归档的书跳过后台封面请求")
    func skipArchivedStartupRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try StorageManager.openDiskContainer(at: root.appendingPathComponent("PersonalLibrary.store"), cloud: .none)
        let url = "https://img1.doubanio.com/queued.jpg"
        let book = Book(title: "排队中的书", author: "作者", coverImageURL: url)
        library.mainContext.insert(book)
        try library.mainContext.save()
        let target = try #require(StartupCoverTarget(book))
        book.isArchived = true
        try library.mainContext.save()
        let server = CatalogFixtureServer([url: .body(makeCover())])
        let service = CoverFetchService(hostResolver: CatalogFixtureDNS(), transport: server)
        #expect(await target.download(in: library, using: service) == false)
        #expect(await server.visits.isEmpty)
    }

    @Test("下载期间编辑书目或设置封面时保留当前记录", arguments: StartupEdit.allCases)
    func verifyStartupCoverAtCommit(_ edit: StartupEdit) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try StorageManager.openDiskContainer(at: root.appendingPathComponent("PersonalLibrary.store"), cloud: .none)
        let url = "https://img1.doubanio.com/queued.jpg"
        let book = Book(title: "合成图册", author: "作者", coverImageURL: url)
        library.mainContext.insert(book)
        try library.mainContext.save()
        let target = try #require(StartupCoverTarget(book))
        let downloaded = makeCover(width: 32)
        let chosen = makeCover(width: 49)
        let server = CatalogFixtureServer([url: .body(downloaded)]) {
            switch edit {
            case .archive: book.isArchived = true
            case .title: book.title = "编辑过的标题"
            case .author: book.author = "另一位作者"
            case .isbn: book.isbn = "9787500000000"
            case .doubanURL: book.doubanURL = "https://book.douban.com/subject/33/"
            case .coverURL: book.coverImageURL = "https://img2.doubanio.com/new.jpg"
            case .photo: book.coverImageData = chosen
            case .deletion: library.mainContext.delete(book)
            case .none: return
            }
            do { try library.mainContext.save() } catch { Issue.record(error) }
        }
        let service = CoverFetchService(hostResolver: CatalogFixtureDNS(), transport: server)
        let wrote = await target.download(in: library, using: service)
        #expect(wrote == (edit == .none))
        #expect(await server.visits.count == 1)
        let savedBooks = try ModelContext(library).fetch(FetchDescriptor<Book>())
        if edit == .deletion {
            #expect(savedBooks.isEmpty)
        } else {
            let saved = try #require(savedBooks.first)
            #expect(saved.coverImageData == (edit == .none ? downloaded : edit == .photo ? chosen : nil))
        }
    }

    @Test("直链封面带豆瓣桌面请求头，允许换到受支持的图片 CDN")
    func directCover() async {
        let initial = "https://img1.doubanio.com/view/subject/l/public/cover.jpg"
        let target = "https://img2.doubanio.com/cover.jpg?size=large"
        let cover = makeCover()
        let server = CatalogFixtureServer([initial: .redirect(target), target: .body(cover)])
        let service = CoverFetchService(hostResolver: CatalogFixtureDNS(), transport: server)
        let result = await service.fetchCoverThrottled(coverImageURL: "https://img1.doubanio.com/lpic/cover.jpg",
            isbn: nil, doubanURL: nil, title: nil, author: nil)
        #expect(result == cover)
        let visits = await server.visits
        #expect(visits.map(\.url) == [initial, target])
        #expect(visits.allSatisfy { $0.agent?.contains("Macintosh") == true })
        #expect(visits.allSatisfy { $0.referer == "https://book.douban.com/" })
        #expect(visits.map(\.limit) == [5 * 1024 * 1024, 5 * 1024 * 1024])
    }

    @Test("图书页面按 HTML 读取，再按独立的图片限额加载页面封面")
    func pageCover() async {
        let page = "https://book.douban.com/subject/123/"
        let picture = "https://img3.doubanio.com/view/subject/l/public/s123.jpg"
        let cover = makeCover()
        let html = #"<html><meta property="og:image" content="https://img3.doubanio.com/view/subject/l/public/s123.jpg"></html>"#
        let server = CatalogFixtureServer([page: .body(Data(html.utf8)), picture: .body(cover)])
        let service = CoverFetchService(hostResolver: CatalogFixtureDNS(), transport: server)
        #expect(await service.fetchCoverFromDouban(doubanURL: page) == cover)
        let visits = await server.visits
        #expect(visits.map(\.url) == [page, picture])
        #expect(visits.map(\.limit) == [2_000_000, 5 * 1024 * 1024])
        #expect(visits.first?.accept == "text/html,application/xhtml+xml")
        #expect(visits.last?.referer == "https://book.douban.com")
        #expect(visits.allSatisfy { $0.agent?.contains("Macintosh") == true })
    }

    @Test("按书名搜索时独立限制建议列表，再获取匹配版本的大图")
    func searchCover() async {
        let search = "https://book.douban.com/j/subject_suggest?q=Atlas"
        let picture = "https://img3.doubanio.com/view/subject/l/public/s42.jpg"
        let json = #"[{"type":"b","title":"Atlas","author_name":"Chen","pic":"https://img3.doubanio.com/view/subject/s/public/s42.jpg"}]"#
        let cover = makeCover()
        let server = CatalogFixtureServer([search: .body(Data(json.utf8)), picture: .body(cover)])
        let service = CoverFetchService(hostResolver: CatalogFixtureDNS(), transport: server)
        #expect(await service.fetchCoverFromDoubanSearch(title: "Atlas", author: "Chen") == cover)
        let visits = await server.visits
        #expect(visits.map(\.url) == [search, picture])
        #expect(visits.map(\.limit) == [512 * 1024, 5 * 1024 * 1024])
        #expect(visits.first?.agent?.contains("Macintosh") == true)
        #expect(visits.first?.referer == nil)
    }

    @Test("直链换到未收录的供应商时，使用书目已有的豆瓣页面封面")
    func fallbackToCatalogCover() async {
        let directURL = "https://img1.doubanio.com/first.jpg"
        let partnerURL = "https://partner.example/new.jpg"
        let page = "https://book.douban.com/subject/24/"
        let picture = "https://img3.doubanio.com/page-cover.jpg"
        let html = #"<meta property="og:image" content="https://img3.doubanio.com/page-cover.jpg">"#
        let expected = makeCover(width: 48)
        let server = CatalogFixtureServer([
            directURL: .redirect(partnerURL), partnerURL: .body(makeCover(width: 32)),
            page: .body(Data(html.utf8)), picture: .body(expected)
        ])
        let service = CoverFetchService(hostResolver: CatalogFixtureDNS(), transport: server)
        let result = await service.fetchCoverThrottled(coverImageURL: directURL, isbn: nil,
            doubanURL: page, title: nil, author: nil)
        #expect(result == expected)
        #expect(await server.visits.map(\.url) == [directURL, page, picture])
    }

    @Test("后台保存新封面后，列表可读到该书最新的本地图片")
    func savedListCover() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try StorageManager.openDiskContainer(at: root.appendingPathComponent("PersonalLibrary.store"), cloud: .none)
        let book = Book(title: "合成图册", author: "作者")
        book.coverImageData = makeCover(width: 32)
        library.mainContext.insert(book)
        try library.mainContext.save()

        let writer = ModelContext(library)
        let edited = try #require(writer.fetch(FetchDescriptor<Book>()).first)
        edited.coverImageData = makeCover(width: 43)
        try writer.save()

        guard case let .stored(image) = await BookRowView.storedCover(for: book) else {
            Issue.record("应显示已保存的本地图片")
            return
        }
        #expect(image?.size.width == 43)
    }

    @Test("新书与正在编辑的本地封面在保存前也能显示")
    func pendingListCover() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try StorageManager.openDiskContainer(at: root.appendingPathComponent("PersonalLibrary.store"), cloud: .none)
        let book = Book(title: "正在编辑的图册", author: "作者")
        func expectWidth(_ width: CGFloat) async {
            guard case let .stored(image) = await BookRowView.storedCover(for: book) else {
                Issue.record("应显示尚未保存的封面")
                return
            }
            #expect(image?.size.width == width)
        }

        book.coverImageData = makeCover(width: 28)
        library.mainContext.insert(book)
        await expectWidth(28)
        try library.mainContext.save()
        book.coverImageData = makeCover(width: 40)
        await expectWidth(40)
    }

    @Test("同名同作者的两本书分别显示各自手选的封面")
    func sameTitleCoversStaySeparate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try StorageManager.openDiskContainer(at: root.appendingPathComponent("PersonalLibrary.store"), cloud: .none)
        let first = Book(title: "同一本图册", author: "同一作者")
        let second = Book(title: first.title, author: first.author)
        let withoutCover = Book(title: first.title, author: first.author)
        first.coverImageData = makeCover(width: 31)
        second.coverImageData = makeCover(width: 47)
        for book in [first, second, withoutCover] { library.mainContext.insert(book) }
        try library.mainContext.save()
        let firstCover = try #require(await BookCoverSnapshot.read(for: first))
        firstCover.cache(try #require(firstCover.image))
        let secondCover = try #require(await BookCoverSnapshot.read(for: second))
        #expect(secondCover.image?.size.width == 47)
        #expect(secondCover.displayData == second.coverImageData)
        let empty = try #require(await BookCoverSnapshot.read(for: withoutCover))
        #expect(empty.image == nil)
        #expect(empty.displayData == nil)
    }

    @Test("已预热的自选封面被另一上下文替换或清除后，三个页面读取最新内容")
    func warmedCoverTracksCommittedReplacement() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try StorageManager.openDiskContainer(at: root.appendingPathComponent("PersonalLibrary.store"), cloud: .none)
        let book = Book(title: "图册", author: "作者")
        book.coverImageData = makeCover(width: 31)
        library.mainContext.insert(book)
        try library.mainContext.save()
        let old = try #require(await BookCoverSnapshot.read(for: book))
        old.cache(try #require(old.image))

        let writer = ModelContext(library)
        let saved = try #require(writer.fetch(FetchDescriptor<Book>()).first)
        let replacement = makeCover(width: 48)
        saved.coverImageData = replacement
        try writer.save()

        let updated = try #require(await BookCoverSnapshot.read(for: book))
        #expect(updated.image?.size.width == 48)
        #expect(updated.displayData == replacement)
        updated.cache(try #require(updated.image))
        saved.coverImageData = nil
        try writer.save()
        let cleared = try #require(await BookCoverSnapshot.read(for: book))
        #expect(cleared.image == nil)
        #expect(cleared.displayData == nil)
    }

    @Test("更换封面来源时旧的暖缓存与尚未返回的旧图片均失效")
    func changedSourceDiscardsOldDownload() async throws {
        let oldURL = "https://img1.doubanio.com/old.jpg"
        let newURL = "https://img2.doubanio.com/new.jpg"
        let book = Book(title: "合成书目", author: "作者", coverImageURL: oldURL)
        let oldCover = makeCover(width: 33)
        let old = try #require(await BookCoverSnapshot.read(for: book))
        old.cache(try #require(UIImage(data: oldCover)))
        let server = CatalogFixtureServer([oldURL: .body(oldCover)]) { book.coverImageURL = newURL }
        let service = CoverFetchService(hostResolver: CatalogFixtureDNS(), transport: server)
        #expect(await old.download(for: book, using: service) == nil)
        let changed = try #require(await BookCoverSnapshot.read(for: book))
        #expect(changed.image == nil)
        #expect(changed.displayData == nil)
    }

    @Test("页面保持打开时能收到另一上下文提交的本书变更")
    func visibleCoverRefreshesAfterSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try StorageManager.openDiskContainer(at: root.appendingPathComponent("PersonalLibrary.store"), cloud: .none)
        let book = Book(title: "正在显示的图册", author: "作者")
        book.coverImageData = makeCover(width: 32)
        library.mainContext.insert(book)
        try library.mainContext.save()

        var mounted = false
        var refreshed = false
        let view = Color.clear.onAppear { mounted = true }.onBookCoverChange(book) { refreshed = true }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        defer { window.isHidden = true }
        for _ in 0..<40 where !mounted { try await Task.sleep(for: .milliseconds(25)) }
        try #require(mounted)

        let writer = ModelContext(library)
        let saved = try #require(writer.fetch(FetchDescriptor<Book>()).first)
        saved.notes = "与封面无关的笔记"
        try writer.save()
        try await Task.sleep(for: .milliseconds(150))
        #expect(!refreshed)
        refreshed = false
        saved.coverImageData = makeCover(width: 45)
        try writer.save()
        for _ in 0..<40 where !refreshed { try await Task.sleep(for: .milliseconds(25)) }
        #expect(refreshed)
    }

    @Test("只保存书目信息时，后续提交的自选封面不会被旧编辑页写回")
    func editingMetadataPreservesLaterCover() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try StorageManager.openDiskContainer(at: root.appendingPathComponent("PersonalLibrary.store"), cloud: .none)
        let book = Book(title: "编辑笔记", author: "作者")
        book.coverImageData = makeCover(width: 29)
        library.mainContext.insert(book)
        try library.mainContext.save()
        let writer = ModelContext(library)
        let saved = try #require(writer.fetch(FetchDescriptor<Book>()).first)
        saved.coverImageData = makeCover(width: 42)
        try writer.save()
        let fresh = try #require(await BookCoverSnapshot.read(for: book))
        book.notes = "只修改笔记"
        EditBookView.applyCoverChanges(to: book, data: nil, edited: false, preview: nil, fresh: fresh)
        let latest = makeCover(width: 53)
        saved.coverImageData = latest
        try writer.save()
        try library.mainContext.save()
        let result = try #require(ModelContext(library).fetch(FetchDescriptor<Book>()).first)
        #expect(result.coverImageData == latest)
        #expect(result.notes == "只修改笔记")
    }

    enum EditCoverChange: CaseIterable { case none, archive, replacement }

    @Test("编辑页取得的目录封面只随尚在书库且仍缺封面的书保存", arguments: EditCoverChange.allCases)
    func saveEnrichedCover(change: EditCoverChange) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try StorageManager.openDiskContainer(at: root.appendingPathComponent("PersonalLibrary.store"), cloud: .none)
        let url = "https://img1.doubanio.com/history.jpg"
        let book = Book(title: "小动物学历史", author: "李鸣飞", isbn: "9787577806365", coverImageURL: url)
        library.mainContext.insert(book)
        try library.mainContext.save()
        let original = EditBookValues(draft: BookDraft(book: book), doubanURL: nil, bookType: .paper,
                                      status: .idle, shelfID: nil, tagNames: [])
        let source = try #require(await BookCoverSnapshot.read(for: book))
        let expected = makeCover(width: 58)
        let server = CatalogFixtureServer([url: .body(expected)])
        let service = CoverFetchService(hostResolver: CatalogFixtureDNS(), transport: server)
        let image = try #require(await source.download(for: book, using: service))
        let replacement = makeCover(width: 45)
        if change != .none {
            let writer = ModelContext(library)
            let stored = try #require(writer.fetch(FetchDescriptor<Book>()).first)
            if change == .archive { stored.isArchived = true }
            if change == .replacement { stored.coverImageData = replacement }
            try writer.save()
        }
        try original.save(changedFrom: original, id: book.persistentModelID, in: library.mainContext,
                          coverData: image, coverSource: EditBookCoverPreview(source: source, identity: original.draft.identity))
        let saved = try #require(ModelContext(library).fetch(FetchDescriptor<Book>()).first)
        switch change {
        case .none: #expect(saved.coverImageData == expected)
        case .archive: #expect(saved.coverImageData == nil)
        case .replacement: #expect(saved.coverImageData == replacement)
        }
    }

    @Test("按编辑后的书名作者查封面，保存时不会沿用旧书的直链")
    func enrichCorrectedBookCover() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try StorageManager.openDiskContainer(at: root.appendingPathComponent("PersonalLibrary.store"), cloud: .none)
        let oldURL = "https://img1.doubanio.com/old.jpg"
        let book = Book(title: "原书", author: "原作者", coverImageURL: oldURL)
        library.mainContext.insert(book)
        try library.mainContext.save()
        let original = EditBookValues(draft: BookDraft(book: book), doubanURL: nil, bookType: .paper,
                                      status: .idle, shelfID: nil, tagNames: [])
        var edited = original
        edited.draft.title = "Atlas"
        edited.draft.author = "Chen"
        let source = try #require(await BookCoverSnapshot.read(for: book))
        let newURL = "https://img2.doubanio.com/atlas.jpg"
        let expected = makeCover(width: 61)
        let json = #"[{"type":"b","title":"Atlas","author_name":"Chen","pic":"https://img2.doubanio.com/atlas.jpg"}]"#
        let server = CatalogFixtureServer([oldURL: .body(makeCover(width: 32)), newURL: .body(expected),
            "https://book.douban.com/j/subject_suggest?q=Atlas": .body(Data(json.utf8))])
        let service = CoverFetchService(hostResolver: CatalogFixtureDNS(), transport: server)
        let image = try #require(await source.download(for: book, matching: edited.draft.identity, using: service))
        try edited.save(changedFrom: original, id: book.persistentModelID, in: library.mainContext,
                        coverData: image, coverSource: EditBookCoverPreview(source: source, identity: edited.draft.identity))
        let saved = try #require(ModelContext(library).fetch(FetchDescriptor<Book>()).first)
        #expect(saved.coverImageData == expected)
        #expect(await !server.visits.map(\.url).contains(oldURL))
    }

    enum StoredEditCover: CaseIterable { case html, pixel, photo }

    @Test("编辑现有书时，目录网络请求失败不能报告为未匹配到封面")
    func sourceOutageWhileEditing() async throws {
        let book = Book(title: "小动物学历史", author: "李鸣飞", isbn: "9787577806365")
        let snapshot = try #require(await BookCoverSnapshot.read(for: book))
        let unreachable = CatalogFixtureServer([:])
        let service = CoverFetchService(hostResolver: CatalogFixtureDNS(), transport: unreachable, waitForDouban: {})
        let preview = EditBookCoverPreview(source: snapshot, identity: snapshot.identity)
        let result = await preview.resolve(for: book, using: service)
        #expect(result == .unavailable(.network))
        #expect(book.coverImageData == nil)
    }

    @Test("编辑补全可修复旧库中的网页和占位像素，并保留有效照片", arguments: StoredEditCover.allCases)
    func repairStoredEditCover(stored: StoredEditCover) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = try StorageManager.openDiskContainer(at: root.appendingPathComponent("PersonalLibrary.store"), cloud: .none)
        let url = "https://img1.doubanio.com/corrected.jpg"
        let book = Book(title: "小动物学历史", author: "李鸣飞", isbn: "9787577806365", coverImageURL: url)
        let previous: Data
        switch stored {
        case .html: previous = Data(("<html>" + String(repeating: "blocked ", count: 350) + "</html>").utf8)
        case .pixel: previous = makeCover(width: 1, height: 1)
        case .photo: previous = makeCover(width: 52)
        }
        book.coverImageData = previous
        library.mainContext.insert(book)
        try library.mainContext.save()
        let original = EditBookValues(draft: BookDraft(book: book), doubanURL: nil, bookType: .paper,
                                      status: .idle, shelfID: nil, tagNames: [])
        let source = try #require(await BookCoverSnapshot.read(for: book))
        let expected = makeCover(width: 64)
        let server = CatalogFixtureServer([url: .body(expected)])
        let service = CoverFetchService(hostResolver: CatalogFixtureDNS(), transport: server)
        let preview = EditBookCoverPreview(source: source, identity: original.draft.identity)
        switch await preview.resolve(for: book, using: service) {
        case .stored(let existing):
            #expect(stored == .photo && existing == previous)
        case .fetched(let fetched):
            try original.save(changedFrom: original, id: book.persistentModelID, in: library.mainContext,
                              coverData: fetched, coverSource: preview)
        case .notFound, .unavailable, nil:
            Issue.record("编辑补全应返回已有照片或目录中的正确信息")
        }
        let saved = try #require(ModelContext(library).fetch(FetchDescriptor<Book>()).first)
        #expect(saved.coverImageData == (stored == .photo ? previous : expected))
        #expect(await server.visits.count == (stored == .photo ? 0 : 1))
    }

    private func makeCover(width: CGFloat = 32, height: CGFloat = 48) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        return renderer.pngData { context in
            context.cgContext.setFillColor(UIColor.blue.cgColor)
            context.cgContext.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }
}

private struct CatalogFixtureDNS: AIHostAddressResolving {
    func resolve(_ host: String) async throws -> [String] { ["93.184.216.34"] }
}

private actor CatalogFixtureServer: AIPinnedHTTPTransport {
    enum Response {
        case redirect(String)
        case body(Data)
    }

    struct Visit {
        let url: String
        let agent: String?
        let referer: String?
        let accept: String?
        let limit: Int
    }

    let routes: [String: Response]
    private(set) var visits: [Visit] = []
    let beforeResponse: (@MainActor @Sendable () -> Void)?
    init(_ routes: [String: Response], beforeResponse: (@MainActor @Sendable () -> Void)? = nil) {
        self.routes = routes
        self.beforeResponse = beforeResponse
    }

    func data(for request: URLRequest, connectingTo address: String, serverName: String,
              port: UInt16, maximumResponseBytes: Int) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        visits.append(Visit(url: url.absoluteString, agent: request.value(forHTTPHeaderField: "User-Agent"),
            referer: request.value(forHTTPHeaderField: "Referer"), accept: request.value(forHTTPHeaderField: "Accept"),
            limit: maximumResponseBytes))
        await beforeResponse?()
        switch routes[url.absoluteString] {
        case .redirect(let location):
            return (Data(), HTTPURLResponse(url: url, statusCode: 302, httpVersion: "HTTP/1.1",
                                            headerFields: ["Location": location])!)
        case .body(let data):
            return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
        case nil:
            throw URLError(.resourceUnavailable)
        }
    }
}
