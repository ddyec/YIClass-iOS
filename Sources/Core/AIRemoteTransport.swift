import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    public override init() { super.init() }

    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public enum AIRemoteTransport {
    public static let requestTimeoutInterval: TimeInterval = 180
    public static let resourceTimeoutInterval: TimeInterval = 190

    public static func makeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = resourceTimeoutInterval
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        return config
    }

    public static func makeSession(
        configuration: URLSessionConfiguration = makeSessionConfiguration(),
        delegate: (any URLSessionDelegate)? = NoRedirectDelegate()
    ) -> URLSession {
        URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
    }

    public static func makeBoundedSession(
        configuration: URLSessionConfiguration = makeSessionConfiguration()
    ) -> AIRemoteBoundedSession {
        AIRemoteBoundedSession(configuration: configuration)
    }

    public static func remoteTurn(
        messages: [ChatMessage],
        endpoint: String,
        model: String,
        key: String,
        testing: Bool = false,
        tools: [AssistantToolDefinition]? = nil,
        requireTool: Bool = false,
        session: URLSession
    ) async throws -> ChatMessage {
        try await AssistantTurnRunner.remoteTurn(
            messages: messages,
            endpoint: endpoint,
            model: model,
            key: key,
            testing: testing,
            tools: tools,
            requireTool: requireTool
        ) { transportRequest in
            let request = makeURLRequest(from: transportRequest)
            let (data, response) = try await session.data(for: request)
            return AITransportResponse(statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0, data: data)
        }
    }

    public static func remoteTurn(
        messages: [ChatMessage],
        endpoint: String,
        model: String,
        key: String,
        testing: Bool = false,
        tools: [AssistantToolDefinition]? = nil,
        requireTool: Bool = false,
        boundedSession: AIRemoteBoundedSession
    ) async throws -> ChatMessage {
        try await AssistantTurnRunner.remoteTurn(
            messages: messages,
            endpoint: endpoint,
            model: model,
            key: key,
            testing: testing,
            tools: tools,
            requireTool: requireTool
        ) { transportRequest in
            let request = makeURLRequest(from: transportRequest)
            let httpResponse = try await boundedSession.readResponse(
                for: request,
                maxSuccessBytes: AIRemoteResponseReader.maxSuccessBytes,
                maxErrorBytes: AIRemoteResponseReader.maxErrorBytes
            )
            return AITransportResponse(statusCode: httpResponse.statusCode, data: httpResponse.data)
        }
    }

    private static func makeURLRequest(from transportRequest: AITransportRequest) -> URLRequest {
        var request = URLRequest(url: transportRequest.url)
        request.httpMethod = "POST"
        request.timeoutInterval = transportRequest.timeoutInterval
        for (header, value) in transportRequest.headers {
            request.setValue(value, forHTTPHeaderField: header)
        }
        request.httpBody = transportRequest.body
        return request
    }
}
