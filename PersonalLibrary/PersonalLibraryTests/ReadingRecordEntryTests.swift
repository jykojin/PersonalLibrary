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

    @Test("补录更早的记录只增加明细，不能回退或跳过较晚记录的页码")
    func backfillLeavesNewerReadingProgressAlone() throws {
        let store = try library()
        let ctx = ModelContext(store)
        let book = try addBook(in: ctx)
        try ReadingRecordEntry(date: later, startPage: 40, endPage: 60).save(for: book, in: ctx)
        for end in [20, 100] {
            try ReadingRecordEntry(date: first, startPage: 10, endPage: end, durationMinutes: 15, note: "往期")
                .save(for: book, in: ctx)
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
        let startOfDay = Calendar.current.startOfDay(for: first)
        let afternoon = startOfDay.addingTimeInterval(15 * 3600)
        let morning = startOfDay.addingTimeInterval(9 * 3600)
        try ReadingRecordEntry(date: afternoon, startPage: 50, endPage: 80).save(for: book, in: ctx)
        try ReadingRecordEntry(date: morning, startPage: 5, endPage: 15).save(for: book, in: ctx)
        #expect(try storedBook(store).currentPage == 80)
    }

    @Test("补录时不会冲掉详情页尚未自动保存的手工状态")
    func pendingDetailEditsSurviveHistoryEntry() throws {
        let store = try library()
        let ctx = ModelContext(store)
        let book = try addBook(in: ctx)
        book.status = .wishlist
        book.statusChangedDate = later
        book.currentPage = 75
        try ReadingRecordEntry(date: first, startPage: 10, endPage: 100).save(for: book, in: ctx)
        #expect(book.status == .wishlist)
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
        _ = book.readingRecords?.count
        try ReadingRecordEntry(date: first, startPage: 0, endPage: 25).save(for: book, in: ctx)
        await Task.yield()
        #expect(book.currentPage == 25)
        #expect(book.readingRecords?.count == 1)
    }

    @Test("末页记录按实际阅读日期完读，并保留已有完读日期")
    func completesOnSelectedDate() throws {
        let store = try library()
        let ctx = ModelContext(store)
        let book = try addBook(in: ctx)
        try ReadingRecordEntry(date: first, startPage: 70, endPage: 100).save(for: book, in: ctx)
        let saved = try storedBook(store)
        #expect(saved.status == .finished)
        #expect(saved.finishedDate == first)
        #expect(saved.statusChangedDate == first)
        try ReadingRecordEntry(date: later, startPage: 80, endPage: 100).save(for: book, in: ctx)
        #expect(try storedBook(store).finishedDate == first)
    }

    @Test("保留较晚手改的弃读状态和页码")
    func respectsLaterManualState() throws {
        let store = try library()
        let ctx = ModelContext(store)
        let book = try addBook(in: ctx)
        book.status = .dropped
        book.statusChangedDate = later
        book.currentPage = 50
        try ctx.save()
        try ReadingRecordEntry(date: first, startPage: 70, endPage: 100).save(for: book, in: ctx)
        let saved = try storedBook(store)
        #expect(saved.currentPage == 50)
        #expect(saved.status == .dropped)
        #expect(saved.statusChangedDate == later)
        #expect(saved.finishedDate == nil)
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
        source.notes = "尚未保存的无关编辑"
        let entry = ReadingRecordEntry(date: first, startPage: 10, endPage: 30, durationMinutes: 15, note: "保留")
        #expect(throws: (any Error).self) { try entry.save(for: source, in: reader) }
        #expect(source.currentPage == 0)
        #expect(source.status == .idle)
        #expect(source.notes == "尚未保存的无关编辑")
        #expect(source.readingRecords?.isEmpty == true)
        #expect(try ModelContext(writable).fetchCount(FetchDescriptor<ReadingRecord>()) == 0)
        try entry.save(for: savedBook, in: writer)
        let verified = ModelContext(writable)
        let records = try verified.fetch(FetchDescriptor<ReadingRecord>())
        #expect(records.count == 1)
        #expect(records.first?.note == "保留")
        #expect(records.first?.durationMinutes == 15)
        #expect(try storedBook(writable).currentPage == 30)
    }
}
