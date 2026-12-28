import Foundation
import SwiftData
import Testing
@testable import PersonalLibrary

@MainActor
@Suite("阅读记录保存")
struct ReadingRecordEntryTests {
    let first = Date(timeIntervalSince1970: 1_600_000_000)
    let later = Date(timeIntervalSince1970: 1_602_000_000)

    private var schema: Schema {
        Schema([Book.self, Bookshelf.self, PersonalLibrary.Tag.self, ReadingRecord.self])
    }

    private func library() throws -> ModelContainer {
        try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
    }

    private func addBook(in context: ModelContext) throws -> Book {
        let book = Book(title: "合成书", author: "作者", totalPages: 100)
        context.insert(book)
        try context.save()
        return book
    }

    private func storedBook(_ store: ModelContainer) throws -> Book {
        try #require(try ModelContext(store).fetch(FetchDescriptor<Book>()).first)
    }

    @Test("合著、联合出版的排名和下钻按每本书的单个名称计算")
    func rankingCreditsCountEachBookOnce() {
        let books = [Book(title: "独著", author: "甲", publisher: "甲社"),
                     Book(title: "合著", author: "甲, 乙；甲", publisher: "甲社／乙社")]
        #expect(books.filter { Book.bibliographicNames(in: $0.author).contains("甲") }.count == 2)
        #expect(Book.bibliographicNames(in: books[1].author) == ["甲", "乙"])
        #expect(Book.bibliographicNames(in: books[1].publisher) == ["甲社", "乙社"])
    }

    @Test("未使用的标签改名能保存，目标同名时原标签和关系保留")
    func renameEmptyTagAndRejectCollision() throws {
        let store = try library()
        let context = ModelContext(store)
        let empty = PersonalLibrary.Tag(name: "旧名")
        let taken = PersonalLibrary.Tag(name: "占用")
        context.insert(empty)
        context.insert(taken)
        let book = try addBook(in: context)
        book.tags = [taken]
        try context.save()
        #expect(try TagMaintenance.rename("旧名", to: "新名", in: context) == 0)
        #expect(throws: (any Error).self) { try TagMaintenance.rename("新名", to: "占用", in: context) }
        let names = try ModelContext(store).fetch(FetchDescriptor<PersonalLibrary.Tag>()).map(\.name)
        #expect(names.sorted() == ["占用", "新名"].sorted())
        #expect(try storedBook(store).tags?.map(\.name) == ["占用"])
    }

    @Test("同名实体架独立，微信架按远端书号，归档书退出展示")
    func shelfScopesKeepMembershipDistinct() throws {
        let store = try library()
        let context = ModelContext(store)
        let firstShelf = Bookshelf(name: "微信读书")
        let secondShelf = Bookshelf(name: "微信读书")
        context.insert(firstShelf)
        context.insert(secondShelf)
        let local = Book(title: "本地", author: "甲")
        let remote = Book(title: "微信", author: "乙")
        let archived = Book(title: "归档", author: "丙")
        for book in [local, remote, archived] { context.insert(book) }
        local.bookshelf = firstShelf
        let tag = PersonalLibrary.Tag(name: "微信读书")
        context.insert(tag)
        local.tags = [tag]
        remote.bookshelf = secondShelf
        remote.wereadBookId = "w1"
        archived.bookshelf = secondShelf
        archived.wereadBookId = "w2"
        archived.isArchived = true
        try context.save()
        let all = [local, remote, archived]
        #expect(LibraryShelfScope.shelf(firstShelf.persistentModelID).members(in: all, shelves: [firstShelf, secondShelf]).map(\.title) == ["本地"])
        #expect(LibraryShelfScope.shelf(secondShelf.persistentModelID).members(in: all, shelves: [firstShelf, secondShelf]).map(\.title) == ["微信"])
        #expect(LibraryShelfScope.weRead.members(in: all, shelves: []).map(\.title) == ["微信"])
    }

    @Test("手动标为已读只在首次填入日期，重复标记和评分保留完读日")
    func manualFinishIsIdempotent() {
        let book = Book(title: "初次录入", author: "甲")
        book.setManualStatus(.finished, at: first)
        #expect(book.finishedDate == first)
        #expect(book.statusChangedDate == first)
        book.setManualStatus(.finished, at: later)
        #expect(book.finishedDate == first)
        #expect(book.statusChangedDate == first)
        book.setManualStatus(.reading, at: later)
        book.setManualStatus(.finished, at: later)
        #expect(book.finishedDate == first)
    }

    @Test("补录更早的记录只增加明细，不能回退或跳过较晚记录的页码")
    func backfillLeavesNewerReadingProgressAlone() throws {
        let store = try library()
        let ctx = ModelContext(store)
        let book = try addBook(in: ctx)
        let session = BookDetailSession(book: book)
        try session.save(record: ReadingRecordEntry(date: later, startPage: 40, endPage: 60), in: store)
        for end in [20, 100] {
            try session.save(record: ReadingRecordEntry(date: first, startPage: 10, endPage: end, durationMinutes: 15, note: "往期"), in: store)
            let saved = try storedBook(store)
            #expect(saved.currentPage == 60)
            #expect(saved.status == .reading)
            #expect(saved.finishedDate == nil)
        }
        #expect(try ModelContext(store).fetchCount(FetchDescriptor<ReadingRecord>()) == 3)
    }

    @Test("同一自然日多段阅读以较高页码为准")
    func sameDayRecordsUseFurthestPage() throws {
        let store = try library()
        let ctx = ModelContext(store)
        let book = try addBook(in: ctx)
        let session = BookDetailSession(book: book)
        let startOfDay = Calendar.current.startOfDay(for: first)
        let afternoon = startOfDay.addingTimeInterval(15 * 3600)
        let morning = startOfDay.addingTimeInterval(9 * 3600)
        try session.save(record: ReadingRecordEntry(date: afternoon, startPage: 50, endPage: 80), in: store)
        try session.save(record: ReadingRecordEntry(date: morning, startPage: 5, endPage: 15), in: store)
        #expect(try storedBook(store).currentPage == 80)
    }

    @Test("补录时不会冲掉详情页尚未自动保存的手工状态")
    func pendingDetailEditsSurviveHistoryEntry() throws {
        let store = try library()
        let ctx = ModelContext(store)
        let book = try addBook(in: ctx)
        let session = BookDetailSession(book: book)
        session.newStatus = (.wishlist, later)
        session.currentPage = 75
        try session.save(record: ReadingRecordEntry(date: first, startPage: 10, endPage: 100), in: store)
        #expect(session.book.status == .wishlist)
        try ctx.save()
        let saved = try storedBook(store)
        #expect(saved.status == .wishlist)
        #expect(saved.currentPage == 75)
        #expect(saved.finishedDate == nil)
        #expect(try ModelContext(store).fetchCount(FetchDescriptor<ReadingRecord>()) == 1)
    }

    @Test("保存后已打开的图书能读取新记录和进度")
    func displayedBookReflectsSavedRecord() async throws {
        let store = try library()
        let ctx = store.mainContext
        let book = try addBook(in: ctx)
        let session = BookDetailSession(book: book)
        _ = book.readingRecords?.count
        try session.save(record: ReadingRecordEntry(date: first, startPage: 0, endPage: 25), in: store)
        await Task.yield()
        #expect(session.book.currentPage == 25)
        #expect(session.book.readingRecords?.count == 1)
    }

    @Test("末页记录按实际阅读日期完读，并保留已有完读日期")
    func completesOnSelectedDate() throws {
        let store = try library()
        let ctx = ModelContext(store)
        let book = try addBook(in: ctx)
        let session = BookDetailSession(book: book)
        try session.save(record: ReadingRecordEntry(date: first, startPage: 70, endPage: 100), in: store)
        let saved = try storedBook(store)
        #expect(saved.status == .finished)
        #expect(saved.finishedDate == first)
        #expect(saved.statusChangedDate == first)
        try session.save(record: ReadingRecordEntry(date: later, startPage: 80, endPage: 100), in: store)
        #expect(try storedBook(store).finishedDate == first)
    }

    @Test("保留较晚手改的弃读状态和页码")
    func respectsLaterManualState() throws {
        let store = try library()
        let ctx = ModelContext(store)
        let book = try addBook(in: ctx)
        let session = BookDetailSession(book: book)
        book.status = .dropped
        book.statusChangedDate = later
        book.currentPage = 50
        try ctx.save()
        try session.save(record: ReadingRecordEntry(date: first, startPage: 70, endPage: 100), in: store)
        let saved = try storedBook(store)
        #expect(saved.currentPage == 50)
        #expect(saved.status == .dropped)
        #expect(saved.statusChangedDate == later)
        #expect(saved.finishedDate == nil)
    }

    @Test("从较旧的详情保存记录会保留已同步的资料和进度", arguments: [false, true])
    func keepsConcurrentBookChanges(pendingRating: Bool) throws {
        let store = try library()
        let owner = ModelContext(store)
        let source = try addBook(in: owner)
        let session = BookDetailSession(book: source)
        if pendingRating { session.rating = .set(4) }
        let other = ModelContext(store)
        let changed = try #require(try other.fetch(FetchDescriptor<Book>()).first)
        other.insert(ReadingRecord(book: changed, date: later, startPage: 50, endPage: 100, note: "另一处新记"))
        changed.notes = "同步后的笔记"
        changed.bookIntroduction = "新简介"
        changed.wereadHighlights = "新划线"
        changed.isArchived = true
        changed.currentPage = 100
        changed.status = .finished
        changed.finishedDate = later
        changed.statusChangedDate = later
        try other.save()

        try session.save(record: ReadingRecordEntry(date: first, startPage: 0, endPage: 10), in: store)
        try owner.save()
        let stored = try storedBook(store)
        #expect(stored.notes == "同步后的笔记")
        #expect(stored.bookIntroduction == "新简介")
        #expect(stored.wereadHighlights == "新划线")
        #expect(stored.isArchived)
        #expect(stored.currentPage == 100)
        #expect(stored.status == .finished)
        #expect(stored.finishedDate == later)
        #expect(stored.rating == (pendingRating ? 4 : nil))
        #expect(stored.readingRecords?.count == 2)
        #expect(stored.readingRecords?.contains { $0.note == "另一处新记" } == true)
        #expect(session.book.readingRecords?.count == 2)

        session.notes = "继续编辑"
        try session.save(in: store)
        let edited = try storedBook(store)
        #expect(edited.notes == "继续编辑")
        #expect(edited.bookIntroduction == "新简介")
        #expect(edited.readingRecords?.count == 2)
    }

    @Test("实际只读库保存失败后，可用同一份表单在可写库重试一次")
    func saveFailureCanRetryWithoutDuplicates() throws {
        // SwiftData may retain SQLite connections after a container is released.
        let directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                    appropriateFor: FileManager.default.temporaryDirectory, create: true)
        let url = directory.appendingPathComponent("Reading.store")
        func open(_ writable: Bool) throws -> ModelContainer {
            let config = ModelConfiguration("Reading", schema: schema, url: url,
                                            allowsSave: writable, cloudKitDatabase: .none)
            return try ModelContainer(for: schema, configurations: [config])
        }
        let writable = try open(true)
        let writer = ModelContext(writable)
        let savedBook = try addBook(in: writer)
        let readOnly = try open(false)
        let reader = ModelContext(readOnly)
        let source = try #require(try reader.fetch(FetchDescriptor<Book>()).first)
        let session = BookDetailSession(book: source)
        session.notes = "尚未保存的无关编辑"
        let entry = ReadingRecordEntry(date: first, startPage: 10, endPage: 30, durationMinutes: 15, note: "保留")
        #expect(throws: (any Error).self) { try session.save(record: entry, in: readOnly) }
        #expect(source.currentPage == 0)
        #expect(source.status == .idle)
        #expect(session.notes == "尚未保存的无关编辑")
        #expect(source.readingRecords?.isEmpty == true)
        #expect(try ModelContext(writable).fetchCount(FetchDescriptor<ReadingRecord>()) == 0)
        let retry = BookDetailSession(book: savedBook)
        retry.notes = session.notes
        try retry.save(record: entry, in: writable)
        let verified = ModelContext(writable)
        let records = try verified.fetch(FetchDescriptor<ReadingRecord>())
        #expect(records.count == 1)
        #expect(records.first?.note == "保留")
        #expect(records.first?.durationMinutes == 15)
        #expect(try storedBook(writable).currentPage == 30)
    }
}
