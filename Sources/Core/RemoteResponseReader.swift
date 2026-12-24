import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct BoundedHTTPResponse: Sendable, Equatable {
    public let statusCode: Int
    public let data: Data
    public let truncated: Bool

    public var isSuccess: Bool { (200...299).contains(statusCode) }

    public init(statusCode: Int, data: Data, truncated: Bool = false) {
        self.statusCode = statusCode
        self.data = data
        self.truncated = truncated
    }
}

public final class AIRemoteBoundedSession: @unchecked Sendable {
    public static func makeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 190
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        return config
    }

    private let delegate: BoundedSessionDelegate
    private let session: URLSession

    public init(configuration: URLSessionConfiguration = AIRemoteBoundedSession.makeSessionConfiguration()) {
        let delegate = BoundedSessionDelegate()
        self.delegate = delegate
        self.session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    public func readResponse(
        for request: URLRequest,
        maxSuccessBytes: Int = AIRemoteResponseReader.maxSuccessBytes,
        maxErrorBytes: Int = AIRemoteResponseReader.maxErrorBytes
    ) async throws -> BoundedHTTPResponse {
        try Task.checkCancellation()
        let entry = BoundedTaskEntry(
            maxSuccessBytes: max(0, maxSuccessBytes),
            maxErrorBytes: max(0, maxErrorBytes)
        )
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(
                    request: request,
                    session: session,
                    entry: entry,
                    continuation: continuation
                )
            }
        } onCancel: {
            delegate.cancel(entry)
        }
    }

    public func invalidateAndCancel() {
        delegate.invalidateAll()
        session.invalidateAndCancel()
    }
}

public enum AIRemoteResponseReader {
    public static let maxSuccessBytes = 4_000_000
    public static let maxErrorBytes = 65_536
    public static let oversizedResponseMessage = "AI 返回内容过大。"

    public static func readResponse(
        for request: URLRequest,
        configuration makeConfiguration: @Sendable () -> URLSessionConfiguration = { AIRemoteBoundedSession.makeSessionConfiguration() },
        maxSuccessBytes: Int = AIRemoteResponseReader.maxSuccessBytes,
        maxErrorBytes: Int = AIRemoteResponseReader.maxErrorBytes
    ) async throws -> BoundedHTTPResponse {
        let boundedSession = AIRemoteBoundedSession(configuration: makeConfiguration())
        defer { boundedSession.invalidateAndCancel() }
        return try await boundedSession.readResponse(
            for: request,
            maxSuccessBytes: maxSuccessBytes,
            maxErrorBytes: maxErrorBytes
        )
    }

    public static func formatServiceError(
        statusCode: Int,
        data: Data,
        apiKey: String,
        hasImages: Bool,
        hasFiles: Bool = false
    ) -> AppFailure {
        struct ServiceError: Decodable {
            struct Detail: Decodable { var message: String? }
            var error: Detail?
        }
        let detail = (try? JSONDecoder().decode(ServiceError.self, from: data))?.error?.message ?? "请核对接口、额度及模型。"
        let redacted = apiKey.isEmpty ? detail : detail.replacingOccurrences(of: apiKey, with: "[已隐藏]")
        let safeDetail = String(redacted.prefix(350))
        let imageHint = hasImages ? " 请确认所选模型支持图片；DeepSeek 官方可选 deepseek-flash。" : ""
        let fileHint = hasFiles ? " 请确认所选模型与接口支持直接上传文件，或关闭「PDF 优先直传原始文件」。" : ""
        return AppFailure("AI 请求失败（HTTP \(statusCode)）：\(safeDetail)" + imageHint + fileHint)
    }
}

private final class BoundedTaskEntry: @unchecked Sendable {
    let maxSuccessBytes: Int
    let maxErrorBytes: Int

    var continuation: CheckedContinuation<BoundedHTTPResponse, any Error>?
    var task: URLSessionDataTask?
    var taskIdentifier: Int?
    var statusCode: Int = 0
    var isSuccess: Bool = false
    var buffer = Data()
    var truncated = false
    var finished = false

    init(maxSuccessBytes: Int, maxErrorBytes: Int) {
        self.maxSuccessBytes = maxSuccessBytes
        self.maxErrorBytes = maxErrorBytes
    }
}

private final class BoundedSessionDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let maxInitialReserveBytes = 262_144

    private let lock = NSLock()
    private var entries: [Int: BoundedTaskEntry] = [:]
    private var invalidated = false

    func start(
        request: URLRequest,
        session: URLSession,
        entry: BoundedTaskEntry,
        continuation: CheckedContinuation<BoundedHTTPResponse, any Error>
    ) {
        lock.lock()
        if invalidated || entry.finished {
            entry.finished = true
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        let task = session.dataTask(with: request)
        entry.continuation = continuation
        entry.task = task
        entry.taskIdentifier = task.taskIdentifier
        entries[task.taskIdentifier] = entry
        lock.unlock()
        task.resume()
    }

    func cancel(_ entry: BoundedTaskEntry) {
        lock.lock()
        let (cont, task) = finishEntryLocked(entry)
        lock.unlock()
        task?.cancel()
        cont?.resume(throwing: CancellationError())
    }

    func invalidateAll() {
        lock.lock()
        invalidated = true
        let pending = Array(entries.values)
        entries.removeAll()
        var completions: [(CheckedContinuation<BoundedHTTPResponse, any Error>?, URLSessionDataTask?)] = []
        completions.reserveCapacity(pending.count)
        for entry in pending {
            completions.append(finishEntryLocked(entry))
        }
        lock.unlock()

        for (cont, task) in completions {
            task?.cancel()
            cont?.resume(throwing: CancellationError())
        }
    }

    private func finishEntryLocked(
        _ entry: BoundedTaskEntry
    ) -> (CheckedContinuation<BoundedHTTPResponse, any Error>?, URLSessionDataTask?) {
        if entry.finished { return (nil, nil) }
        entry.finished = true
        if let id = entry.taskIdentifier {
            entries.removeValue(forKey: id)
        }
        let cont = entry.continuation
        entry.continuation = nil
        let task = entry.task
        entry.task = nil
        return (cont, task)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        guard let entry = entries[dataTask.taskIdentifier], !entry.finished else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        guard let http = response as? HTTPURLResponse else {
            let (cont, _) = finishEntryLocked(entry)
            lock.unlock()
            completionHandler(.cancel)
            cont?.resume(returning: BoundedHTTPResponse(statusCode: 0, data: Data(), truncated: false))
            return
        }

        let success = (200...299).contains(http.statusCode)
        if success,
           http.expectedContentLength != NSURLSessionTransferSizeUnknown,
           http.expectedContentLength >= 0,
           http.expectedContentLength > Int64(entry.maxSuccessBytes) {
            let (cont, _) = finishEntryLocked(entry)
            lock.unlock()
            completionHandler(.cancel)
            cont?.resume(throwing: AppFailure(AIRemoteResponseReader.oversizedResponseMessage))
            return
        }

        entry.statusCode = http.statusCode
        entry.isSuccess = success
        let limit = success ? entry.maxSuccessBytes : entry.maxErrorBytes
        if http.expectedContentLength > 0 && http.expectedContentLength <= Int64(limit) {
            entry.buffer.reserveCapacity(min(Int(http.expectedContentLength), Self.maxInitialReserveBytes))
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard let entry = entries[dataTask.taskIdentifier], !entry.finished else {
            lock.unlock()
            return
        }

        if entry.isSuccess {
            if data.count > entry.maxSuccessBytes - entry.buffer.count {
                let (cont, _) = finishEntryLocked(entry)
                lock.unlock()
                dataTask.cancel()
                cont?.resume(throwing: AppFailure(AIRemoteResponseReader.oversizedResponseMessage))
                return
            }
            entry.buffer.append(data)
            lock.unlock()
        } else {
            let remaining = entry.maxErrorBytes - entry.buffer.count
            if data.count > remaining {
                if remaining > 0 {
                    entry.buffer.append(data.prefix(remaining))
                }
                entry.truncated = true
                let result = BoundedHTTPResponse(statusCode: entry.statusCode, data: entry.buffer, truncated: true)
                let (cont, _) = finishEntryLocked(entry)
                lock.unlock()
                dataTask.cancel()
                cont?.resume(returning: result)
                return
            }
            entry.buffer.append(data)
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        guard let entry = entries[task.taskIdentifier], !entry.finished else {
            lock.unlock()
            return
        }
        let result = BoundedHTTPResponse(statusCode: entry.statusCode, data: entry.buffer, truncated: entry.truncated)
        let (cont, _) = finishEntryLocked(entry)
        lock.unlock()

        if let error {
            cont?.resume(throwing: error)
        } else {
            cont?.resume(returning: result)
        }
    }
}
