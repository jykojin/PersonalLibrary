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

    @MainActor
    func save(for source: Book, in owner: ModelContext) throws {
        let context = ModelContext(owner.container)
        context.autosaveEnabled = false
        let id = source.persistentModelID
        var descriptor = FetchDescriptor<Book>(predicate: #Predicate { $0.persistentModelID == id })
        descriptor.fetchLimit = 1
        guard !source.isDeleted, let book = try context.fetch(descriptor).first else { throw SaveError.missingBook }
        guard isValid(totalPages: book.totalPages) else { throw SaveError.invalidRange }

        // Read the committed summary again. A newer edit on the displayed model takes precedence.
        let before = ReadingSummary(source)
        let stored = ReadingSummary(book)
        let pendingManualChange = source.hasChanges && before != stored
        var summary = pendingManualChange ? before : stored
        let calendar = Calendar.current
        func laterDay(_ value: Date) -> Bool {
            calendar.compare(value, to: date, toGranularity: .day) == .orderedDescending
        }
        let newerRecord = (book.readingRecords ?? []).contains { laterDay($0.date) }
        let newerStatus = summary.statusChangedDate.map(laterDay) ?? false
        if !pendingManualChange && !newerRecord && !newerStatus && summary.status != .finished && summary.status != .dropped {
            summary.page = max(summary.page, endPage)
            if endPage == book.totalPages {
                summary.status = .finished
                summary.finishedDate = summary.finishedDate ?? date
                summary.statusChangedDate = date
            } else if summary.status == .idle || summary.status == .wishlist {
                summary.status = .reading
                summary.statusChangedDate = date
            }
        }

        // Commit the record and summary together on the context observed by the detail screen.
        let record = ReadingRecord(book: source, date: date, startPage: startPage, endPage: endPage,
                                   durationMinutes: durationMinutes, note: note)
        owner.insert(record)
        summary.apply(to: source)
        do {
            try owner.save()
        } catch {
            source.readingRecords?.removeAll { $0 === record }
            owner.delete(record)
            before.apply(to: source)
            throw error
        }
    }

    private struct ReadingSummary: Equatable {
        var page: Int
        var status: ReadingStatus
        var statusChangedDate: Date?
        var finishedDate: Date?

        init(_ book: Book) {
            page = book.currentPage
            status = book.status
            statusChangedDate = book.statusChangedDate
            finishedDate = book.finishedDate
        }

        func apply(to book: Book) {
            if book.currentPage != page { book.currentPage = page }
            if book.status != status { book.status = status }
            if book.statusChangedDate != statusChangedDate { book.statusChangedDate = statusChangedDate }
            if book.finishedDate != finishedDate { book.finishedDate = finishedDate }
        }
    }

    private enum SaveError: LocalizedError {
        case missingBook, invalidRange

        var errorDescription: String? {
            switch self {
            case .missingBook: return "这本书已不存在，无法保存阅读记录。"
            case .invalidRange: return "请检查起止页、总页数和阅读时长。"
            }
        }
    }
}
