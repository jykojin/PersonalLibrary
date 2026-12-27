import Foundation

/// 文件日志工具 — 写入应用私有缓存目录，支持 rotation
/// - 单文件最大 2MB
/// - 保留最近 3 个日志文件
/// - 文件命名: app.log (当前), app.1.log, app.2.log
final class FileLogger: @unchecked Sendable {
    static let shared = FileLogger()

    private let queue = DispatchQueue(label: "com.example.PersonalLibrary.FileLogger")
    private let logDirectory: URL
    private let currentLogURL: URL
    private let maxFileSize: UInt64 = 2 * 1024 * 1024  // 2MB
    private let maxFiles = 3

    init(caches: URL = URL.cachesDirectory, documents: URL = URL.documentsDirectory,
         temporary: URL = FileManager.default.temporaryDirectory) {
        let fm = FileManager.default
        logDirectory = caches.appendingPathComponent("PersonalLibraryDiagnostics", isDirectory: true)
        currentLogURL = logDirectory.appendingPathComponent("app.log")
        try? fm.createDirectory(at: logDirectory, withIntermediateDirectories: true,
                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        // 旧版文件含明文书目，仅清理应用生成的三个轮换文件和带时间戳的分享副本。
        let legacy = documents.appendingPathComponent("logs", isDirectory: true)
        for name in ["app.log", "app.1.log", "app.2.log"] {
            try? fm.removeItem(at: legacy.appendingPathComponent(name))
        }
        if let exports = try? fm.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil) {
            for file in exports where file.lastPathComponent.range(
                of: #"^PersonalLibrary_logs_[0-9]{8}_[0-9]{6}\.txt$"#, options: .regularExpression
            ) != nil {
                try? fm.removeItem(at: file)
            }
        }
    }

    func log(_ message: AppLogger.Message, level: AppLogger.Level? = .info, category: StaticString = "General") {
        let formatted = "[\(level?.prefix ?? "PERF")][\(category)] \(message.sanitized)"
        #if DEBUG
        print(formatted)
        #endif
        queue.async { [weak self] in
            let line = "[\(Self.timeFormatter.string(from: Date()))] \(formatted)\n"
            self?.appendToFile(line)
            self?.rotateIfNeeded()
        }
    }

    // MARK: - File Access (for export UI)

    /// 返回所有日志文件路径（最新在前）
    var logFiles: [URL] {
        queue.sync { listLogFiles() }
    }

    /// 当前日志文件大小（字节）
    var currentFileSize: UInt64 {
        queue.sync {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: currentLogURL.path) else {
                return 0
            }
            return attrs[.size] as? UInt64 ?? 0
        }
    }

    /// 所有日志文件总大小（字节）
    var totalSize: UInt64 {
        queue.sync {
            let fm = FileManager.default
            return listLogFiles().reduce(0) { total, url in
                let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
                return total + size
            }
        }
    }

    /// 清空所有日志
    func clearAll() {
        queue.async { [weak self] in
            guard let self else { return }
            for file in self.listLogFiles() {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// 内部方法：列出日志文件（调用方需已在 queue 上）
    private func listLogFiles() -> [URL] {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(at: logDirectory, includingPropertiesForKeys: [.fileSizeKey]) else {
            return []
        }
        return ["app.log", "app.1.log", "app.2.log"].compactMap { name in
            contents.first { $0.lastPathComponent == name }
        }
    }

    /// 合并所有日志内容（用于导出）
    /// 在 queue 上同步执行，确保与写入不冲突
    func mergedContent() -> String {
        queue.sync {
            let files = listLogFiles().reversed()
            var result = ""
            for file in files {
                if let data = try? Data(contentsOf: file) {
                    let content = String(data: data, encoding: .utf8)
                        ?? String(data: data, encoding: .isoLatin1)
                        ?? ""
                    result += content
                } else {
                    result += "[ERROR] Failed to read: \(file.lastPathComponent)\n"
                }
            }
            return result
        }
    }

    /// 日志目录路径
    var directoryPath: String { logDirectory.path }

    // MARK: - Private

    private func appendToFile(_ text: String) {
        guard let data = text.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: currentLogURL.path) {
            if let handle = try? FileHandle(forWritingTo: currentLogURL) {
                handle.seekToEndOfFile()
                handle.write(data)
                handle.closeFile()
            }
        } else {
            try? data.write(to: currentLogURL)
        }
    }

    private func rotateIfNeeded() {
        // 直接读文件大小（已在 queue 内，不能调用 queue.sync 的 currentFileSize）
        let size = (try? FileManager.default.attributesOfItem(atPath: currentLogURL.path)[.size] as? UInt64) ?? 0
        guard size > maxFileSize else { return }

        let fm = FileManager.default

        // 删除最老的文件
        let oldest = logDirectory.appendingPathComponent("app.\(maxFiles - 1).log")
        try? fm.removeItem(at: oldest)

        // 依次重命名: app.1.log → app.2.log, app.log → app.1.log
        for i in stride(from: maxFiles - 2, through: 1, by: -1) {
            let src = logDirectory.appendingPathComponent("app.\(i).log")
            let dst = logDirectory.appendingPathComponent("app.\(i + 1).log")
            try? fm.moveItem(at: src, to: dst)
        }

        // 当前文件变为 app.1.log
        let archived = logDirectory.appendingPathComponent("app.1.log")
        try? fm.moveItem(at: currentLogURL, to: archived)

        // 创建新的空文件
        let header = "--- ROTATED \(Self.dateFormatter.string(from: Date())) ---\n"
        try? header.data(using: .utf8)?.write(to: currentLogURL)
    }

    // MARK: - Formatters

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()
}
