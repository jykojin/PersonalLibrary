import Foundation
import SwiftData
import Testing
@testable import PersonalLibrary

@Suite("书目身份与补全入口回归")
@MainActor
struct LibraryReviewRegressionTests {
    private func makeLibrary() throws -> ModelContainer {
        try ModelContainer(for: Book.self, configurations: .init(isStoredInMemoryOnly: true))
    }

    @Test("简介回填排除明确冲突的书号，纯书名作者遇到多个版本时保留原值")
    func introductionMustIdentifyEdition() throws {
        let container = try makeLibrary()
        defer { withExtendedLifetime(container) {} }
        let library = container.mainContext
        let first = Book(title: "同名书", author: "作者", isbn: "9780306406157")
        let second = Book(title: first.title, author: first.author, isbn: "9781861972712")
        library.insert(first)
        library.insert(second)
        for isbn in ["9780140327243", nil] as [String?] {
            let seed = BookIntroductionSeeder.SeedEntry(title: first.title, author: first.author,
                isbn: isbn, wereadId: nil, intro: "版本专属简介")
            let result = BookIntroductionSeeder.backfill([seed], into: library)
            #expect(result.updated == 0)
            #expect(result.unmatched == 1)
        }
        #expect(first.bookIntroduction == nil)
        #expect(second.bookIntroduction == nil)
    }

    @Test("同载体的 ISBN-10 和 ISBN-13 命中同一记录及回填版本")
    func differentISBNLengthsMatch() throws {
        let container = try makeLibrary()
        defer { withExtendedLifetime(container) {} }
        let library = container.mainContext
        let book = Book(title: "书", author: "作者", isbn: "0-306-40615-2", bookType: .paper)
        library.insert(book)
        try library.save()
        #expect(ISBNDuplicateChecker.findExisting(isbn: "9780306406157", bookType: .paper, in: library)?.persistentModelID == book.persistentModelID)
        let seed = BookIntroductionSeeder.SeedEntry(title: nil, author: nil, isbn: "9780306406157",
                                                    wereadId: nil, intro: "同一版本")
        #expect(BookIntroductionSeeder.backfill([seed], into: library).updated == 1)
    }

    @Test("传统批量能补唯一缺项译者，完成标记防止重复查询")
    func traditionalBatchIncludesMissingTranslator() {
        let book = Book(title: "书", author: "作者", publisher: "出版社", publishDate: Date(),
                        totalPages: 120, price: "30", bookType: .paper,
                        bookDescription: "书籍简介", authorDescription: "作者简介")
        #expect(EnrichmentBatchPolicy.isCandidate(book, bookType: .paper, mode: .traditionalOnly))
        let draft = BookDraft(book: book)
        func outcome(_ status: LookupSourceStatus) -> EnrichmentOutcome {
            .init(originalDraft: draft, draft: draft, sourceReports: [.init(source: .douban, status: status)])
        }
        EnrichmentBatchCommit.apply(outcome(.retryableFailure("临时失败")), to: book, mode: .traditionalOnly)
        #expect(book.lastEnrichmentDate == nil)
        EnrichmentBatchCommit.apply(outcome(.noNewFields), to: book, mode: .traditionalOnly)
        #expect(book.lastEnrichmentDate != nil)
        #expect(!EnrichmentBatchPolicy.isCandidate(book, bookType: .paper, mode: .traditionalOnly))
    }

    @Test("本地简介不能从占位作者名复制")
    func unknownAuthorHasNoSharedBiography() async {
        let coordinator = EnrichmentCoordinator(metadataLookup: SequentialBookMetadataLookup(sources: []), aiEnricher: nil)
        let result = await coordinator.enrich(BookDraft(title: "书", author: "未知作者"),
                                             mode: .traditionalOnly, localAuthorDescription: "另一本书的传记")
        #expect(result.draft.authorDescription == nil)
    }

    @Test("手选出版日用当地日历，保存后与书目来源共用同一个日期")
    func pickedDaySurvivesTimeZoneBoundary() throws {
        let shanghai = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let losAngeles = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let instant = try #require(ISO8601DateFormatter().date(from: "2024-02-29T16:30:00Z"))
        #expect(PublicationDateParser.pickedDay(instant, in: shanghai) == PublicationDateParser.parse("2024-03-01"))
        #expect(PublicationDateParser.pickedDay(instant, in: losAngeles) == PublicationDateParser.parse("2024-02-29"))
    }

    @Test("Excel 书单往返保留出版月日")
    func fullPublicationDateRoundTrip() async throws {
        let service = ExcelImportExportService()
        let date = try #require(PublicationDateParser.parse("2022-10-21"))
        let book = Book(title: "测试", author: "作者", publishDate: date)
        let data = try await service.exportBooks(books: [book])
        let container = try makeLibrary()
        defer { withExtendedLifetime(container) {} }
        let library = container.mainContext
        _ = try service.importBooks(data: data, modelContext: library)
        let imported = try #require(library.fetch(FetchDescriptor<Book>()).first)
        #expect(imported.publishDate == date)
    }
}
