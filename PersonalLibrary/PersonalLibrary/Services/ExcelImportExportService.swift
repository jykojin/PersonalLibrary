import Foundation
import CoreXLSX
import SwiftData

/// Excel 导入导出服务
/// 支持导入/导出格式：序号, 书名, 作者, 译者, 出版社, 出版年份, ISBN, 定价, 总页数,
/// 加入时间, 阅读状态, 读完时间, 所在书架, 标签, 图书简介, 作者简介, 备注, 豆瓣链接, ..., AI简介
actor ExcelImportExportService {
    let limits: WorkbookLimits

    init(limits: WorkbookLimits = WorkbookLimits()) { self.limits = limits }


    // MARK: - Column Mapping

    /// Excel 列标题（与"私家书藏"格式兼容，扩展字段追加在后）
    static let columnHeaders = [
        "序号", "书名", "作者", "译者", "出版社", "出版年份",
        "ISBN", "定价", "总页数", "加入时间", "阅读状态", "读完时间",
        "所在书架", "标签", "图书简介", "作者简介", "备注", "豆瓣链接",
        "封面链接", "书籍类型", "加入方式", "评分", "当前页码", "是否归档",
        "微信读书ID", "微信读书进度", "微信读书阅读时长",
        "开始阅读日期", "状态变更时间",
        "用户导入书", "开始日期为估算",
        "AI简介", "微信读书划线", "出版日期"
    ]

    /// 历史导出曾使用「AI介绍」，更早使用「书籍介绍」；导入时继续兼容。
    private static let legacyIntroHeaders = ["AI介绍", "书籍介绍"]

    private static func introductionColumn(in columnMap: [String: Int]) -> Int? {
        columnMap["AI简介"] ?? legacyIntroHeaders.lazy.compactMap { columnMap[$0] }.first
    }

    // MARK: - Import

    struct ImportResult {
        var successCount: Int
        var failedCount: Int
        var errors: [String]
    }

    /// 文件读取、解析和写入在服务自己的 context 内完成。
    func importBooks(from fileURL: URL, container: ModelContainer) throws -> ImportResult {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return try importBooks(from: fileURL, modelContext: context)
    }

    nonisolated func importBooks(from fileURL: URL, modelContext: ModelContext) throws -> ImportResult {
        try importBooks(data: limits.read(fileURL), modelContext: modelContext)
    }

    /// 调用方提供 context 时，同步在调用方的执行器操作它。
    nonisolated func importBooks(data: Data, modelContext: ModelContext) throws -> ImportResult {
        try limits.validate(data)
        let xlsxFile: XLSXFile
        do {
            xlsxFile = try XLSXFile(data: data)
        } catch {
            AppLogger.error("XLSXFile(data:) failed: \(error)", category: "ExcelImport")
            throw ImportError.invalidFormat
        }
        // sharedStrings 可能不存在（某些导出工具使用 inline strings）
        let sharedStrings = try xlsxFile.parseSharedStrings()

        let worksheetPaths = try xlsxFile.parseWorksheetPaths()
        guard let firstPath = worksheetPaths.first else {
            throw ImportError.noWorksheet
        }

        let worksheet = try checkedWorksheet(in: xlsxFile, at: firstPath, sharedStrings: sharedStrings)
        guard let rows = worksheet.data?.rows, rows.count > 1 else {
            throw ImportError.noData
        }

        // 解析表头确定列映射
        let headerRow = rows[0]
        let columnMap = buildColumnMap(headerRow: headerRow, sharedStrings: sharedStrings)

        var successCount = 0
        var failedCount = 0
        var errors: [String] = []

        // 获取已有书架和标签缓存
        var bookshelfCache: [String: Bookshelf] = [:]
        var tagCache: [String: Tag] = [:]

        let existingBookshelves = try modelContext.fetch(FetchDescriptor<Bookshelf>())
        for shelf in existingBookshelves {
            bookshelfCache[shelf.name] = shelf
        }

        let existingTags = try modelContext.fetch(FetchDescriptor<Tag>())
        for tag in existingTags {
            tagCache[tag.name] = tag
        }

        // 逐行导入
        for rowIndex in 1..<rows.count {
            let row = rows[rowIndex]
            do {
                let book = try parseBookFromRow(
                    row: row,
                    columnMap: columnMap,
                    sharedStrings: sharedStrings,
                    bookshelfCache: &bookshelfCache,
                    tagCache: &tagCache,
                    modelContext: modelContext
                )
                if let book {
                    modelContext.insert(book)
                    successCount += 1
                }
            } catch {
                failedCount += 1
                errors.append("第 \(rowIndex + 1) 行: \(error.localizedDescription)")
            }
        }

        try modelContext.save()
        return ImportResult(successCount: successCount, failedCount: failedCount, errors: errors)
    }

    // MARK: - AI简介 回填（只读该列，不新增书籍）

    /// 从 XLSX 文件里只提取「AI简介」列 + 匹配键，供 `BookIntroductionSeeder.backfill` 回填已有书籍。
    func parseIntroductionEntries(from fileURL: URL) throws -> [BookIntroductionSeeder.SeedEntry] {
        try parseIntroductionEntries(data: limits.read(fileURL))
    }

    /// 同上，直接吃 XLSX 数据。
    /// 只读 书名/作者/ISBN/微信读书ID/AI简介 五列；介绍为空或一个匹配键都没有的行直接跳过。
    func parseIntroductionEntries(data: Data) throws -> [BookIntroductionSeeder.SeedEntry] {
        try limits.validate(data)

        let xlsxFile: XLSXFile
        do {
            xlsxFile = try XLSXFile(data: data)
        } catch {
            AppLogger.error("XLSXFile(data:) failed: \(error)", category: "IntroImport")
            throw ImportError.invalidFormat
        }

        let sharedStrings = try xlsxFile.parseSharedStrings()
        guard let firstPath = try xlsxFile.parseWorksheetPaths().first else {
            throw ImportError.noWorksheet
        }
        let worksheet = try checkedWorksheet(in: xlsxFile, at: firstPath, sharedStrings: sharedStrings)
        guard let rows = worksheet.data?.rows, rows.count > 1 else {
            throw ImportError.noData
        }

        let columnMap = buildColumnMap(headerRow: rows[0], sharedStrings: sharedStrings)
        guard let introCol = Self.introductionColumn(in: columnMap) else {
            throw ImportError.noData  // 文件里没有这一列，等于没数据可回填
        }

        var entries: [BookIntroductionSeeder.SeedEntry] = []
        for rowIndex in 1..<rows.count {
            let row = rows[rowIndex]
            func value(_ header: String) -> String? {
                columnMap[header].flatMap { getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }
            }

            guard let intro = getCellValue(row: row, columnIndex: introCol, sharedStrings: sharedStrings) else {
                continue  // 该行没填介绍
            }
            let title = value("书名")
            let isbn = value("ISBN")
            let wereadId = value("微信读书ID")
            guard title != nil || isbn != nil || wereadId != nil else {
                continue  // 一个匹配键都没有，无从对应到书
            }

            entries.append(
                BookIntroductionSeeder.SeedEntry(
                    title: title,
                    author: value("作者"),
                    isbn: isbn,
                    wereadId: wereadId,
                    // 与 seed 资源保持一致的换行写法，避免同一段文字两种形态
                    intro: intro.replacingOccurrences(of: "\r\n", with: "\n")
                        .replacingOccurrences(of: "\r", with: "\n")
                )
            )
        }
        return entries
    }

    // MARK: - Export

    /// 把一本书转换为已转义的字段数组（顺序与 `columnHeaders` 一致）。
    nonisolated private func makeFields(for book: Book, index: Int, dateFormatter: DateFormatter) -> [String] {
        let publishDate = PublicationDateParser.format(book.publishDate)
        let raw: [String] = [
            String(index + 1),                                         // 序号
            book.title,                                                // 书名
            book.author,                                               // 作者
            book.translator ?? "",                                     // 译者
            book.publisher ?? "",                                      // 出版社
            String(publishDate.prefix(4)),                        // 出版年份
            book.isbn ?? "",                                           // ISBN
            book.price ?? "",                                          // 定价
            book.totalPages > 0 ? String(book.totalPages) : "",        // 总页数
            dateFormatter.string(from: book.addedDate),                // 加入时间
            mapStatusToExport(book.status),                            // 阅读状态
            book.finishedDate.map { dateFormatter.string(from: $0) } ?? "",  // 读完时间
            book.bookshelf?.name ?? "",                                // 所在书架
            (book.tags ?? []).map(\.name).joined(separator: " / "),     // 标签
            book.bookDescription ?? "",                                // 图书简介
            book.authorDescription ?? "",                              // 作者简介
            book.notes ?? "",                                          // 备注
            book.doubanURL ?? "",                                       // 豆瓣链接
            book.coverImageURL ?? "",                                   // 封面链接
            book.bookType.rawValue,                                    // 书籍类型
            book.addSource.rawValue,                                   // 加入方式
            book.rating.map { String($0) } ?? "",                      // 评分
            book.currentPage > 0 ? String(book.currentPage) : "",      // 当前页码
            book.isArchived ? "是" : "",                                 // 是否归档
            book.wereadBookId ?? "",                                     // 微信读书ID
            book.wereadProgress > 0 ? String(book.wereadProgress) : "", // 微信读书进度
            book.wereadReadingHours > 0 ? String(format: "%.2f", book.wereadReadingHours) : "", // 微信读书阅读时长
            book.startedReadingDate.map { dateFormatter.string(from: $0) } ?? "", // 开始阅读日期
            book.statusChangedDate.map { dateFormatter.string(from: $0) } ?? "",  // 状态变更时间
            book.isWereadUserImported ? "是" : "",                                // 用户导入书
            book.isStartedReadingDateEstimated ? "是" : "",                       // 开始日期为估算
            book.bookIntroduction ?? "",                                         // 书籍介绍
            book.wereadHighlights ?? "",                                         // 微信读书划线
            publishDate                                                          // 出版日期
        ]
        // 沿用原有字段处理（制表符替换、CSV 公式注入防护）
        return raw.map { escapeField($0) }
    }

    /// 导出所有书籍为 XLSX 数据（标准 Excel 格式，可被本服务的导入功能读回）
    @MainActor
    func exportBooks(books: [Book]) async throws -> Data {
        // 导入预算包含表头，且按 Excel 使用的 UTF-16 单元计数。
        guard books.count < limits.rows else { throw ExportError.limitExceeded }
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm"

        let rows = try books.enumerated().map { index, book in
            let fields = makeFields(for: book, index: index, dateFormatter: dateFormatter)
            guard fields.allSatisfy({ $0.utf16.count <= limits.cellCharacters }) else { throw ExportError.limitExceeded }
            return fields
        }

        return try await encodeExport(rows: rows)
    }

    private func encodeExport(rows: [[String]]) throws -> Data {
        // XLSX 写入隔离在 XLSXWriter（仅 import Objects2XLSX），避免与 CoreXLSX 的
        // Row/Cell 类型在本文件冲突。
        do {
            let data = try XLSXWriter.write(headers: Self.columnHeaders, rows: rows, sheetName: "书单")
            try limits.validate(data)
            return data
        } catch ImportError.limitExceeded {
            throw ExportError.limitExceeded
        } catch {
            AppLogger.error("XLSX 写入失败: \(error)", category: "ExcelExport")
            throw ExportError.encodingFailed
        }
    }

    // MARK: - Private Helpers

    nonisolated private func checkedWorksheet(in file: XLSXFile, at path: String, sharedStrings: SharedStrings?) throws -> Worksheet {
        // WorkbookLimits 已在 ZIP 中校验 XML 结构与坐标，拒绝指向未经预检的二进制部件。
        guard (path as NSString).pathExtension.lowercased() == "xml" else { throw ImportError.invalidFormat }
        let sheet = try file.parseWorksheet(at: path)
        for row in sheet.data?.rows ?? [] {
            for cell in row.cells where cell.type == .sharedString {
                guard let index = cell.value.flatMap(Int.init),
                      sharedStrings?.items.indices.contains(index) == true else { throw ImportError.invalidFormat }
            }
        }
        return sheet
    }

    nonisolated private func buildColumnMap(headerRow: Row, sharedStrings: SharedStrings?) -> [String: Int] {
        var map: [String: Int] = [:]
        for cell in headerRow.cells {
            if let value = cellStringValue(cell, sharedStrings: sharedStrings) {
                let trimmed = value.trimmingCharacters(in: .whitespaces)
                let colRef = cell.reference.column
                map[trimmed] = colRef.columnIndex
            }
        }
        return map
    }

    nonisolated private func getCellValue(row: Row, columnIndex: Int, sharedStrings: SharedStrings?) -> String? {
        for cell in row.cells {
            let colRef = cell.reference.column
            if colRef.columnIndex == columnIndex {
                if let stringValue = cellStringValue(cell, sharedStrings: sharedStrings) {
                    let trimmed = stringValue.trimmingCharacters(in: .whitespaces)
                    return trimmed.isEmpty ? nil : trimmed
                }
            }
        }
        return nil
    }

    /// 获取 cell 的字符串值，支持 shared strings、inline strings 和直接值
    nonisolated private func cellStringValue(_ cell: Cell, sharedStrings: SharedStrings?) -> String? {
        // 如果有 shared strings 且 cell 类型是 shared string
        if let sharedStrings {
            if let value = cell.stringValue(sharedStrings) {
                return value
            }
        }
        // 尝试 inline string
        if let inlineText = cell.inlineString?.text {
            return inlineText
        }
        // 直接值
        return cell.value
    }

    nonisolated private func parseBookFromRow(
        row: Row,
        columnMap: [String: Int],
        sharedStrings: SharedStrings?,
        bookshelfCache: inout [String: Bookshelf],
        tagCache: inout [String: Tag],
        modelContext: ModelContext
    ) throws -> Book? {
        // 书名是必须的
        guard let titleCol = columnMap["书名"],
              let title = getCellValue(row: row, columnIndex: titleCol, sharedStrings: sharedStrings),
              !title.isEmpty else {
            return nil  // 跳过空行
        }

        let authorRaw = columnMap["作者"].flatMap { getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) } ?? "未知作者"
        // 作者字段用分号分隔多个作者，保存时用逗号连接（不用顿号）
        let author = splitMultiValue(authorRaw).joined(separator: ", ")
        let translatorRaw = columnMap["译者"].flatMap { getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }
        let translator = translatorRaw.map { splitMultiValue($0).joined(separator: ", ") }
        let publisherRaw = columnMap["出版社"].flatMap { getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }
        let publisher = publisherRaw.map { splitMultiValue($0).joined(separator: ", ") }
        let isbn = columnMap["ISBN"].flatMap { getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }
        let priceStr = columnMap["定价"].flatMap { getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }
        let pagesStr = columnMap["总页数"].flatMap { getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }
        let introCol = Self.introductionColumn(in: columnMap)
        let bookIntro = introCol.flatMap { getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }
        let bookDesc = columnMap["图书简介"].flatMap { getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }
        let authorDesc = columnMap["作者简介"].flatMap { getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }
        let notes = columnMap["备注"].flatMap { getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }
        let doubanURL = columnMap["豆瓣链接"].flatMap { getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }
        // 支持"封面链接"列（私家书藏导出格式）
        let coverLink = columnMap["封面链接"].flatMap { getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }
        let preciseDate = columnMap["出版日期"].flatMap { getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }
        let publishYear = columnMap["出版年份"].flatMap { getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }

        let totalPages = pagesStr.flatMap { Int($0.replacingOccurrences(of: ".0", with: "")) } ?? 0

        // 封面优先用 Excel 里的"封面链接"，其次用 ISBN 拼接
        let finalCoverURL = coverLink ?? coverURL(isbn: isbn, doubanURL: doubanURL)

        let book = Book(
            title: title,
            author: author,
            translator: translator,
            isbn: isbn,
            publisher: publisher,
            publishDate: PublicationDateParser.parse(preciseDate) ?? PublicationDateParser.parse(publishYear),
            totalPages: totalPages,
            price: priceStr,
            doubanURL: doubanURL,
            bookDescription: bookDesc,
            authorDescription: authorDesc,
            coverImageURL: finalCoverURL
        )
        book.notes = notes
        book.bookIntroduction = bookIntro

        book.wereadHighlights = columnMap["微信读书划线"].flatMap {
            getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings)
        }
        // 书籍类型
        if let typeStr = columnMap["书籍类型"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }) {
            book.bookType = BookType.allCases.first(where: { $0.rawValue == typeStr }) ?? .paper
        }

        // 加入方式（如果导入文件有此列则使用，否则标记为"导入"）
        if let sourceStr = columnMap["加入方式"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }) {
            book.addSource = AddSource.allCases.first(where: { $0.rawValue == sourceStr }) ?? .imported
        } else {
            book.addSource = .imported
        }

        // 评分
        if let ratingStr = columnMap["评分"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }),
           let ratingVal = Int(ratingStr.replacingOccurrences(of: ".0", with: "")), ratingVal >= 1 && ratingVal <= 5 {
            book.rating = ratingVal
        }

        // 当前页码
        if let pageStr = columnMap["当前页码"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }),
           let page = Int(pageStr.replacingOccurrences(of: ".0", with: "")) {
            book.currentPage = page
        }

        // 是否归档
        if let archivedStr = columnMap["是否归档"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }) {
            book.isArchived = (archivedStr == "是")
        }

        // 微信读书ID
        if let wereadId = columnMap["微信读书ID"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }) {
            book.wereadBookId = wereadId
        }

        // 微信读书进度
        if let progressStr = columnMap["微信读书进度"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }),
           let progress = Int(progressStr.replacingOccurrences(of: ".0", with: "")) {
            book.wereadProgress = progress
        }

        // 微信读书阅读时长
        if let hoursStr = columnMap["微信读书阅读时长"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }),
           let hours = Double(hoursStr) {
            book.wereadReadingHours = hours
        }

        // 开始阅读日期
        if let startedStr = columnMap["开始阅读日期"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }) {
            book.startedReadingDate = parseDateTime(startedStr)
        }

        // 状态变更时间
        if let statusChangedStr = columnMap["状态变更时间"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }) {
            book.statusChangedDate = parseDateTime(statusChangedStr)
        }

        // 解析加入时间
        if let addedStr = columnMap["加入时间"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }) {
            book.addedDate = parseDateTime(addedStr) ?? Date()
        }

        // 解析阅读状态
        if let statusStr = columnMap["阅读状态"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }) {
            book.status = mapStatusFromImport(statusStr)
        }

        // 解析读完时间
        if let finishedStr = columnMap["读完时间"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }) {
            book.finishedDate = parseDateTime(finishedStr)
        }

        // 解析书架
        if let shelfName = columnMap["所在书架"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }) {
            if let existing = bookshelfCache[shelfName] {
                book.bookshelf = existing
            } else {
                let newShelf = Bookshelf(name: shelfName)
                modelContext.insert(newShelf)
                bookshelfCache[shelfName] = newShelf
                book.bookshelf = newShelf
            }
        }

        // 解析标签（支持 / ； ; 分隔，限制最多20个标签防止恶意输入）
        if let tagsStr = columnMap["标签"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }) {
            let tagNames = Array(splitMultiValue(tagsStr)
                .prefix(20))

            var bookTags: [Tag] = []
            for tagName in tagNames {
                if let existing = tagCache[tagName] {
                    bookTags.append(existing)
                } else {
                    let newTag = Tag(name: tagName)
                    modelContext.insert(newTag)
                    tagCache[tagName] = newTag
                    bookTags.append(newTag)
                }
            }
            book.tags = bookTags
        }

        // 用户导入书标记
        if let userImportedStr = columnMap["用户导入书"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }) {
            book.isWereadUserImported = (userImportedStr == "是")
        }

        // 开始日期为估算标记
        if let estimatedStr = columnMap["开始日期为估算"].flatMap({ getCellValue(row: row, columnIndex: $0, sharedStrings: sharedStrings) }) {
            book.isStartedReadingDateEstimated = (estimatedStr == "是")
        }

        return book
    }

    nonisolated private func parseDateTime(_ str: String) -> Date? {
        let formatter = DateFormatter()
        for format in ["yyyy-MM-dd HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd", "yyyy/MM/dd"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: str) {
                return date
            }
        }
        return nil
    }

    nonisolated private func mapStatusFromImport(_ str: String) -> ReadingStatus {
        switch str {
        case "读过", "已读": return .finished
        case "在读", "正在读": return .reading
        case "想读": return .wishlist
        case "弃读": return .dropped
        case "搁置", "闲置": return .idle
        default: return .idle
        }
    }

    nonisolated private func mapStatusToExport(_ status: ReadingStatus) -> String {
        switch status {
        case .idle: return "闲置"
        case .reading: return "正在读"
        case .finished: return "已读"
        case .wishlist: return "想读"
        case .dropped: return "弃读"
        }
    }

    /// 根据 ISBN 生成封面 URL
    nonisolated private func coverURL(isbn: String?, doubanURL: String?) -> String? {
        // 使用 ISBN 通过 Open Library 获取封面（国际通用）
        if let isbn, !isbn.isEmpty {
            let cleanISBN = isbn.replacingOccurrences(of: "[^0-9Xx]", with: "", options: .regularExpression)
            if cleanISBN.count == 10 || cleanISBN.count == 13 {
                return "https://covers.openlibrary.org/b/isbn/\(cleanISBN)-L.jpg"
            }
        }
        return nil
    }

    /// 分割多值字段（支持 ；; / 作为分隔符）
    nonisolated private func splitMultiValue(_ str: String) -> [String] {
        // 支持中文分号、英文分号、斜杠、中文逗号、英文逗号作为分隔符
        let separators = CharacterSet(charactersIn: "；;/，,")
        return str.components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    nonisolated private func escapeField(_ field: String) -> String {
        Self.csvSafeField(field)
    }

    /// 导出字段安全化：制表符替换为空格；并对以 = + - @ 开头的字段前置单引号，
    /// 防止用户输入（书名/笔记等）作为公式在 Excel/Numbers 打开时被执行（CSV 公式注入）。
    static func csvSafeField(_ field: String) -> String {
        let tabSafe = field.replacingOccurrences(of: "\t", with: " ")
        if let first = tabSafe.first, "=+-@".contains(first) {
            return "'" + tabSafe
        }
        return tabSafe
    }
}

// MARK: - Errors

enum ImportError: Error, LocalizedError {
    case cannotAccessFile
    case limitExceeded
    case invalidFormat
    case noWorksheet
    case noData

    var errorDescription: String? {
        switch self {
        case .cannotAccessFile: return "无法访问文件"
        case .limitExceeded: return "书单超过导入上限，请将工作簿拆分后重试。"
        case .invalidFormat: return "文件格式无效"
        case .noWorksheet: return "未找到工作表"
        case .noData: return "文件中没有数据"
        }
    }
}

enum ExportError: Error, LocalizedError {
    case encodingFailed
    case limitExceeded

    var errorDescription: String? {
        switch self {
        case .encodingFailed: return "数据编码失败"
        case .limitExceeded: return "书单超过可完整导回的 Excel 上限。请使用整库备份保留所有数据。"
        }
    }
}

// MARK: - Column Reference Helper

extension ColumnReference {
    /// Convert column letter(s) to integer index (A=1, B=2, ..., Z=26, AA=27, ...)
    var columnIndex: Int {
        let str = self.value.uppercased()
        var result = 0
        for char in str {
            result = result * 26 + Int(char.asciiValue! - 64)
        }
        return result
    }
}
