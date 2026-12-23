import Foundation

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

    public static let sharedSession: URLSession = makeSession()

    public static func remoteTurn(
        messages: [ChatMessage],
        endpoint: String,
        model: String,
        key: String,
        testing: Bool = false,
        tools: [AssistantToolDefinition]? = nil,
        requireTool: Bool = false,
        session: URLSession = sharedSession
    ) async throws -> ChatMessage {
        let endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: endpoint), components.scheme == "https",
              components.host != nil, components.user == nil, components.password == nil,
              let url = components.url, !model.isEmpty else {
            throw AppFailure("请配置完整的 HTTPS Chat Completions 地址和模型名。")
        }
        guard !key.isEmpty else { throw AppFailure("请先在设置中保存 API Key。") }
        guard messages.flatMap(\.images).reduce(0, { $0 + $1.data.count }) <= 30_000_000 else {
            throw AppFailure("本轮对话的原图合计过大，请开始新对话后重试。")
        }
        for attempt in 0..<2 {
            try Task.checkCancellation()
            let budget = testing ? 64 : (attempt == 0 ? 16_384 : 32_768)
            let body = AIChatRequest(model: model, messages: messages, maxTokens: budget, endpoint: url, testing: testing, tools: tools, requireTool: requireTool)
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = requestTimeoutInterval
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.httpBody = try JSONEncoder().encode(body)
            guard (request.httpBody?.count ?? 0) <= 45_000_000 else { throw AppFailure("图片与对话合计过大，请开始新对话或减少图片。") }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                struct ServiceError: Decodable { struct Detail: Decodable { var message: String? }; var error: Detail? }
                let detail = (try? JSONDecoder().decode(ServiceError.self, from: data))?.error?.message ?? "请核对接口、额度及模型。"
                let safeDetail = String(detail.replacingOccurrences(of: key, with: "[已隐藏]").prefix(350))
                let imageHint = messages.contains { !$0.images.isEmpty } ? " 请确认所选模型支持图片；DeepSeek 官方可选 deepseek-flash。" : ""
                throw AppFailure("AI 请求失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)）：\(safeDetail)" + imageHint)
            }
            guard data.count <= 4_000_000 else { throw AppFailure("AI 返回内容过大。") }
            do { return try AIChatResponse.turn(from: data) }
            catch AITransportFailure.truncated {
                if attempt == 1 || testing { throw AppFailure("AI 回答仍达到输出上限，未应用任何更改。请减少本次修改范围后重试。") }
            }
        }
        throw AppFailure("AI 未完成回答，请重试。")
    }
}
