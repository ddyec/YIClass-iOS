import Dispatch
import Foundation
import Testing
@testable import YIClassCore

private func isCurrentThreadMain() -> Bool {
    Thread.isMainThread
}

/// Verifies the caller is off the main thread and that `@MainActor` is free to execute
/// concurrently without blocking a cooperative thread.
private func isOffMainActor() async -> Bool {
    guard !isCurrentThreadMain() else { return false }
    await MainActor.run {}
    return true
}

private final class TurnRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var keyReads = 0
    private var keyReadMainThreads: [Bool] = []
    private var transportMainThreads: [Bool] = []
    private var requestCount = 0
    private var requestMaxTokens: [Int] = []
    private var authorizationHeaders: [String] = []

    func recordKeyRead(isMainThread: Bool) {
        lock.lock()
        keyReads += 1
        keyReadMainThreads.append(isMainThread)
        lock.unlock()
    }

    func recordTransport(isMainThread: Bool, maxTokens: Int?, authorization: String?) -> Int {
        lock.lock()
        defer { lock.unlock() }
        requestCount += 1
        transportMainThreads.append(isMainThread)
        if let maxTokens { requestMaxTokens.append(maxTokens) }
        if let authorization { authorizationHeaders.append(authorization) }
        return requestCount
    }

    func snapshot() -> (
        keyReads: Int,
        keyReadMainThreads: [Bool],
        transportMainThreads: [Bool],
        requestCount: Int,
        requestMaxTokens: [Int],
        authorizationHeaders: [String]
    ) {
        lock.lock()
        defer { lock.unlock() }
        return (keyReads, keyReadMainThreads, transportMainThreads, requestCount, requestMaxTokens, authorizationHeaders)
    }
}

private func makeSampleTable() -> (Timetable, TimeProfile, Calendar, Date) {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let startDate = calendar.date(from: DateComponents(year: 2026, month: 9, day: 7))!
    let course = Course(
        name: "高等数学",
        location: "教A-101",
        teacher: "张老师",
        schedules: [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1, 2, 3, 4])]
    )
    let table = Timetable(name: "2026秋", startDate: startDate, totalWeeks: 18, courses: [course])
    return (table, .standard, calendar, startDate)
}

private func chatCompletionResponse(
    content: String? = nil,
    toolCalls: [ChatToolCall]? = nil,
    finishReason: String = "stop"
) throws -> Data {
    struct Payload: Encodable {
        struct Choice: Encodable {
            struct Message: Encodable {
                var role = "assistant"
                var content: String?
                var tool_calls: [ChatToolCall]?
            }
            var message: Message
            var finish_reason: String
        }
        var choices: [Choice]
    }
    return try JSONEncoder().encode(
        Payload(choices: [.init(message: .init(content: content, tool_calls: toolCalls), finish_reason: finishReason)])
    )
}

@Test @MainActor
func remoteReplyRunsOffMainThreadAndReadsKeyOnceAcrossMultiRoundLoop() async throws {
    #if canImport(Darwin)
    #expect(isCurrentThreadMain())
    #endif
    let (table, profile, calendar, now) = makeSampleTable()
    let recorder = TurnRecorder()
    let image = ChatImage(data: Data(repeating: 0xAB, count: 64 * 1024), mimeType: "image/jpeg")

    let finalReplyJSON = """
    {"message":"已完成调课查询。","applyDirectly":false,"questions":[],"plans":[{"title":"按日期调课","explanation":"将 2026-09-07 调整到 2026-09-08","dateMoves":[{"from":"2026-09-07","to":"2026-09-08","targetOriginal":"keep"}]}]}
    """

    let reply = try await AssistantTurnRunner.runRemoteReply(
        messages: [ChatMessage(role: "user", content: "请把 2026-09-07 的课调到 2026-09-08", images: [image])],
        table: table,
        profile: profile,
        endpoint: "https://api.example.com/v1/chat/completions",
        model: "test-model",
        now: now,
        calendar: calendar,
        readKey: {
            let offMain = await isOffMainActor()
            recorder.recordKeyRead(isMainThread: !offMain)
            return "sk-test-secret"
        },
        transport: { request in
            struct DecodedReq: Decodable { var max_tokens: Int; var messages: [ChatMessage] }
            let decoded = try JSONDecoder().decode(DecodedReq.self, from: request.body)
            let offMain = await isOffMainActor()
            let round = recorder.recordTransport(
                isMainThread: !offMain,
                maxTokens: decoded.max_tokens,
                authorization: request.headers["Authorization"]
            )
            switch round {
            case 1:
                // Round 1: model requests get_schedule_dates for source date
                let call = ChatToolCall(
                    id: "call_1",
                    type: "function",
                    function: .init(name: "get_schedule_dates", arguments: #"{"dates":["2026-09-07"]}"#)
                )
                return AITransportResponse(statusCode: 200, data: try chatCompletionResponse(toolCalls: [call]))
            case 2:
                // Round 2: model returns plan without querying target date -> triggers repair round
                #expect(decoded.messages.last?.role == "tool")
                return AITransportResponse(statusCode: 200, data: try chatCompletionResponse(content: finalReplyJSON))
            case 3:
                // Round 3: model queries target date after repair hint
                #expect(decoded.messages.last?.role == "user")
                let call = ChatToolCall(
                    id: "call_2",
                    type: "function",
                    function: .init(name: "get_schedule_dates", arguments: #"{"dates":["2026-09-08"]}"#)
                )
                return AITransportResponse(statusCode: 200, data: try chatCompletionResponse(toolCalls: [call]))
            default:
                // Round 4: model returns valid final reply
                #expect(decoded.messages.last?.role == "tool")
                return AITransportResponse(statusCode: 200, data: try chatCompletionResponse(content: finalReplyJSON))
            }
        }
    )

    #expect(reply.message == "已完成调课查询。")
    #expect(reply.plans.count == 1)

    let stats = recorder.snapshot()
    #expect(stats.keyReads == 1)
    #expect(stats.requestCount == 4)
    #expect(stats.keyReadMainThreads == [false])
    #expect(stats.transportMainThreads == [false, false, false, false])
    #expect(stats.authorizationHeaders == Array(repeating: "Bearer sk-test-secret", count: 4))
}

@Test @MainActor
func remoteReplyCancellationAbortsPromptly() async {
    let (table, profile, calendar, now) = makeSampleTable()
    let recorder = TurnRecorder()
    let (enteredStream, enteredContinuation) = AsyncStream<Void>.makeStream()

    let task = Task {
        try await AssistantTurnRunner.runRemoteReply(
            messages: [ChatMessage(role: "user", content: "你好")],
            table: table,
            profile: profile,
            endpoint: "https://api.example.com/v1/chat/completions",
            model: "test-model",
            now: now,
            calendar: calendar,
            readKey: {
                recorder.recordKeyRead(isMainThread: isCurrentThreadMain())
                return "sk-cancel-test"
            },
            transport: { request in
                _ = recorder.recordTransport(
                    isMainThread: isCurrentThreadMain(),
                    maxTokens: nil,
                    authorization: request.headers["Authorization"]
                )
                enteredContinuation.yield()
                enteredContinuation.finish()
                try await Task.sleep(for: .seconds(5))
                return AITransportResponse(statusCode: 200, data: try chatCompletionResponse(content: "你好"))
            }
        )
    }

    for await _ in enteredStream { break }
    let cancelStart = ContinuousClock.now
    task.cancel()

    do {
        _ = try await task.value
        Issue.record("Expected CancellationError")
    } catch is CancellationError {
        let cancelDuration = cancelStart.duration(to: .now)
        #expect(cancelDuration < .seconds(2))
        let stats = recorder.snapshot()
        #expect(stats.keyReads == 1)
        #expect(stats.requestCount == 1)
    } catch {
        Issue.record("Expected CancellationError, got \(error)")
    }
}

@Test
func remoteTurnPreservesLimitsRetryAndErrorRedaction() async throws {
    let recorder = TurnRecorder()
    let truncatedData = try chatCompletionResponse(content: "partial", finishReason: "length")
    let okData = try chatCompletionResponse(content: "OK", finishReason: "stop")

    // Truncation retry uses 16,384 then 32,768 tokens
    let retried = try await AssistantTurnRunner.remoteTurn(
        messages: [ChatMessage(role: "user", content: "hi")],
        endpoint: "https://api.example.com/v1/chat/completions",
        model: "test-model",
        key: "sk-secret-key",
        transport: { request in
            struct DecodedReq: Decodable { var max_tokens: Int }
            let decoded = try JSONDecoder().decode(DecodedReq.self, from: request.body)
            let attempt = recorder.recordTransport(
                isMainThread: isCurrentThreadMain(),
                maxTokens: decoded.max_tokens,
                authorization: request.headers["Authorization"]
            )
            return AITransportResponse(statusCode: 200, data: attempt == 1 ? truncatedData : okData)
        }
    )
    #expect(retried.content == "OK")
    #expect(recorder.snapshot().requestMaxTokens == [16_384, 32_768])

    // HTTP error redacts API key and appends image hint when images are attached
    let tinyImage = ChatImage(data: Data([1, 2, 3, 4]), mimeType: "image/png")
    do {
        _ = try await AssistantTurnRunner.remoteTurn(
            messages: [ChatMessage(role: "user", content: "看图", images: [tinyImage])],
            endpoint: "https://api.example.com/v1/chat/completions",
            model: "test-model",
            key: "sk-secret-key",
            transport: { _ in
                let errorJSON = #"{"error":{"message":"Invalid key sk-secret-key"}}"#
                return AITransportResponse(statusCode: 401, data: Data(errorJSON.utf8))
            }
        )
        Issue.record("Expected HTTP error")
    } catch let failure as AppFailure {
        #expect(!failure.message.contains("sk-secret-key"))
        #expect(failure.message.contains("[已隐藏]"))
        #expect(failure.message.contains("请确认所选模型支持图片"))
    }

    // 30 MB image limit
    let oversizedImage = ChatImage(data: Data(repeating: 0, count: 30_000_001), mimeType: "image/jpeg")
    do {
        _ = try await AssistantTurnRunner.remoteTurn(
            messages: [ChatMessage(role: "user", content: "大图", images: [oversizedImage])],
            endpoint: "https://api.example.com/v1/chat/completions",
            model: "test-model",
            key: "sk-secret-key",
            transport: { _ in AITransportResponse(statusCode: 200, data: okData) }
        )
        Issue.record("Expected 30 MB image limit error")
    } catch let failure as AppFailure {
        #expect(failure.message == "本轮对话的原图合计过大，请开始新对话后重试。")
    }

    // 4 MB response limit
    do {
        _ = try await AssistantTurnRunner.remoteTurn(
            messages: [ChatMessage(role: "user", content: "hi")],
            endpoint: "https://api.example.com/v1/chat/completions",
            model: "test-model",
            key: "sk-secret-key",
            transport: { _ in AITransportResponse(statusCode: 200, data: Data(repeating: 0x20, count: 4_000_001)) }
        )
        Issue.record("Expected 4 MB response limit error")
    } catch let failure as AppFailure {
        #expect(failure.message == "AI 返回内容过大。")
    }
}

@Test @MainActor
func sixRoundMultimodalTurnAvoidsMainThreadBlocking() async throws {
    #if canImport(Darwin)
    #expect(isCurrentThreadMain())
    #endif
    let (table, profile, calendar, now) = makeSampleTable()
    // 10 MB attached image payload across a 6-round remote turn
    let payloadImage = ChatImage(data: Data(repeating: 0x5A, count: 10 * 1024 * 1024), mimeType: "image/jpeg")
    let userMessages = [ChatMessage(role: "user", content: "请帮我查 2026-09-07 的课表", images: [payloadImage])]
    let url = URL(string: "https://api.example.com/v1/chat/completions")!

    // Baseline simulation: performing 6 rounds of JSON encoding + decoding + tool execution on @MainActor
    let baselineStart = ContinuousClock.now
    let baselineContext = try AssistantPrompt.context(table: table, profile: profile, now: now, calendar: calendar, focusText: "2026-09-07")
    let baselineTurns = [ChatMessage(role: "system", content: AssistantPrompt.instructions + "\n" + baselineContext)] + userMessages
    let toolCall = ChatToolCall(id: "call_bench", type: "function", function: .init(name: "get_schedule_dates", arguments: #"{"dates":["2026-09-07"]}"#))
    let toolRespData = try chatCompletionResponse(toolCalls: [toolCall])
    for round in 0..<6 {
        let req = AIChatRequest(model: "test-model", messages: baselineTurns, maxTokens: 16_384, endpoint: url, tools: AssistantTools.definitions, requireTool: round == 0)
        _ = try JSONEncoder().encode(req)
        _ = try AIChatResponse.turn(from: toolRespData)
        _ = try AssistantTools.execute(toolCall, table: table, profile: profile, calendar: calendar)
    }
    let baselineMainThreadDuration = baselineStart.duration(to: .now)
    #expect(baselineMainThreadDuration > .zero)

    // After fix: invoke nonisolated AssistantTurnRunner from @MainActor across 6 rounds
    let recorder = TurnRecorder()
    let finalJSON = #"{"message":"已查询完毕。","applyDirectly":false,"questions":[],"plans":[]}"#
    let finalRespData = try chatCompletionResponse(content: finalJSON)

    var mainActorTicks = 0
    let heartbeat = Task { @MainActor in
        while !Task.isCancelled {
            mainActorTicks += 1
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
    defer { heartbeat.cancel() }

    let reply = try await AssistantTurnRunner.runRemoteReply(
        messages: userMessages,
        table: table,
        profile: profile,
        endpoint: url.absoluteString,
        model: "test-model",
        now: now,
        calendar: calendar,
        readKey: {
            let offMain = await isOffMainActor()
            recorder.recordKeyRead(isMainThread: !offMain)
            return "sk-bench-key"
        },
        transport: { request in
            let offMain = await isOffMainActor()
            let round = recorder.recordTransport(
                isMainThread: !offMain,
                maxTokens: nil,
                authorization: request.headers["Authorization"]
            )
            if round < 6 {
                return AITransportResponse(statusCode: 200, data: toolRespData)
            }
            return AITransportResponse(statusCode: 200, data: finalRespData)
        }
    )

    heartbeat.cancel()
    #expect(reply.message == "已查询完毕。")
    #expect(mainActorTicks > 0)
    let stats = recorder.snapshot()
    #expect(stats.keyReads == 1)
    #expect(stats.requestCount == 6)
    #expect(stats.keyReadMainThreads == [false])
    #expect(stats.transportMainThreads == Array(repeating: false, count: 6))
}

@Test
func remoteReplyEnforcesSixRoundLimitAndSingleKeyRead() async throws {
    let (table, profile, calendar, now) = makeSampleTable()
    let recorder = TurnRecorder()
    let toolCall = ChatToolCall(id: "call_loop", type: "function", function: .init(name: "get_schedule_dates", arguments: #"{"dates":["2026-09-07"]}"#))
    let toolRespData = try chatCompletionResponse(toolCalls: [toolCall])

    do {
        _ = try await AssistantTurnRunner.runRemoteReply(
            messages: [ChatMessage(role: "user", content: "查一下 2026-09-07")],
            table: table,
            profile: profile,
            endpoint: "https://api.example.com/v1/chat/completions",
            model: "test-model",
            now: now,
            calendar: calendar,
            readKey: {
                recorder.recordKeyRead(isMainThread: isCurrentThreadMain())
                return "sk-limit-key"
            },
            transport: { request in
                _ = recorder.recordTransport(
                    isMainThread: isCurrentThreadMain(),
                    maxTokens: nil,
                    authorization: request.headers["Authorization"]
                )
                return AITransportResponse(statusCode: 200, data: toolRespData)
            }
        )
        Issue.record("Expected 6-round limit error")
    } catch let failure as AppFailure {
        #expect(failure.message == "本次查询次数已达上限，未应用任何修改。请缩小日期范围后重试。")
        let stats = recorder.snapshot()
        #expect(stats.keyReads == 1)
        #expect(stats.requestCount == 6)
    }
}
