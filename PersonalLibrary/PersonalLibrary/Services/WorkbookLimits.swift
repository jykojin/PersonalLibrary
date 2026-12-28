import Foundation
import ZIPFoundation

/// Excel 解析器会把 XML 完整解码为对象，先在有限的文件、解压和结构预算内检查。
struct WorkbookLimits: Sendable {
    var fileBytes = 10_000_000
    var expandedBytes = 32_000_000
    var rows = 20_000
    var cellCharacters = 32_767

    func read(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true else { throw ImportError.cannotAccessFile }
            if let size = info.fileSize, size > fileBytes { throw ImportError.limitExceeded }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var data = Data()
            // 同时校验实际读取量，覆盖读取期间被替换或大小未知的文件。
            while let bytes = try file.read(upToCount: min(65_536, fileBytes - data.count + 1)), !bytes.isEmpty {
                guard bytes.count <= fileBytes - data.count else { throw ImportError.limitExceeded }
                data.append(bytes)
            }
            return data
        } catch let error as ImportError {
            throw error
        } catch {
            throw ImportError.cannotAccessFile
        }
    }

    func validate(_ data: Data) throws {
        guard data.count <= fileBytes else { throw ImportError.limitExceeded }
        guard let archive = try? Archive(data: data, accessMode: .read, pathEncoding: nil) else { throw ImportError.invalidFormat }
        var seen = Set<String>()
        var remaining = expandedBytes
        for entry in archive {
            guard seen.insert(entry.path).inserted, entry.type != .symlink else { throw ImportError.invalidFormat }
            guard seen.count <= 1_024, entry.uncompressedSize <= UInt64(remaining) else { throw ImportError.limitExceeded }
            guard entry.type == .file else { continue }
            let xmlPart = ["xml", "rels"].contains((entry.path as NSString).pathExtension.lowercased())
            var xml = Data()
            var actual = 0
            let checksum = try archive.extract(entry, bufferSize: 32_768) { bytes in
                guard bytes.count <= remaining else { throw ImportError.limitExceeded }
                remaining -= bytes.count
                actual += bytes.count
                if xmlPart { xml.append(bytes) }
            }
            guard actual == entry.uncompressedSize, checksum == entry.checksum else { throw ImportError.invalidFormat }
            if xmlPart {
                let budget = WorkbookXMLBudget(limits: self)
                let parser = XMLParser(data: xml)
                parser.shouldProcessNamespaces = true
                parser.shouldResolveExternalEntities = false
                parser.externalEntityResolvingPolicy = .never
                parser.delegate = budget
                let parsed = parser.parse()
                if let failure = budget.failure { throw failure }
                guard parsed else { throw ImportError.invalidFormat }
            }
        }
    }
}

private final class WorkbookXMLBudget: NSObject, XMLParserDelegate {
    let limits: WorkbookLimits
    private(set) var failure: ImportError?
    private var rows = 0
    private var elements = 0
    private var depth = 0
    private var cellDepth: Int?
    private var cellLength = 0

    init(limits: WorkbookLimits) { self.limits = limits }

    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                qualifiedName: String?, attributes: [String: String]) {
        elements += 1
        depth += 1
        if name == "c", let address = attributes["r"], !Self.isExcelCell(address) {
            failure = .invalidFormat
            parser.abortParsing()
            return
        }
        if name == "row" { rows += 1 }
        if cellDepth == nil && (name == "c" || name == "si") {
            cellDepth = depth
            cellLength = 0
        }
        if rows > limits.rows || elements > 750_000 || depth > 128 {
            failure = .limitExceeded
            parser.abortParsing()
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard cellDepth != nil else { return }
        cellLength += string.utf16.count
        if cellLength > limits.cellCharacters {
            failure = .limitExceeded
            parser.abortParsing()
        }
    }

    func parser(_ parser: XMLParser, foundCDATA data: Data) {
        self.parser(parser, foundCharacters: String(decoding: data, as: UTF8.self))
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        if depth == cellDepth { cellDepth = nil }
        depth -= 1
    }

    func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
        failure = .invalidFormat
        parser.abortParsing()
    }

    // XLSX 的坐标范围是 A1 ... XFD1048576。在 CoreXLSX 解码列号前验证。
    private static func isExcelCell(_ address: String) -> Bool {
        guard address.utf8.count <= 10 else { return false }
        let letters = address.utf8.prefix { (65...90).contains($0) }
        let digits = address.utf8.dropFirst(letters.count)
        guard (1...3).contains(letters.count), !digits.isEmpty,
              digits.allSatisfy({ (48...57).contains($0) }) else { return false }
        let column = letters.reduce(0) { $0 * 26 + Int($1) - 64 }
        let row = digits.reduce(0) { $0 * 10 + Int($1) - 48 }
        return column <= 16_384 && (1...1_048_576).contains(row)
    }
}
