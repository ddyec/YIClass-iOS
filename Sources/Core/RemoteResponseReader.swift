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

public enum AIRemoteResponseReader {
    public static let maxSuccessBytes = 4_000_000
    public static let maxErrorBytes = 65_536
    public static let oversizedResponseMessage = "AI 返回内容过大。"

    public static func readResponse(
        for request: URLRequest,
        using session: URLSession,
        maxSuccessBytes: Int = AIRemoteResponseReader.maxSuccessBytes,
        maxErrorBytes: Int = AIRemoteResponseReader.maxErrorBytes
    ) async throws -> BoundedHTTPResponse {
        try Task.checkCancellation()
        let successLimit = max(0, maxSuccessBytes)
        let errorLimit = max(0, maxErrorBytes)

        #if !canImport(FoundationNetworking)
        let (bytes, response) = try await session.bytes(for: request)
        var finishedNormally = false
        defer {
            if !finishedNormally {
                bytes.task.cancel()
            }
        }

        guard let http = response as? HTTPURLResponse else {
            return BoundedHTTPResponse(statusCode: 0, data: Data(), truncated: false)
        }

        let isSuccess = (200...299).contains(http.statusCode)
        if isSuccess {
            if http.expectedContentLength != NSURLSessionTransferSizeUnknown,
               http.expectedContentLength >= 0,
               http.expectedContentLength > Int64(successLimit) {
                throw AppFailure(oversizedResponseMessage)
            }
            let (data, _) = try await readBoundedBytes(
                from: bytes,
                maximumBytes: successLimit,
                expectedLength: http.expectedContentLength,
                failOnOverflow: true
            )
            finishedNormally = true
            return BoundedHTTPResponse(statusCode: http.statusCode, data: data, truncated: false)
        } else {
            let (data, truncated) = try await readBoundedBytes(
                from: bytes,
                maximumBytes: errorLimit,
                expectedLength: http.expectedContentLength,
                failOnOverflow: false
            )
            finishedNormally = !truncated
            return BoundedHTTPResponse(statusCode: http.statusCode, data: data, truncated: truncated)
        }
        #else
        return try await readResponseLinux(
            for: request,
            configuration: session.configuration,
            maxSuccessBytes: successLimit,
            maxErrorBytes: errorLimit
        )
        #endif
    }

    public static func readBoundedBytes<S: AsyncSequence>(
        from sequence: S,
        maximumBytes: Int,
        expectedLength: Int64 = Int64(NSURLSessionTransferSizeUnknown),
        failOnOverflow: Bool
    ) async throws -> (data: Data, truncated: Bool) where S.Element == UInt8 {
        let limit = max(0, maximumBytes)
        var data = Data()
        if expectedLength > 0 && expectedLength <= Int64(limit) {
            data.reserveCapacity(Int(expectedLength))
        }

        var truncated = false
        for try await byte in sequence {
            if data.count & 4095 == 0 {
                try Task.checkCancellation()
            }
            if data.count >= limit {
                if failOnOverflow {
                    throw AppFailure(oversizedResponseMessage)
                }
                truncated = true
                break
            }
            data.append(byte)
        }
        try Task.checkCancellation()
        return (data, truncated)
    }

    public static func formatServiceError(
        statusCode: Int,
        data: Data,
        apiKey: String,
        hasImages: Bool
    ) -> AppFailure {
        struct ServiceError: Decodable {
            struct Detail: Decodable { var message: String? }
            var error: Detail?
        }
        let detail = (try? JSONDecoder().decode(ServiceError.self, from: data))?.error?.message ?? "请核对接口、额度及模型。"
        let redacted = apiKey.isEmpty ? detail : detail.replacingOccurrences(of: apiKey, with: "[已隐藏]")
        let safeDetail = String(redacted.prefix(350))
        let imageHint = hasImages ? " 请确认所选模型支持图片；DeepSeek 官方可选 deepseek-flash。" : ""
        return AppFailure("AI 请求失败（HTTP \(statusCode)）：\(safeDetail)" + imageHint)
    }
}

#if canImport(FoundationNetworking)
private final class BoundedStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxSuccessBytes: Int
    private let maxErrorBytes: Int
    private let lock = NSLock()

    private var continuation: CheckedContinuation<BoundedHTTPResponse, any Error>?
    private var statusCode: Int = 0
    private var isSuccess: Bool = false
    private var buffer = Data()
    private var truncated = false
    private var finished = false
    private var activeTask: URLSessionDataTask?
    private var activeSession: URLSession?

    init(maxSuccessBytes: Int, maxErrorBytes: Int) {
        self.maxSuccessBytes = maxSuccessBytes
        self.maxErrorBytes = maxErrorBytes
    }

    func start(
        request: URLRequest,
        configuration: URLSessionConfiguration,
        continuation: CheckedContinuation<BoundedHTTPResponse, any Error>
    ) {
        lock.lock()
        if finished {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        let task = session.dataTask(with: request)
        self.activeSession = session
        self.activeTask = task
        lock.unlock()
        task.resume()
    }

    func cancel() {
        let (cont, task, session) = finishState()
        task?.cancel()
        session?.invalidateAndCancel()
        cont?.resume(throwing: CancellationError())
    }

    private func finishState() -> (CheckedContinuation<BoundedHTTPResponse, any Error>?, URLSessionDataTask?, URLSession?) {
        lock.lock()
        defer { lock.unlock() }
        if finished { return (nil, nil, nil) }
        finished = true
        let cont = continuation
        continuation = nil
        let task = activeTask
        activeTask = nil
        let session = activeSession
        activeSession = nil
        return (cont, task, session)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            let (cont, _, activeSession) = finishState()
            completionHandler(.cancel)
            activeSession?.invalidateAndCancel()
            cont?.resume(returning: BoundedHTTPResponse(statusCode: 0, data: Data(), truncated: false))
            return
        }

        let success = (200...299).contains(http.statusCode)
        if success,
           http.expectedContentLength != NSURLSessionTransferSizeUnknown,
           http.expectedContentLength >= 0,
           http.expectedContentLength > Int64(maxSuccessBytes) {
            let (cont, _, activeSession) = finishState()
            completionHandler(.cancel)
            activeSession?.invalidateAndCancel()
            cont?.resume(throwing: AppFailure(AIRemoteResponseReader.oversizedResponseMessage))
            return
        }

        lock.lock()
        if finished {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        statusCode = http.statusCode
        isSuccess = success
        let limit = success ? maxSuccessBytes : maxErrorBytes
        if http.expectedContentLength > 0 && http.expectedContentLength <= Int64(limit) {
            buffer.reserveCapacity(Int(http.expectedContentLength))
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        if isSuccess {
            if buffer.count + data.count > maxSuccessBytes {
                finished = true
                let cont = continuation
                continuation = nil
                let activeSession = activeSession
                self.activeSession = nil
                self.activeTask = nil
                lock.unlock()
                dataTask.cancel()
                activeSession?.invalidateAndCancel()
                cont?.resume(throwing: AppFailure(AIRemoteResponseReader.oversizedResponseMessage))
                return
            }
            buffer.append(data)
            lock.unlock()
        } else {
            let remaining = maxErrorBytes - buffer.count
            if data.count > remaining {
                if remaining > 0 {
                    buffer.append(data.prefix(remaining))
                }
                truncated = true
                finished = true
                let result = BoundedHTTPResponse(statusCode: statusCode, data: buffer, truncated: true)
                let cont = continuation
                continuation = nil
                let activeSession = activeSession
                self.activeSession = nil
                self.activeTask = nil
                lock.unlock()
                dataTask.cancel()
                activeSession?.invalidateAndCancel()
                cont?.resume(returning: result)
                return
            }
            buffer.append(data)
            lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        let activeSession = activeSession
        self.activeSession = nil
        self.activeTask = nil
        let result = BoundedHTTPResponse(statusCode: statusCode, data: buffer, truncated: truncated)
        lock.unlock()

        activeSession?.finishTasksAndInvalidate()
        if let error {
            cont?.resume(throwing: error)
        } else {
            cont?.resume(returning: result)
        }
    }
}

private extension AIRemoteResponseReader {
    static func readResponseLinux(
        for request: URLRequest,
        configuration: URLSessionConfiguration,
        maxSuccessBytes: Int,
        maxErrorBytes: Int
    ) async throws -> BoundedHTTPResponse {
        let delegate = BoundedStreamDelegate(maxSuccessBytes: maxSuccessBytes, maxErrorBytes: maxErrorBytes)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(request: request, configuration: configuration, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }
}
#endif
