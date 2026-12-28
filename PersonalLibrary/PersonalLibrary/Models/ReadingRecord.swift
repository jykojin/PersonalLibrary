import Foundation
import SwiftData

/// 阅读记录 — 记录每次阅读的情况
@Model
final class ReadingRecord {
    var book: Book?
    var date: Date = Date()
    var startPage: Int = 0
    var endPage: Int = 0
    var durationMinutes: Int = 0  // 阅读时长（分钟）
    var note: String?

    init(
        book: Book,
        date: Date = Date(),
        startPage: Int,
        endPage: Int,
        durationMinutes: Int = 0,
        note: String? = nil
    ) {
        self.book = book
        self.date = date
        self.startPage = startPage
        self.endPage = endPage
        self.durationMinutes = durationMinutes
        self.note = note
    }

    /// 本次阅读的页数
    var pagesRead: Int {
        endPage - startPage
    }
}

struct ReadingRecordEntry {
    let date: Date
    let startPage: Int
    let endPage: Int
    var durationMinutes: Int = 0
    var note: String?

    func isValid(totalPages: Int) -> Bool {
        startPage >= 0 && endPage > startPage && endPage <= totalPages && durationMinutes >= 0
    }

    fileprivate func insert(for book: Book, in context: ModelContext, keepManualProgress: Bool) throws {
        guard isValid(totalPages: book.totalPages) else { throw BookDetailSaveError.invalidRange }
        let calendar = Calendar.current
        func laterDay(_ value: Date) -> Bool {
            calendar.compare(value, to: date, toGranularity: .day) == .orderedDescending
        }
        let newerRecord = (book.readingRecords ?? []).contains { laterDay($0.date) }
        let newerStatus = book.statusChangedDate.map(laterDay) ?? false
        if !keepManualProgress && !newerRecord && !newerStatus && book.status != .finished && book.status != .dropped {
            book.currentPage = max(book.currentPage, endPage)
            if endPage == book.totalPages {
                book.setManualStatus(.finished, at: date)
            } else if book.status == .idle || book.status == .wishlist {
                book.setManualStatus(.reading, at: date)
            }
        }
        context.insert(ReadingRecord(book: book, date: date, startPage: startPage, endPage: endPage,
                                     durationMinutes: durationMinutes, note: note))
    }
}

/// Pending edits live outside SwiftData. Every save starts with the current stored book and
/// returns that instance to the detail screen, including its newly inserted reading records.
@MainActor @Observable
final class BookDetailSession {
    private(set) var book: Book
    private(set) var context: ModelContext?
    var notes: String?
    var rating: RatingChange = .unchanged
    var newStatus: (value: ReadingStatus, date: Date)?
    var currentPage: Int?

    enum RatingChange { case unchanged, set(Int?) }

    init(book: Book) {
        self.book = book
    }

    private func load(in container: ModelContainer) throws -> (context: ModelContext, book: Book) {
        let target = ModelContext(container)
        target.autosaveEnabled = false
        let id = book.persistentModelID
        var request = FetchDescriptor<Book>(predicate: #Predicate { $0.persistentModelID == id })
        request.fetchLimit = 1
        guard !book.isDeleted, let stored = try target.fetch(request).first else { throw BookDetailSaveError.missingBook }
        return (target, stored)
    }

    func reload(in container: ModelContainer) throws {
        let latest = try load(in: container)
        context = latest.context
        book = latest.book
    }

    func save(record: ReadingRecordEntry? = nil, archive: Bool = false, in container: ModelContainer) throws {
        let latest = try load(in: container)
        let stored = latest.book
        if let notes { stored.notes = notes.isEmpty ? nil : notes }
        if case .set(let stars) = rating { stored.rating = stars }
        if let newStatus { stored.setManualStatus(newStatus.value, at: newStatus.date) }
        if let currentPage { stored.currentPage = currentPage }
        if archive { stored.isArchived = true }
        try record?.insert(for: stored, in: latest.context, keepManualProgress: newStatus != nil || currentPage != nil)
        try latest.context.save()

        context = latest.context
        book = stored
        notes = nil
        rating = .unchanged
        newStatus = nil
        currentPage = nil
    }
}

private enum BookDetailSaveError: LocalizedError {
    case missingBook, invalidRange

    var errorDescription: String? {
        switch self {
        case .missingBook: "这本书已不存在，无法保存。"
        case .invalidRange: "请检查起止页、总页数和阅读时长。"
        }
    }
}
