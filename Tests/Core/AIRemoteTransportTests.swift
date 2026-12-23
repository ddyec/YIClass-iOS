import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import YIClassCore

private struct CapturedRequest: Sendable {
    let url: URL?
    let method: String?
    let authorization: String?
    let contentType: String?
    let cookie: String?
    let timeoutInterval: TimeInterval
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

private enum StubAction: Sendable {
    case respond(statusCode: Int, headers: [String: String], body: Data)
    case hang(onStart: @Sendable () -> Void, onStop: @Sendable () -> Void)
}

private final class StubURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) -> StubAction

    private static let handlers = LockedBox<[String: Handler]>([:])
    private let stopLock = NSLock()
    private var stopCallback: (@Sendable () -> Void)?

    static func register(host: String, handler: @escaping Handler) {
        handlers.withLock { $0[host] = handler }
    }

    static func unregister(host: String) {
        handlers.withLock { _ = $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return handlers.withLock { $0[host] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let handler = Self.handlers.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        switch handler(request) {
        case let .respond(statusCode, headers, body):
            let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        case let .hang(onStart, onStop):
            stopLock.lock()
            stopCallback = onStop
            stopLock.unlock()
            onStart()
        }
    }

    override func stopLoading() {
        stopLock.lock()
        let callback = stopCallback
        stopCallback = nil
        stopLock.unlock()
        callback?()
    }
}

private func makeStubSession() -> URLSession {
    let config = AIRemoteTransport.makeSessionConfiguration()
    config.protocolClasses = [StubURLProtocol.self]
    return AIRemoteTransport.makeSession(configuration: config)
}

private func chatResponseData(content: String, finishReason: String = "stop") -> Data {
    let payload: [String: Any] = [
        "choices": [
            [
                "message": [
                    "role": "assistant",
                    "content": content
                ],
                "finish_reason": finishReason
            ]
        ]
    ]
    return try! JSONSerialization.data(withJSONObject: payload)
}

private func toolCallResponseData(id: String, name: String, arguments: String) -> Data {
    let payload: [String: Any] = [
        "choices": [
            [
                "message": [
                    "role": "assistant",
                    "content": NSNull(),
                    "tool_calls": [
                        [
                            "id": id,
                            "type": "function",
                            "function": [
                                "name": name,
                                "arguments": arguments
                            ]
                        ]
                    ]
                ],
                "finish_reason": "tool_calls"
            ]
        ]
    ]
    return try! JSONSerialization.data(withJSONObject: payload)
}

@Suite(.serialized)
struct AIRemoteTransportTests {
    @Test func sessionConfigurationIsEphemeralWithPrivacyAndTimeoutSettings() {
        let config = AIRemoteTransport.makeSessionConfiguration()
        #expect(config.timeoutIntervalForResource == 190)
        #expect(config.httpShouldSetCookies == false)
        #expect(config.httpCookieAcceptPolicy == .never)
        #expect(config.urlCache == nil)
        #expect(config.requestCachePolicy == URLSessionConfiguration.ephemeral.requestCachePolicy)

        let session = AIRemoteTransport.makeSession()
        defer { session.invalidateAndCancel() }
        let sessionConfig = session.configuration
        #expect(sessionConfig.timeoutIntervalForResource == 190)
        #expect(sessionConfig.httpShouldSetCookies == false)
        #expect(sessionConfig.httpCookieAcceptPolicy == .never)
        #expect(sessionConfig.urlCache == nil)
        #expect(session.delegate is NoRedirectDelegate)
    }

    @Test func consecutiveTurnsReuseSessionWithoutInvalidation() async throws {
        let host = "reuse-\(UUID().uuidString.lowercased()).example"
        let endpoint = "https://\(host)/v1/chat/completions"
        let captured = LockedBox<[CapturedRequest]>([])
        let callIndex = LockedBox(0)

        StubURLProtocol.register(host: host) { request in
            captured.withLock {
                $0.append(CapturedRequest(
                    url: request.url,
                    method: request.httpMethod,
                    authorization: request.value(forHTTPHeaderField: "Authorization"),
                    contentType: request.value(forHTTPHeaderField: "Content-Type"),
                    cookie: request.value(forHTTPHeaderField: "Cookie"),
                    timeoutInterval: request.timeoutInterval
                ))
            }
            let current = callIndex.withLock { count -> Int in
                let value = count
                count += 1
                return value
            }
            if current == 0 {
                return .respond(
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"],
                    body: toolCallResponseData(id: "call_1", name: "get_schedule_dates", arguments: #"{"dates":["2026-10-19"]}"#)
                )
            }
            return .respond(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                body: chatResponseData(content: "OK-\(current)")
            )
        }
        defer { StubURLProtocol.unregister(host: host) }

        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        let round0 = try await AIRemoteTransport.remoteTurn(
            messages: [ChatMessage(role: "user", content: "今天有什么课")],
            endpoint: endpoint,
            model: "test-model",
            key: "sk-key-1",
            tools: AssistantTools.definitions,
            requireTool: true,
            session: session
        )
        #expect(round0.tool_calls?.count == 1)

        let round1 = try await AIRemoteTransport.remoteTurn(
            messages: [
                ChatMessage(role: "user", content: "今天有什么课"),
                round0,
                ChatMessage(role: "tool", content: "[]", toolCallID: "call_1")
            ],
            endpoint: endpoint,
            model: "test-model",
            key: "sk-key-1",
            tools: AssistantTools.definitions,
            session: session
        )
        #expect(round1.content == "OK-1")

        let followUp = try await AIRemoteTransport.remoteTurn(
            messages: [ChatMessage(role: "user", content: "明天呢")],
            endpoint: endpoint,
            model: "test-model",
            key: "sk-key-1",
            session: session
        )
        #expect(followUp.content == "OK-2")

        let requests = captured.withLock { $0 }
        #expect(requests.count == 3)
        for req in requests {
            #expect(req.method == "POST")
            #expect(req.contentType == "application/json")
            #expect(req.authorization == "Bearer sk-key-1")
            #expect(req.timeoutInterval == 180)
        }
    }

    @Test func noRedirectDelegateBlocksHTTPRedirects() async throws {
        let delegate = NoRedirectDelegate()
        let session = AIRemoteTransport.makeSession(delegate: delegate)
        defer { session.invalidateAndCancel() }

        let originalURL = URL(string: "https://api.example.com/v1/chat/completions")!
        let redirectURL = URL(string: "https://evil.example.com/steal")!
        let task = session.dataTask(with: originalURL)
        let response = HTTPURLResponse(
            url: originalURL,
            statusCode: 302,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": redirectURL.absoluteString]
        )!
        var resolvedRequest: URLRequest? = URLRequest(url: redirectURL)
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: redirectURL)) { next in
            resolvedRequest = next
        }
        #expect(resolvedRequest == nil)

        // End-to-end check: a 302 response from remoteTurn surfaces as an HTTP 302 AppFailure.
        let host = "redirect-\(UUID().uuidString.lowercased()).example"
        StubURLProtocol.register(host: host) { _ in
            .respond(
                statusCode: 302,
                headers: ["Location": "https://evil.example.com/steal"],
                body: Data()
            )
        }
        defer { StubURLProtocol.unregister(host: host) }

        let stubSession = makeStubSession()
        defer { stubSession.invalidateAndCancel() }

        do {
            _ = try await AIRemoteTransport.remoteTurn(
                messages: [ChatMessage(role: "user", content: "hi")],
                endpoint: "https://\(host)/v1/chat/completions",
                model: "test-model",
                key: "sk-secret",
                session: stubSession
            )
            Issue.record("Expected HTTP 302 redirect response to throw AppFailure")
        } catch let failure as AppFailure {
            #expect(failure.localizedDescription.contains("HTTP 302"))
        }
    }

    @Test func cookiesAreNotPersistedOrSentAcrossTurns() async throws {
        let host = "cookies-\(UUID().uuidString.lowercased()).example"
        let endpoint = "https://\(host)/v1/chat/completions"
        let cookiesSeen = LockedBox<[String?]>([])

        StubURLProtocol.register(host: host) { request in
            cookiesSeen.withLock { $0.append(request.value(forHTTPHeaderField: "Cookie")) }
            return .respond(
                statusCode: 200,
                headers: [
                    "Content-Type": "application/json",
                    "Set-Cookie": "session_token=secret123; Path=/; Secure; HttpOnly"
                ],
                body: chatResponseData(content: "OK")
            )
        }
        defer { StubURLProtocol.unregister(host: host) }

        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        _ = try await AIRemoteTransport.remoteTurn(
            messages: [ChatMessage(role: "user", content: "first")],
            endpoint: endpoint,
            model: "test-model",
            key: "sk-key",
            session: session
        )
        _ = try await AIRemoteTransport.remoteTurn(
            messages: [ChatMessage(role: "user", content: "second")],
            endpoint: endpoint,
            model: "test-model",
            key: "sk-key",
            session: session
        )

        let recorded = cookiesSeen.withLock { $0 }
        #expect(recorded.count == 2)
        #expect(recorded[0] == nil)
        #expect(recorded[1] == nil)
        #expect((session.configuration.httpCookieStorage?.cookies ?? []).isEmpty)
    }

    @Test func updatedAPIKeyAndEndpointTakeEffectImmediatelyOnReusedSession() async throws {
        let hostA = "key-a-\(UUID().uuidString.lowercased()).example"
        let hostB = "key-b-\(UUID().uuidString.lowercased()).example"
        let captured = LockedBox<[CapturedRequest]>([])

        let handler: StubURLProtocol.Handler = { request in
            captured.withLock {
                $0.append(CapturedRequest(
                    url: request.url,
                    method: request.httpMethod,
                    authorization: request.value(forHTTPHeaderField: "Authorization"),
                    contentType: request.value(forHTTPHeaderField: "Content-Type"),
                    cookie: request.value(forHTTPHeaderField: "Cookie"),
                    timeoutInterval: request.timeoutInterval
                ))
            }
            return .respond(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                body: chatResponseData(content: "OK")
            )
        }
        StubURLProtocol.register(host: hostA, handler: handler)
        StubURLProtocol.register(host: hostB, handler: handler)
        defer {
            StubURLProtocol.unregister(host: hostA)
            StubURLProtocol.unregister(host: hostB)
        }

        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        _ = try await AIRemoteTransport.remoteTurn(
            messages: [ChatMessage(role: "user", content: "1")],
            endpoint: "https://\(hostA)/v1/chat/completions",
            model: "model-a",
            key: "sk-first-key",
            session: session
        )
        _ = try await AIRemoteTransport.remoteTurn(
            messages: [ChatMessage(role: "user", content: "2")],
            endpoint: "https://\(hostA)/v1/chat/completions",
            model: "model-a",
            key: "sk-second-key",
            session: session
        )
        _ = try await AIRemoteTransport.remoteTurn(
            messages: [ChatMessage(role: "user", content: "3")],
            endpoint: "https://\(hostB)/v1/chat/completions",
            model: "model-b",
            key: "sk-third-key",
            session: session
        )

        let requests = captured.withLock { $0 }
        #expect(requests.count == 3)
        #expect(requests[0].url?.host == hostA)
        #expect(requests[0].authorization == "Bearer sk-first-key")
        #expect(requests[1].url?.host == hostA)
        #expect(requests[1].authorization == "Bearer sk-second-key")
        #expect(requests[2].url?.host == hostB)
        #expect(requests[2].authorization == "Bearer sk-third-key")
    }

    @Test func cancellingOneTaskDoesNotInvalidateReusedSession() async throws {
        let host = "cancel-\(UUID().uuidString.lowercased()).example"
        let slowEndpoint = "https://\(host)/v1/slow"
        let fastEndpoint = "https://\(host)/v1/fast"

        let started = AsyncStream<Void>.makeStream()
        let stopped = LockedBox(false)
        defer { started.continuation.finish() }

        StubURLProtocol.register(host: host) { request in
            if request.url?.path == "/v1/slow" {
                return .hang(
                    onStart: { started.continuation.yield() },
                    onStop: { stopped.withLock { $0 = true } }
                )
            }
            return .respond(
                statusCode: 200,
                headers: ["Content-Type": "application/json"],
                body: chatResponseData(content: "RECOVERED")
            )
        }
        defer { StubURLProtocol.unregister(host: host) }

        let session = makeStubSession()
        defer { session.invalidateAndCancel() }

        let cancelledTask = Task {
            try await AIRemoteTransport.remoteTurn(
                messages: [ChatMessage(role: "user", content: "hang")],
                endpoint: slowEndpoint,
                model: "test-model",
                key: "sk-key",
                session: session
            )
        }

        for await _ in started.stream { break }
        cancelledTask.cancel()

        do {
            _ = try await cancelledTask.value
            Issue.record("Expected cancelled request to throw")
        } catch is CancellationError {
            // Expected when cooperative cancellation triggers.
        } catch let urlError as URLError where urlError.code == .cancelled {
            // Expected when URLSession cancels the underlying data task.
        }

        let deadline = ContinuousClock.now + .seconds(2)
        while !stopped.withLock({ $0 }), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(stopped.withLock { $0 } == true)

        // The same reused URLSession remains valid for subsequent rounds until explicitly invalidated.
        let recovered = try await AIRemoteTransport.remoteTurn(
            messages: [ChatMessage(role: "user", content: "next")],
            endpoint: fastEndpoint,
            model: "test-model",
            key: "sk-key",
            session: session
        )
        #expect(recovered.content == "RECOVERED")
    }
}
