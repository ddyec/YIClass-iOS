import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import YIClassCore

private struct StubStreamPlan: Sendable {
    let statusCode: Int
    let headers: [String: String]
    let chunkSize: Int
    let totalBytes: Int
    let fixedBody: Data?
    let chunkDelayNanoseconds: UInt64
    let holdOpen: Bool

    init(
        statusCode: Int,
        headers: [String: String] = [:],
        chunkSize: Int = 65_536,
        totalBytes: Int = 0,
        fixedBody: Data? = nil,
        chunkDelayNanoseconds: UInt64 = 0,
        holdOpen: Bool = false
    ) {
        self.statusCode = statusCode
        self.headers = headers
        self.chunkSize = chunkSize
        self.totalBytes = totalBytes
        self.fixedBody = fixedBody
        self.chunkDelayNanoseconds = chunkDelayNanoseconds
        self.holdOpen = holdOpen
    }
}

private final class StubStreamStats: @unchecked Sendable {
    private let lock = NSLock()
    private var _bytesSent = 0
    private var _stopped = false

    func addBytes(_ count: Int) {
        lock.lock()
        _bytesSent += count
        lock.unlock()
    }

    func markStopped() {
        lock.lock()
        _stopped = true
        lock.unlock()
    }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _stopped
    }

    var bytesSent: Int {
        lock.lock()
        defer { lock.unlock() }
        return _bytesSent
    }
}

private final class StubRegistry: @unchecked Sendable {
    static let shared = StubRegistry()
    private let lock = NSLock()
    private var entries: [String: (StubStreamPlan, StubStreamStats)] = [:]

    func register(plan: StubStreamPlan) -> (URL, StubStreamStats) {
        let id = UUID().uuidString
        let url = URL(string: "https://stub.invalid/\(id)")!
        let stats = StubStreamStats()
        lock.lock()
        entries[url.absoluteString] = (plan, stats)
        lock.unlock()
        return (url, stats)
    }

    func lookup(_ url: URL?) -> (StubStreamPlan, StubStreamStats)? {
        guard let key = url?.absoluteString else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return entries[key]
    }

    func unregister(_ url: URL) {
        lock.lock()
        entries.removeValue(forKey: url.absoluteString)
        lock.unlock()
    }
}

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var currentStats: StubStreamStats?

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "stub.invalid"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    private var isLocallyStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    override func startLoading() {
        guard let url = request.url, let (plan, stats) = StubRegistry.shared.lookup(url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        lock.lock()
        currentStats = stats
        lock.unlock()

        let response = HTTPURLResponse(
            url: url,
            statusCode: plan.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: plan.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            if let fixedBody = plan.fixedBody {
                var offset = 0
                let step = max(1, plan.chunkSize)
                while offset < fixedBody.count {
                    if self.isLocallyStopped { return }
                    let end = min(offset + step, fixedBody.count)
                    let slice = fixedBody[offset..<end]
                    stats.addBytes(slice.count)
                    self.client?.urlProtocol(self, didLoad: Data(slice))
                    offset = end
                    if plan.chunkDelayNanoseconds > 0 {
                        Thread.sleep(forTimeInterval: Double(plan.chunkDelayNanoseconds) / 1_000_000_000)
                    }
                }
            } else {
                var remaining = plan.totalBytes
                let chunk = Data(repeating: UInt8(ascii: "x"), count: max(1, plan.chunkSize))
                while remaining > 0 {
                    if self.isLocallyStopped { return }
                    let toSend = min(remaining, chunk.count)
                    let payload = toSend == chunk.count ? chunk : chunk.prefix(toSend)
                    stats.addBytes(payload.count)
                    self.client?.urlProtocol(self, didLoad: Data(payload))
                    remaining -= toSend
                    if plan.chunkDelayNanoseconds > 0 {
                        Thread.sleep(forTimeInterval: Double(plan.chunkDelayNanoseconds) / 1_000_000_000)
                    }
                }
            }

            if plan.holdOpen {
                while !self.isLocallyStopped {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                return
            }

            if !self.isLocallyStopped {
                self.client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    override func stopLoading() {
        lock.lock()
        stopped = true
        let stats = currentStats
        lock.unlock()
        stats?.markStopped()
    }
}

private func makeStubSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: config)
}

@Test func oversized2xxContentLengthIsRejectedBeforeStreamingBody() async {
    let plan = StubStreamPlan(
        statusCode: 200,
        headers: ["Content-Length": "\(AIRemoteResponseReader.maxSuccessBytes + 1)"],
        chunkSize: 65_536,
        totalBytes: AIRemoteResponseReader.maxSuccessBytes + 1,
        chunkDelayNanoseconds: 5_000_000
    )
    let (url, _) = StubRegistry.shared.register(plan: plan)
    defer { StubRegistry.shared.unregister(url) }

    let session = makeStubSession()
    defer { session.invalidateAndCancel() }

    do {
        _ = try await AIRemoteResponseReader.readResponse(for: URLRequest(url: url), using: session)
        Issue.record("Expected AppFailure for oversized Content-Length")
    } catch let failure as AppFailure {
        #expect(failure.message == AIRemoteResponseReader.oversizedResponseMessage)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test func chunked2xxResponseExceedingFourMegabytesAbortsIncrementally() async {
    let totalBytes = 10_000_000
    let plan = StubStreamPlan(
        statusCode: 200,
        headers: ["Transfer-Encoding": "chunked"],
        chunkSize: 65_536,
        totalBytes: totalBytes,
        chunkDelayNanoseconds: 2_000_000
    )
    let (url, stats) = StubRegistry.shared.register(plan: plan)
    defer { StubRegistry.shared.unregister(url) }

    let session = makeStubSession()
    defer { session.invalidateAndCancel() }

    do {
        _ = try await AIRemoteResponseReader.readResponse(for: URLRequest(url: url), using: session)
        Issue.record("Expected AppFailure for chunked response exceeding 4 MB")
    } catch let failure as AppFailure {
        #expect(failure.message == AIRemoteResponseReader.oversizedResponseMessage)
        #expect(stats.bytesSent < totalBytes)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test func oversizedNon2xxStreamStopsEarlyAtErrorCapAndFormatsSafeError() async throws {
    let totalBytes = 1_000_000
    let plan = StubStreamPlan(
        statusCode: 502,
        headers: ["Transfer-Encoding": "chunked"],
        chunkSize: 16_384,
        totalBytes: totalBytes,
        chunkDelayNanoseconds: 2_000_000
    )
    let (url, stats) = StubRegistry.shared.register(plan: plan)
    defer { StubRegistry.shared.unregister(url) }

    let session = makeStubSession()
    defer { session.invalidateAndCancel() }

    let response = try await AIRemoteResponseReader.readResponse(for: URLRequest(url: url), using: session)
    #expect(!response.isSuccess)
    #expect(response.statusCode == 502)
    #expect(response.truncated)
    #expect(response.data.count == AIRemoteResponseReader.maxErrorBytes)
    #expect(stats.bytesSent < totalBytes)

    let failure = AIRemoteResponseReader.formatServiceError(
        statusCode: response.statusCode,
        data: response.data,
        apiKey: "sk-secret-key",
        hasImages: false
    )
    #expect(failure.message == "AI 请求失败（HTTP 502）：请核对接口、额度及模型。")
}

@Test func non2xxErrorWithinCapRedactsAPIKeyTruncatesTo350CharsAndIncludesImageHint() async throws {
    let secret = "sk-live-super-secret-token"
    let longSuffix = String(repeating: "A", count: 400)
    let body = Data(#"{"error":{"message":"Unauthorized key \#(secret) \#(longSuffix)"}}"#.utf8)
    let plan = StubStreamPlan(
        statusCode: 401,
        headers: ["Content-Length": "\(body.count)"],
        chunkSize: 64,
        fixedBody: body
    )
    let (url, _) = StubRegistry.shared.register(plan: plan)
    defer { StubRegistry.shared.unregister(url) }

    let session = makeStubSession()
    defer { session.invalidateAndCancel() }

    let response = try await AIRemoteResponseReader.readResponse(for: URLRequest(url: url), using: session)
    #expect(!response.isSuccess)
    #expect(response.statusCode == 401)
    #expect(!response.truncated)

    let failure = AIRemoteResponseReader.formatServiceError(
        statusCode: response.statusCode,
        data: response.data,
        apiKey: secret,
        hasImages: true
    )
    #expect(!failure.message.contains(secret))
    #expect(failure.message.contains("[已隐藏]"))
    #expect(failure.message.hasPrefix("AI 请求失败（HTTP 401）："))
    #expect(failure.message.hasSuffix(" 请确认所选模型支持图片；DeepSeek 官方可选 deepseek-flash。"))
    let prefix = "AI 请求失败（HTTP 401）："
    let suffix = " 请确认所选模型支持图片；DeepSeek 官方可选 deepseek-flash。"
    let detailLength = failure.message.count - prefix.count - suffix.count
    #expect(detailLength == 350)
}

@Test func validChunked2xxResponseUnderCapParsesViaAIChatResponseTurn() async throws {
    let payload = Data(#"{"choices":[{"message":{"role":"assistant","content":"OK"},"finish_reason":"stop"}]}"#.utf8)
    let plan = StubStreamPlan(
        statusCode: 200,
        headers: ["Transfer-Encoding": "chunked"],
        chunkSize: 13,
        fixedBody: payload
    )
    let (url, _) = StubRegistry.shared.register(plan: plan)
    defer { StubRegistry.shared.unregister(url) }

    let session = makeStubSession()
    defer { session.invalidateAndCancel() }

    let response = try await AIRemoteResponseReader.readResponse(for: URLRequest(url: url), using: session)
    #expect(response.isSuccess)
    #expect(response.statusCode == 200)
    #expect(!response.truncated)
    let turn = try AIChatResponse.turn(from: response.data)
    #expect(turn.content == "OK")
}

@Test func taskCancellationTerminatesInFlightStreamCleanly() async {
    let plan = StubStreamPlan(
        statusCode: 200,
        headers: ["Transfer-Encoding": "chunked"],
        chunkSize: 1024,
        totalBytes: 1024,
        holdOpen: true
    )
    let (url, stats) = StubRegistry.shared.register(plan: plan)
    defer { StubRegistry.shared.unregister(url) }

    let session = makeStubSession()
    defer { session.invalidateAndCancel() }

    let task = Task {
        try await AIRemoteResponseReader.readResponse(for: URLRequest(url: url), using: session)
    }

    try? await Task.sleep(for: .milliseconds(50))
    task.cancel()

    do {
        _ = try await task.value
        Issue.record("Expected cancellation error")
    } catch is CancellationError {
        // Expected on cancellation
    } catch let error as URLError where error.code == .cancelled {
        // Also expected from URLSession cancellation
    } catch {
        Issue.record("Expected cancellation error, got \(error)")
    }

    try? await Task.sleep(for: .milliseconds(50))
    #expect(stats.isStopped)
}

@Test func readBoundedBytesEnforcesExactCapForSuccessAndErrorModes() async throws {
    func byteStream(_ bytes: [UInt8]) -> AsyncStream<UInt8> {
        AsyncStream { continuation in
            for byte in bytes {
                continuation.yield(byte)
            }
            continuation.finish()
        }
    }

    let exact = try await AIRemoteResponseReader.readBoundedBytes(
        from: byteStream([1, 2, 3, 4]),
        maximumBytes: 4,
        failOnOverflow: true
    )
    #expect(exact.data == Data([1, 2, 3, 4]))
    #expect(!exact.truncated)

    do {
        _ = try await AIRemoteResponseReader.readBoundedBytes(
            from: byteStream([1, 2, 3, 4, 5]),
            maximumBytes: 4,
            failOnOverflow: true
        )
        Issue.record("Expected AppFailure when byte stream exceeds cap")
    } catch let failure as AppFailure {
        #expect(failure.message == AIRemoteResponseReader.oversizedResponseMessage)
    }

    let truncated = try await AIRemoteResponseReader.readBoundedBytes(
        from: byteStream([10, 20, 30, 40, 50]),
        maximumBytes: 3,
        failOnOverflow: false
    )
    #expect(truncated.data == Data([10, 20, 30]))
    #expect(truncated.truncated)
}
