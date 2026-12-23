import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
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

private func makeStubConfiguration() -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    return config
}

#if canImport(Darwin)
private let tcpSocketStream = SOCK_STREAM
private let shutdownReadWrite = SHUT_RDWR
#else
private let tcpSocketStream = Int32(SOCK_STREAM.rawValue)
private let shutdownReadWrite = Int32(SHUT_RDWR)
#endif

private final class LoopbackRedirectServer: @unchecked Sendable {
    private let listenFD: Int32
    let port: UInt16
    private let lock = NSLock()
    private var _redirectHits = 0
    private var _targetHits = 0
    private var _leakedAuthorization = false
    private var _closed = false

    var redirectHits: Int {
        lock.lock(); defer { lock.unlock() }; return _redirectHits
    }

    var targetHits: Int {
        lock.lock(); defer { lock.unlock() }; return _targetHits
    }

    var leakedAuthorization: Bool {
        lock.lock(); defer { lock.unlock() }; return _leakedAuthorization
    }

    init() throws {
        let fd = socket(AF_INET, tcpSocketStream, 0)
        guard fd >= 0 else { throw AppFailure("Failed to create test socket") }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, listen(fd, 4) == 0 else {
            close(fd)
            throw AppFailure("Failed to bind/listen test socket")
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(fd, sockPtr, &addrLen)
            }
        }
        guard nameResult == 0 else {
            close(fd)
            throw AppFailure("Failed to read bound port")
        }

        self.listenFD = fd
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.serveLoop()
        }
    }

    private func serveLoop() {
        let portNumber = self.port
        while true {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 { break }
            defer { close(clientFD) }

            var buffer = [UInt8](repeating: 0, count: 4096)
            let bytesRead = recv(clientFD, &buffer, buffer.count, 0)
            guard bytesRead > 0 else { continue }
            let rawRequest = String(decoding: buffer.prefix(bytesRead), as: UTF8.self)
            let firstLine = rawRequest.split(separator: "\r\n", maxSplits: 1).first ?? ""

            let response: String
            if firstLine.contains(" /redirect ") {
                lock.lock()
                _redirectHits += 1
                lock.unlock()
                response = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(portNumber)/target\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            } else {
                lock.lock()
                _targetHits += 1
                if rawRequest.localizedCaseInsensitiveContains("authorization:") {
                    _leakedAuthorization = true
                }
                lock.unlock()
                let body = #"{"choices":[{"message":{"role":"assistant","content":"LEAKED"}}]}"#
                response = "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            }

            let responseBytes = Array(response.utf8)
            _ = responseBytes.withUnsafeBytes { rawBuf in
                send(clientFD, rawBuf.baseAddress, rawBuf.count, 0)
            }
        }
    }

    func stop() {
        lock.lock()
        let alreadyClosed = _closed
        _closed = true
        lock.unlock()
        if !alreadyClosed {
            shutdown(listenFD, shutdownReadWrite)
            close(listenFD)
        }
    }

    deinit {
        stop()
    }
}

@Test func httpRedirectIsNotFollowedAndDoesNotLeakAuthorizationHeader() async throws {
    let server = try LoopbackRedirectServer()
    defer { server.stop() }

    let redirectURL = URL(string: "http://127.0.0.1:\(server.port)/redirect")!
    var request = URLRequest(url: redirectURL)
    request.setValue("Bearer sk-top-secret-key", forHTTPHeaderField: "Authorization")

    let response = try await AIRemoteResponseReader.readResponse(
        for: request,
        configuration: { .ephemeral }
    )
    #expect(!response.isSuccess)
    #expect(response.statusCode == 302)
    #expect(server.redirectHits == 1)
    #expect(server.targetHits == 0)
    #expect(!server.leakedAuthorization)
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

    do {
        _ = try await AIRemoteResponseReader.readResponse(
            for: URLRequest(url: url),
            configuration: makeStubConfiguration
        )
        Issue.record("Expected AppFailure for oversized Content-Length")
    } catch let failure as AppFailure {
        #expect(failure.message == AIRemoteResponseReader.oversizedResponseMessage)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test func chunked2xxResponseExceedingFourMegabytesAbortsIncrementally() async {
    let totalBytes = 20_000_000
    let plan = StubStreamPlan(
        statusCode: 200,
        headers: ["Transfer-Encoding": "chunked"],
        chunkSize: 262_144,
        totalBytes: totalBytes,
        chunkDelayNanoseconds: 15_000_000
    )
    let (url, stats) = StubRegistry.shared.register(plan: plan)
    defer { StubRegistry.shared.unregister(url) }

    do {
        _ = try await AIRemoteResponseReader.readResponse(
            for: URLRequest(url: url),
            configuration: makeStubConfiguration
        )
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
        chunkDelayNanoseconds: 10_000_000
    )
    let (url, stats) = StubRegistry.shared.register(plan: plan)
    defer { StubRegistry.shared.unregister(url) }

    let response = try await AIRemoteResponseReader.readResponse(
        for: URLRequest(url: url),
        configuration: makeStubConfiguration
    )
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

    let response = try await AIRemoteResponseReader.readResponse(
        for: URLRequest(url: url),
        configuration: makeStubConfiguration
    )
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

    let response = try await AIRemoteResponseReader.readResponse(
        for: URLRequest(url: url),
        configuration: makeStubConfiguration
    )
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

    let task = Task {
        try await AIRemoteResponseReader.readResponse(
            for: URLRequest(url: url),
            configuration: makeStubConfiguration
        )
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

@Test func exactByteCapBoundariesWorkForSuccessAndErrorResponses() async throws {
    let exactSuccess = Data([1, 2, 3, 4])
    let (exactURL, _) = StubRegistry.shared.register(plan: StubStreamPlan(
        statusCode: 200,
        headers: ["Transfer-Encoding": "chunked"],
        chunkSize: 2,
        fixedBody: exactSuccess
    ))
    defer { StubRegistry.shared.unregister(exactURL) }

    let exactResponse = try await AIRemoteResponseReader.readResponse(
        for: URLRequest(url: exactURL),
        configuration: makeStubConfiguration,
        maxSuccessBytes: 4,
        maxErrorBytes: 3
    )
    #expect(exactResponse.isSuccess)
    #expect(exactResponse.data == exactSuccess)
    #expect(!exactResponse.truncated)

    let overflowSuccess = Data([1, 2, 3, 4, 5])
    let (overflowURL, _) = StubRegistry.shared.register(plan: StubStreamPlan(
        statusCode: 200,
        headers: ["Transfer-Encoding": "chunked"],
        chunkSize: 2,
        fixedBody: overflowSuccess
    ))
    defer { StubRegistry.shared.unregister(overflowURL) }

    do {
        _ = try await AIRemoteResponseReader.readResponse(
            for: URLRequest(url: overflowURL),
            configuration: makeStubConfiguration,
            maxSuccessBytes: 4,
            maxErrorBytes: 3
        )
        Issue.record("Expected AppFailure when 2xx stream exceeds exact cap")
    } catch let failure as AppFailure {
        #expect(failure.message == AIRemoteResponseReader.oversizedResponseMessage)
    }

    let exactError = Data([10, 20, 30])
    let (exactErrorURL, _) = StubRegistry.shared.register(plan: StubStreamPlan(
        statusCode: 500,
        headers: ["Transfer-Encoding": "chunked"],
        chunkSize: 2,
        fixedBody: exactError
    ))
    defer { StubRegistry.shared.unregister(exactErrorURL) }

    let exactErrorResponse = try await AIRemoteResponseReader.readResponse(
        for: URLRequest(url: exactErrorURL),
        configuration: makeStubConfiguration,
        maxSuccessBytes: 4,
        maxErrorBytes: 3
    )
    #expect(!exactErrorResponse.isSuccess)
    #expect(exactErrorResponse.data == exactError)
    #expect(!exactErrorResponse.truncated)

    let overflowError = Data([10, 20, 30, 40, 50])
    let (overflowErrorURL, _) = StubRegistry.shared.register(plan: StubStreamPlan(
        statusCode: 500,
        headers: ["Transfer-Encoding": "chunked"],
        chunkSize: 2,
        fixedBody: overflowError
    ))
    defer { StubRegistry.shared.unregister(overflowErrorURL) }

    let truncatedResponse = try await AIRemoteResponseReader.readResponse(
        for: URLRequest(url: overflowErrorURL),
        configuration: makeStubConfiguration,
        maxSuccessBytes: 4,
        maxErrorBytes: 3
    )
    #expect(!truncatedResponse.isSuccess)
    #expect(truncatedResponse.data == Data([10, 20, 30]))
    #expect(truncatedResponse.truncated)
}

@Test func boundedSessionReusesSingleSessionAcrossRequestsAndAfterCapRejections() async throws {
    let okBody = Data("ok-body".utf8)
    let (okURL, _) = StubRegistry.shared.register(plan: StubStreamPlan(
        statusCode: 200,
        headers: ["Transfer-Encoding": "chunked"],
        chunkSize: 3,
        fixedBody: okBody
    ))
    defer { StubRegistry.shared.unregister(okURL) }

    let (oversizedURL, _) = StubRegistry.shared.register(plan: StubStreamPlan(
        statusCode: 200,
        headers: ["Transfer-Encoding": "chunked"],
        chunkSize: 4,
        fixedBody: Data(repeating: 0x41, count: 16)
    ))
    defer { StubRegistry.shared.unregister(oversizedURL) }

    let (errorURL, _) = StubRegistry.shared.register(plan: StubStreamPlan(
        statusCode: 500,
        headers: ["Transfer-Encoding": "chunked"],
        chunkSize: 3,
        fixedBody: Data("0123456789".utf8)
    ))
    defer { StubRegistry.shared.unregister(errorURL) }

    let session = AIRemoteTransport.makeBoundedSession(configuration: makeStubConfiguration())
    defer { session.invalidateAndCancel() }

    let first = try await session.readResponse(for: URLRequest(url: okURL), maxSuccessBytes: 10, maxErrorBytes: 4)
    #expect(first.isSuccess && first.data == okBody && !first.truncated)

    do {
        _ = try await session.readResponse(for: URLRequest(url: oversizedURL), maxSuccessBytes: 10, maxErrorBytes: 4)
        Issue.record("Expected AppFailure for oversized response on reusable bounded session")
    } catch let failure as AppFailure {
        #expect(failure.message == AIRemoteResponseReader.oversizedResponseMessage)
    }

    let truncatedErr = try await session.readResponse(for: URLRequest(url: errorURL), maxSuccessBytes: 10, maxErrorBytes: 4)
    #expect(!truncatedErr.isSuccess && truncatedErr.data == Data("0123".utf8) && truncatedErr.truncated)

    // Session must remain usable after per-task oversize/truncation cancellation.
    let afterErrors = try await session.readResponse(for: URLRequest(url: okURL), maxSuccessBytes: 10, maxErrorBytes: 4)
    #expect(afterErrors.isSuccess && afterErrors.data == okBody && !afterErrors.truncated)

    session.invalidateAndCancel()
    do {
        _ = try await session.readResponse(for: URLRequest(url: okURL), maxSuccessBytes: 10, maxErrorBytes: 4)
        Issue.record("Expected CancellationError after invalidateAndCancel")
    } catch is CancellationError {
        // Expected
    }
}
