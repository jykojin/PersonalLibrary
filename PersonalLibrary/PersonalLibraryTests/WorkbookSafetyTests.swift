import Foundation
import SwiftData
import Testing
import ZIPFoundation
@testable import PersonalLibrary

@Suite("书单文件的读取边界")
@MainActor
struct WorkbookSafetyTests {
    @Test("两种导入都拒绝不在工作表范围的坐标或缺失的共享字符串表", arguments: [true, false])
    func damagedWorksheetDoesNotWrite(invalidCoordinate: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let data = try XLSXWriter.write(headers: ["书名", "AI简介"], rows: [["样本", "简介"]], sheetName: "书单")
        let file = root.appendingPathComponent("base.xlsx")
        try data.write(to: file)
        let unpacked = root.appendingPathComponent("parts")
        try fm.unzipItem(at: file, to: unpacked)
        let worksheet = unpacked.appendingPathComponent("xl/worksheets/sheet1.xml")
        let sample = invalidCoordinate
            ? #"<c r="XFE2" t="inlineStr"><is><t>样本</t></is></c>"#
            : #"<c r="A2" t="s"><v>0</v></c>"#
        let xml = """
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>
        <row r="1"><c r="A1" t="inlineStr"><is><t>书名</t></is></c><c r="B1" t="inlineStr"><is><t>AI简介</t></is></c></row>
        <row r="2">\(sample)<c r="B2" t="inlineStr"><is><t>简介</t></is></c></row>
        </sheetData></worksheet>
        """
        try Data(xml.utf8).write(to: worksheet)
        let strings = unpacked.appendingPathComponent("xl/sharedStrings.xml")
        if fm.fileExists(atPath: strings.path) { try fm.removeItem(at: strings) }
        let damaged = root.appendingPathComponent("damaged.xlsx")
        try fm.zipItem(at: unpacked, to: damaged, shouldKeepParent: false)
        let service = ExcelImportExportService()
        let library = try ModelContainer(for: Book.self, configurations: .init(isStoredInMemoryOnly: true))
        #expect(throws: ImportError.self) { try service.importBooks(from: damaged, modelContext: library.mainContext) }
        await #expect(throws: ImportError.self) { try await service.parseIntroductionEntries(from: damaged) }
        #expect(try library.mainContext.fetchCount(FetchDescriptor<Book>()) == 0)
    }

    enum Budget: CaseIterable { case file, expanded, rows, text }

    @Test("书单超过回导预算时在分享前提示使用整库备份", arguments: Budget.allCases)
    func exportCanAlwaysBeReimported(_ budget: Budget) async throws {
        let book = Book(title: "合成图书", author: "作者")
        book.wereadHighlights = String(repeating: "📖", count: 16)
        var limits = WorkbookLimits()
        switch budget {
        case .file: limits.fileBytes = 512
        case .expanded: limits.expandedBytes = 512
        case .rows: limits.rows = 1 // 还需要表头
        case .text: limits.cellCharacters = 31 // 16 个图符占 32 个 UTF-16 单元
        }
        do {
            _ = try await ExcelImportExportService(limits: limits).exportBooks(books: [book])
            Issue.record("超出导入预算时仍生成了可分享的书单")
        } catch {
            #expect(error.localizedDescription.contains("整库备份"))
        }
    }

    @Test("两个文件入口在写库前拒绝超出预算的工作簿", arguments: Budget.allCases)
    func limitsApplyBeforeWriting(_ budget: Budget) async throws {
        let rows = [["样本甲", "作者甲", "简介甲"], ["样本乙", "作者乙", "简介乙"]]
        let data = try XLSXWriter.write(headers: ["书名", "作者", "AI简介"], rows: rows, sheetName: "书单")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".xlsx")
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file)

        var limits = WorkbookLimits()
        switch budget {
        case .file: limits.fileBytes = data.count - 1
        case .expanded: limits.expandedBytes = 100
        case .rows: limits.rows = 2
        case .text: limits.cellCharacters = 2
        }
        let service = ExcelImportExportService(limits: limits)
        let container = try ModelContainer(for: Book.self, configurations: .init(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let original = Book(title: "原有记录", author: "样本作者")
        context.insert(original)
        try context.save()

        #expect(throws: ImportError.self) { try service.importBooks(from: file, modelContext: context) }
        await #expect(throws: ImportError.self) { try await service.parseIntroductionEntries(from: file) }
        #expect(try context.fetchCount(FetchDescriptor<Book>()) == 1)
    }

    @Test("通过书单往返的手记和微信读书划线各自保留")
    func separateHighlightsRoundTrip() async throws {
        var limits = WorkbookLimits()
        limits.rows = 2
        limits.cellCharacters = 32
        let service = ExcelImportExportService(limits: limits)
        let book = Book(title: "划线测试", author: "样本作者")
        book.notes = "我写的备注"
        let highlights = String(repeating: "📖", count: 16)
        book.wereadHighlights = highlights
        let data = try await service.exportBooks(books: [book])
        let container = try ModelContainer(for: Book.self, configurations: .init(isStoredInMemoryOnly: true))
        let context = container.mainContext
        _ = try service.importBooks(data: data, modelContext: context)
        let imported = try #require(context.fetch(FetchDescriptor<Book>()).first)
        #expect(imported.notes == "我写的备注")
        #expect(imported.wereadHighlights == highlights)
    }
}
