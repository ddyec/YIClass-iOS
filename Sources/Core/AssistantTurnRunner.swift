import Foundation

public struct AITransportRequest: Sendable {
    public var url: URL
    public var headers: [String: String]
    public var body: Data
    public var timeoutInterval: TimeInterval

    public init(url: URL, headers: [String: String], body: Data, timeoutInterval: TimeInterval) {
        self.url = url
        self.headers = headers
        self.body = body
        self.timeoutInterval = timeoutInterval
    }
}

public struct AITransportResponse: Sendable {
    public var statusCode: Int
    public var data: Data

    public init(statusCode: Int, data: Data) {
        self.statusCode = statusCode
        self.data = data
    }
}

public enum AssistantTurnRunner {
    public static func runRemoteReply(
        messages: [ChatMessage],
        table: Timetable,
        profile: TimeProfile,
        endpoint: String,
        model: String,
        now: Date = Date(),
        calendar: Calendar = .current,
        readKey: @Sendable () async throws -> String,
        transport: @escaping @Sendable (AITransportRequest) async throws -> AITransportResponse
    ) async throws -> AssistantReply {
        try await runRemoteReply(
            messages: messages,
            table: table,
            profile: profile,
            endpoint: endpoint,
            model: model,
            now: now,
            calendar: calendar,
            readKey: readKey,
            sendTurn: { turns, key, tools, requireTool in
                try await remoteTurn(
                    messages: turns,
                    endpoint: endpoint,
                    model: model,
                    key: key,
                    tools: tools,
                    requireTool: requireTool,
                    transport: transport
                )
            }
        )
    }

    public static func runRemoteReply(
        messages: [ChatMessage],
        table: Timetable,
        profile: TimeProfile,
        endpoint: String,
        model: String,
        now: Date = Date(),
        calendar: Calendar = .current,
        readKey: @Sendable () async throws -> String,
        sendTurn: @Sendable ([ChatMessage], String, [AssistantToolDefinition], Bool) async throws -> ChatMessage
    ) async throws -> AssistantReply {
        try Task.checkCancellation()
        let context = try AssistantPrompt.context(
            table: table,
            profile: profile,
            now: now,
            calendar: calendar,
            focusText: messages.suffix(20).map(\.content).joined(separator: "\n")
        )
        var turns = [ChatMessage(role: "system", content: AssistantPrompt.instructions + "\n" + context)] + messages
        var queriedDates = Set<String>()
        var repaired = false
        let requireLookup = AssistantTools.needsLookup(messages.last(where: { $0.role == "user" })?.content ?? "")
        let key = try await readKey()
        for round in 0..<6 {
            try Task.checkCancellation()
            let turn = try await sendTurn(turns, key, AssistantTools.definitions, round == 0 && requireLookup)
            try Task.checkCancellation()
            if let calls = turn.tool_calls, !calls.isEmpty {
                turns.append(turn)
                for call in calls {
                    try Task.checkCancellation()
                    let content: String
                    do {
                        content = try AssistantTools.execute(call, table: table, profile: profile, calendar: calendar)
                        if call.function.name == "get_schedule_dates",
                           let args = try? JSONDecoder().decode([String: [String]].self, from: Data(call.function.arguments.utf8)) {
                            queriedDates.formUnion(args["dates"] ?? [])
                        }
                    } catch {
                        let data = try JSONEncoder().encode(["error": error.localizedDescription, "applied": "false"])
                        content = String(decoding: data, as: UTF8.self)
                    }
                    turns.append(ChatMessage(role: "tool", content: content, toolCallID: call.id))
                }
                continue
            }
            do {
                let reply = try AssistantReply.parse(turn.content, table: table, profile: profile)
                let requiredDates = Set(reply.plans.flatMap { $0.dateMoves ?? [] }.flatMap { [$0.from, $0.to] })
                guard requiredDates.isSubset(of: queriedDates) else {
                    throw AppFailure("请先调用 get_schedule_dates 查询所有调课源日和目标日，再返回方案。")
                }
                return reply
            } catch {
                guard !repaired else { throw error }
                repaired = true
                turns.append(turn)
                turns.append(ChatMessage(
                    role: "user",
                    content: "方案校验未通过，尚未保存任何修改：" + error.localizedDescription + " 请依据本次权威课表修正；整天调课使用 dateMoves，其他修改保留全部现有课程和 UUID。"
                ))
            }
        }
        throw AppFailure("本次查询次数已达上限，未应用任何修改。请缩小日期范围后重试。")
    }

    public static func remoteTurn(
        messages: [ChatMessage],
        endpoint: String,
        model: String,
        key: String,
        testing: Bool = false,
        tools: [AssistantToolDefinition]? = nil,
        requireTool: Bool = false,
        transport: @Sendable (AITransportRequest) async throws -> AITransportResponse
    ) async throws -> ChatMessage {
        let endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: endpoint), components.scheme == "https",
              components.host != nil, components.user == nil, components.password == nil,
              let url = components.url, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppFailure("请配置完整的 HTTPS Chat Completions 地址和模型名。")
        }
        guard !key.isEmpty else { throw AppFailure("请先在设置中保存 API Key。") }
        let imageBytes = messages.flatMap(\.images).reduce(0) { $0 + $1.data.count }
        let fileBytes = messages.flatMap(\.files).reduce(0) { $0 + $1.data.count }
        guard imageBytes + fileBytes <= 30_000_000 else {
            throw AppFailure(fileBytes > 0 ? "本轮对话的附件合计过大，请开始新对话后重试。" : "本轮对话的原图合计过大，请开始新对话后重试。")
        }
        for attempt in 0..<2 {
            try Task.checkCancellation()
            let budget = testing ? 64 : (attempt == 0 ? 16_384 : 32_768)
            let body = AIChatRequest(
                model: model,
                messages: messages,
                maxTokens: budget,
                endpoint: url,
                testing: testing,
                tools: tools,
                requireTool: requireTool
            )
            let encodedBody = try JSONEncoder().encode(body)
            guard encodedBody.count <= 45_000_000 else {
                throw AppFailure("图片与对话合计过大，请开始新对话或减少图片。")
            }
            let request = AITransportRequest(
                url: url,
                headers: [
                    "Content-Type": "application/json",
                    "Authorization": "Bearer \(key)"
                ],
                body: encodedBody,
                timeoutInterval: 180
            )
            let response = try await transport(request)
            guard (200...299).contains(response.statusCode) else {
                throw AIRemoteResponseReader.formatServiceError(
                    statusCode: response.statusCode,
                    data: response.data,
                    apiKey: key,
                    hasImages: messages.contains { !$0.images.isEmpty },
                    hasFiles: messages.contains { !$0.files.isEmpty }
                )
            }
            guard response.data.count <= AIRemoteResponseReader.maxSuccessBytes else {
                throw AppFailure(AIRemoteResponseReader.oversizedResponseMessage)
            }
            do { return try AIChatResponse.turn(from: response.data) }
            catch AITransportFailure.truncated {
                if attempt == 1 || testing {
                    throw AppFailure("AI 回答仍达到输出上限，未应用任何更改。请减少本次修改范围后重试。")
                }
            }
        }
        throw AppFailure("AI 未完成回答，请重试。")
    }
}
