import Foundation
import Testing
import SwiftUI
import SwiftData
@testable import PersonalLibrary

@MainActor
@Suite("添加页 ISBN 查询与扫码")
struct AddBookISBNLookupTests {
    private let isbn = "9780000000019"

    private func metadata(_ title: String = "来源书名", cover: String? = nil) -> ISBNLookupResult {
        ISBNLookupResult(title: title, author: "来源作者", publisher: "来源出版社", publishDate: "2020-01",
                         totalPages: 182, price: "49", bookDescription: "来源简介", authorDescription: nil,
                         translator: "来源译者", coverImageURL: cover, isbn: isbn, doubanURL: nil)
    }

    @Test("每次扫码完成都交给添加页，包括再次扫到同一 ISBN")
    func scannerReportsRepeatedISBNs() {
        var scans: [String] = []
        var showing = true
        let scanner = BarcodeScannerView(isPresented: Binding(get: { showing }, set: { showing = $0 })) {
            scans.append($0)
        }
        let coordinator = scanner.makeCoordinator()
        coordinator.didFindBarcode(isbn)
        #expect(!showing)
        coordinator.didFindBarcode(isbn)  // One last frame delivered after this sheet closed.
        #expect(scans == [isbn])
        showing = true
        coordinator.didFindBarcode(isbn)
        #expect(scans == [isbn, isbn])
        #expect(!showing)
    }

    @Test("扫码先采用 ISBN 书目并处理封面，再用同一张表单进行一次 AI 补全",
          arguments: [true, false])
    func aiFollowsScannedMetadataAndCover(coverSucceeds: Bool) async {
        let form = AddBookISBNForm()
        form.fields.isbn = isbn
        var stages: [String] = []
        await form.lookup(isbn: isbn, fetch: { _ in
            stages.append("书目")
            return metadata(cover: "封面")
        }, download: { _ in
            stages.append("封面")
            return coverSucceeds ? Data([1]) : nil
        }, localAuthorDescription: { _ in nil }, afterScan: {
            stages.append("AI")
            #expect(form.fields.publisher == "来源出版社")
            #expect(form.fields.coverImageData == (coverSucceeds ? Data([1]) : nil))
            let before = BookDraft(title: form.fields.title, author: form.fields.author, isbn: form.fields.isbn)
            var after = before
            after.aiIntroduction = "对应当前版本的简介"
            form.applyEnrichedDraft(EnrichmentOutcome(originalDraft: before, draft: after))
        })
        #expect(stages == ["书目", "封面", "AI"])
        #expect(form.fields.bookIntroduction == "对应当前版本的简介")
    }

    @Test("扫码资料先到时等待自动补全，明确停止后可直接保存已有书名作者")
    func scannedFieldsStayAvailableWhenStoppingBeforeAI() async {
        let form = AddBookISBNForm()
        form.fields.isbn = isbn
        var aiStarted = false
        await form.lookup(isbn: isbn, fetch: { _ in metadata(cover: "封面") }, download: { _ in
            #expect(form.fields.title == "来源书名")
            #expect(!form.canSave)
            form.invalidate()
            #expect(form.canSave)
            return nil
        }, localAuthorDescription: { _ in nil }, afterScan: { aiStarted = true })
        #expect(!aiStarted)
        #expect(form.fields.author == "来源作者")
    }

    @Test("无目录记录时只用图书条码自动查 AI", arguments: ["9780000000019", "4006381333931", "12345670"])
    func aiFallbackUsesBookBarcode(_ barcode: String) async {
        let form = AddBookISBNForm()
        form.fields.isbn = barcode
        var requests: [String] = []
        await form.lookup(isbn: barcode, fetch: { _ in nil }, download: { _ in nil },
                          localAuthorDescription: { _ in nil }, afterScan: { requests.append(form.fields.isbn) })
        #expect(requests == (barcode == isbn ? [isbn] : []))
    }

    @Test("重新扫码、换载体、退出或取消的旧查询都不会在下载结束后发出 AI 请求",
          arguments: ["重扫同本", "换载体", "离开", "取消"])
    func staleScanCannotStartAI(_ event: String) async {
        let form = AddBookISBNForm()
        form.fields.isbn = isbn
        var completions: [String] = []
        await form.lookup(isbn: isbn, fetch: { _ in
            if event == "取消" { throw CancellationError() }
            return metadata(cover: "封面")
        }, download: { _ in
            switch event {
            case "重扫同本":
                await form.lookup(isbn: isbn, fetch: { _ in self.metadata() }, download: { _ in nil },
                                  localAuthorDescription: { _ in nil }, afterScan: { completions.append("新扫描") })
            case "换载体": form.fields.bookType = .ebook
            default: form.invalidate()
            }
            return Data([1])
        }, localAuthorDescription: { _ in nil }, afterScan: { completions.append("已取消的扫描") })
        #expect(completions == (event == "重扫同本" ? ["新扫描"] : []))
        #expect(!form.isWaitingForScanAI)
    }

    @Test("等待查询时保留用户改动的原始文本，仍填写没有改动的字段")
    func metadataPreservesConcurrentEdits() async {
        let form = AddBookISBNForm()
        form.fields.isbn = isbn
        form.fields.translator = "原译者"
        await form.lookup(isbn: isbn, fetch: { _ in
            form.fields.publisher = "我填写的出版社"
            form.fields.totalPages = "12?"
            form.fields.publishDateText = "199"
            form.fields.translator = ""
            return metadata()
        }, download: { _ in nil }, localAuthorDescription: { _ in "本地作者简介" })
        #expect(form.fields.title == "来源书名")
        #expect(form.fields.publisher == "我填写的出版社")
        #expect(form.fields.totalPages == "12?")
        #expect(form.fields.publishDateText == "199")
        #expect(form.fields.translator.isEmpty)
        #expect(form.fields.authorDescription == "本地作者简介")
        #expect(!form.isLookingUp)
    }

    @Test("更换 ISBN 或载体后忽略旧查询的结果和错误提示", arguments: [false, true])
    func switchedBookRejectsResult(changeMedium: Bool) async {
        let form = AddBookISBNForm()
        form.fields.isbn = isbn
        await form.lookup(isbn: isbn, fetch: { _ in
            if changeMedium { form.fields.bookType = .audiobook } else { form.fields.isbn = "9780000000026" }
            return metadata(cover: "旧封面")
        }, download: { _ in Data([1]) }, localAuthorDescription: { _ in nil })
        #expect(form.fields.title.isEmpty)
        #expect(form.fields.coverImageData == nil)
        #expect(form.lookupError == nil)
    }

    @Test("同一 ISBN 的新扫码完成后，先发请求不能替换新结果")
    func oldRequestCannotReplaceNewScan() async {
        let form = AddBookISBNForm()
        form.fields.isbn = isbn
        await form.lookup(isbn: isbn, fetch: { _ in
            await form.lookup(isbn: isbn, fetch: { _ in metadata("新扫码结果") },
                              download: { _ in nil }, localAuthorDescription: { _ in nil })
            return metadata("已过时的查询")
        }, download: { _ in nil }, localAuthorDescription: { _ in nil })
        #expect(form.fields.title == "新扫码结果")
        #expect(!form.isLookingUp)
    }

    @Test("换扫另一本书时清除前书的自动资料和封面，保留手动改写的字段")
    func completedLookupBelongsToScannedISBN() async {
        let form = AddBookISBNForm()
        form.fields.isbn = isbn
        var first = metadata("甲书", cover: "甲封面")
        first.doubanURL = "https://book.douban.com/subject/1/"
        await form.lookup(isbn: isbn, fetch: { _ in first }, download: { _ in Data([2]) },
                          localAuthorDescription: { _ in "甲书作者简介" })
        form.fields.translator = "手改译者"
        form.fields.isbn = "9780000000026"
        let second = ISBNLookupResult(title: "乙书", author: "乙作者", translator: "来源乙译者", isbn: form.fields.isbn)
        await form.lookup(isbn: form.fields.isbn, fetch: { _ in second }, download: { _ in nil },
                          localAuthorDescription: { _ in nil })
        #expect(form.fields.title == "乙书")
        #expect(form.fields.translator == "手改译者")
        #expect(form.fields.totalPages.isEmpty)
        #expect(form.fields.authorDescription.isEmpty)
        #expect(form.fields.doubanURL == nil)
        #expect(form.fields.coverImageURL == nil)
        #expect(form.fields.coverImageData == nil)
    }

    @Test("切换 ISBN 时清理 AI 自动填入的介绍，并保留手动更正的简介及自选封面")
    func switchingAfterAIFill() {
        let form = AddBookISBNForm()
        form.fields.isbn = isbn
        let original = BookDraft(title: "", author: "", isbn: isbn)
        var candidate = original
        candidate.aiIntroduction = "甲书 AI 介绍"
        candidate.bookDescription = "甲书来源简介"
        form.applyEnrichedDraft(EnrichmentOutcome(originalDraft: original, draft: candidate))
        #expect(form.fields.bookIntroduction == "甲书 AI 介绍")
        form.fields.bookDescription = "手改简介"
        form.selectCover(Data([3]))
        form.fields.isbn = "9780000000026"
        #expect(form.fields.bookIntroduction.isEmpty)
        #expect(form.fields.bookDescription == "手改简介")
        #expect(form.fields.coverImageData == Data([3]))
    }

    @Test("查询其他图书后，之前的失败不覆盖新状态")
    func staleErrorStaysWithOriginalBook() async {
        let form = AddBookISBNForm()
        form.fields.isbn = isbn
        await form.lookup(isbn: isbn, fetch: { _ in
            form.fields.isbn = "9780000000026"
            throw URLError(.notConnectedToInternet)
        }, download: { _ in nil }, localAuthorDescription: { _ in nil })
        #expect(form.lookupError == nil)
    }

    @Test("元数据请求期间选了封面，便不再下载来源封面")
    func manualCoverBeforeMetadataSkipsDownload() async {
        let form = AddBookISBNForm()
        form.fields.isbn = isbn
        var downloads = 0
        await form.lookup(isbn: isbn, fetch: { _ in
            form.selectCover(Data([7]))
            return metadata(cover: "来源封面")
        }, download: { _ in
            downloads += 1
            return Data([1])
        }, localAuthorDescription: { _ in nil })
        #expect(downloads == 0)
        #expect(form.fields.coverImageData == Data([7]))
        #expect(form.fields.coverImageURL == nil)
        #expect(form.fields.title == "来源书名")
    }

    @Test("当前图书仍未选封面时保留查询取得的图像和来源地址")
    func acceptsCoverForCurrentBook() async {
        let form = AddBookISBNForm()
        form.fields.isbn = isbn
        await form.lookup(isbn: isbn, fetch: { _ in metadata(cover: "来源封面") },
                          download: { _ in Data([2]) }, localAuthorDescription: { _ in nil })
        #expect(form.fields.coverImageData == Data([2]))
        #expect(form.fields.coverImageURL == "来源封面")
    }

    @Test("书目记录没有图片地址时，补全仍按当前书目取封面并随表单保留")
    func enrichmentFindsMissingCover() async {
        let form = AddBookISBNForm()
        form.fields.isbn = "9787577806365"
        form.fields.title = "小动物学历史"
        form.fields.author = "李鸣飞"
        let image = Data([3, 4])
        let status = await form.fetchMissingCover(mode: .aiOnly) { fields in
            #expect(fields.coverImageURL == nil)
            #expect(fields.isbn == "9787577806365")
            return .found(image)
        }
        #expect(status == .found)
        #expect(form.fields.coverImageData == image)
        form.fields.isbn = self.isbn
        #expect(form.fields.coverImageData == nil)
    }

    @Test("手动改成另一本书后，已补到的目录封面不能留给新书")
    func changingBookAfterCoverEnrichment() async {
        let form = AddBookISBNForm()
        form.fields.title = "小动物学历史"
        form.fields.author = "李鸣飞"
        _ = await form.fetchMissingCover(mode: .full) { _ in .found(Data([1])) }
        form.fields.title = "另一本书"
        #expect(form.fields.coverImageData == nil)
    }

    @Test("新增页书目联网查询受阻时保留原因和手填资料")
    func showsCoverNetworkIssue() async {
        let form = AddBookISBNForm()
        form.fields.title = "小动物学历史"
        let status = await form.fetchMissingCover(mode: .full) { _ in .unavailable(.blockedAddress) }
        #expect(status == .unavailable(.blockedAddress))
        #expect(status?.notice?.contains("DNS") == true)
        #expect(form.fields.title == "小动物学历史")
        #expect(form.fields.coverImageData == nil)
    }

    @Test("有自选封面或只生成简介时跳过取图，查找期间手选也优先")
    func coverEnrichmentRespectsScopeAndSelection() async {
        let form = AddBookISBNForm()
        form.fields.isbn = isbn
        var requests = 0
        let manual = Data([5])
        func fetch(_ fields: ISBNLookupFields) async -> CatalogCoverLookupResult {
            requests += 1
            form.selectCover(manual)
            return .found(Data([6]))
        }
        #expect(await form.fetchMissingCover(mode: .aiIntroductionOnly, fetch: fetch) == nil)
        #expect(await form.fetchMissingCover(mode: .aiBibliographyOnly, fetch: fetch) == nil)
        #expect(await form.fetchMissingCover(mode: .full, fetch: fetch) == nil)
        #expect(requests == 1)
        #expect(form.fields.coverImageData == manual)
    }

    @Test("添加图书遇到存储错误后保留表单并可重试，成功落库后只关闭一次")
    func saveWaitsForStorageAndCanRetry() async throws {
        let form = AddBookISBNForm()
        form.fields.title = "待保存"
        let state = AddBookSaveState()
        var closed = 0
        let first = try #require(state.start(onSaved: { closed += 1 }) {
            throw CocoaError(.fileWriteOutOfSpace)
        })
        #expect(state.isSaving)
        #expect(state.start(onSaved: { closed += 1 }) {} == nil)
        await first.value
        #expect(closed == 0)
        #expect(state.error?.isEmpty == false)
        #expect(form.fields.title == "待保存")
        #expect(!state.isSaving)
        var written = false
        let retry = try #require(state.start(onSaved: {
            #expect(written)
            closed += 1
        }) { written = true })
        await retry.value
        #expect(closed == 1)
        #expect(state.error == nil)
    }

    @Test("只改评分时保留后台补入的简介、阅读时间、书架和标签，标签增删按差量合并")
    func editingRatingPreservesConcurrentChanges() throws {
        let schema = Schema([Book.self, Bookshelf.self, PersonalLibrary.Tag.self, ReadingRecord.self, ImportRecord.self])
        let container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        let context = ModelContext(container)
        let book = Book(title: "书", author: "作者")
        book.tags = [PersonalLibrary.Tag(name: "初始")]
        context.insert(book)
        try context.save()
        let original = EditBookValues(draft: BookDraft(book: book), doubanURL: nil, bookType: .paper,
                                      status: .idle, shelfID: nil, tagNames: ["初始"])
        var edits = original
        edits.draft.rating = 4
        let timestamp = Date(timeIntervalSince1970: 500)
        book.status = .finished
        book.finishedDate = timestamp
        book.statusChangedDate = timestamp
        book.bookIntroduction = "后来核实的简介"
        book.tags?.append(PersonalLibrary.Tag(name: "同步"))
        book.bookshelf = Bookshelf(name: "新书架")
        try context.save()
        let id = book.persistentModelID
        try edits.save(changedFrom: original, id: id, in: context)
        #expect(book.rating == 4)
        let verification = ModelContext(container)
        let latest = try #require(verification.fetch(FetchDescriptor<Book>()).first)
        #expect(latest.rating == 4)
        #expect(latest.bookIntroduction == "后来核实的简介")
        #expect(latest.status == .finished)
        #expect(latest.statusChangedDate == timestamp)
        #expect(latest.finishedDate == timestamp)
        #expect(latest.bookshelf?.name == "新书架")
        #expect(Set((latest.tags ?? []).map(\.name)) == ["初始", "同步"])
        edits.tagNames = ["自选"]
        try edits.save(changedFrom: original, id: id, in: context)
        let verificationAfterTags = ModelContext(container)
        let afterTags = try #require(verificationAfterTags.fetch(FetchDescriptor<Book>()).first)
        #expect(Set((afterTags.tags ?? []).map(\.name)) == ["自选", "同步"])
    }

    @Test("网络封面返回时保留在下载期间选择的本地封面")
    func downloadedCoverPreservesManualChoice() async {
        let form = AddBookISBNForm()
        form.fields.isbn = isbn
        await form.lookup(isbn: isbn, fetch: { _ in metadata(cover: "来源封面") }, download: { _ in
            form.selectCover(Data([8]))
            return Data([1])
        }, localAuthorDescription: { _ in nil })
        #expect(form.fields.coverImageData == Data([8]))
        #expect(form.fields.coverImageURL == nil)
    }
}
