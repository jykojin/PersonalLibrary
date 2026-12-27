import Foundation
import Observation

/// 所有维护页实例共用同一批次，可以返回查看进度或停止它。
@MainActor @Observable
final class BatchEnrichmentState {
    static let shared = BatchEnrichmentState()
    private var task: Task<Void, Never>?
    private(set) var isStopping = false
    var bookTitle = ""
    var statusText = ""
    var summary: EnrichmentBatchSummary?
    var completionMessage: String?

    func current() -> Bool { task != nil }

    @discardableResult
    func start(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never>? {
        guard task == nil else { return nil }
        bookTitle = ""
        statusText = "正在准备批量补全…"
        summary = nil
        completionMessage = nil
        let running = Task {
            await operation()
            isStopping = false
            task = nil
        }
        task = running
        return running
    }

    func cancel() {
        guard let task else { return }
        isStopping = true
        statusText = "正在停止…"
        task.cancel()
    }
}
