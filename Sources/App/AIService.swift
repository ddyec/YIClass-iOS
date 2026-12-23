import Foundation
import FoundationModels
import Security
import Vision
import ImageIO
import CoreGraphics
import YIClassCore

enum AssistantMode: String, CaseIterable { case onDevice = "设备端 Apple Intelligence", remote = "自定义 AI 接口" }

enum APIKeyStore {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.ddyec.YIClass.ai",
         kSecAttrAccount as String: "api-key"]
    }
    static func read() throws -> String {
        var request = query
        request[kSecReturnData as String] = true; request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return "" }
        guard status == errSecSuccess, let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw AppFailure("无法读取钥匙串中的 API Key（\(status)）。")
        }
        return value
    }
    static func save(_ value: String) throws {
        if value.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw AppFailure("删除 API Key 失败。") }
            return
        }
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AppFailure("保存 API Key 失败（\(status)）。") }
    }
}

@MainActor enum AIService {
    static var availability: String {
        switch SystemLanguageModel.default.availability {
        case .available: return "设备端模型可用，课程与对话留在本机。"
        case .unavailable: return "设备端模型暂不可用。请检查机型、Apple Intelligence 开关、语言与模型下载状态，或配置自定义接口。"
        @unknown default: return "请检查设备端模型状态，或配置自定义接口。"
        }
    }
    static func reply(mode: AssistantMode, messages: [ChatMessage], table: Timetable, profile: TimeProfile,
                      endpoint: String, model: String) async throws -> AssistantReply {
        let context = try AssistantPrompt.context(table: table, profile: profile, focusText: messages.suffix(20).map(\.content).joined(separator: "\n"))
        switch mode {
        case .onDevice:
            guard case .available = SystemLanguageModel.default.availability else { throw AppFailure(availability) }
            let session = LanguageModelSession(instructions: AssistantPrompt.instructions)
            let conversation = messages.map { "\($0.role): \($0.content)" }.joined(separator: "\n")
            let response = try await session.respond(to: "对话：\n" + conversation + "\n以下为本次执行前的权威数据，优先于历史方案：\n" + context)
            try Task.checkCancellation()
            return try AssistantReply.parse(response.content, table: table, profile: profile)
        case .remote:
            let session = AIRemoteTransport.makeSession()
            defer { session.invalidateAndCancel() }
            var turns = [ChatMessage(role: "system", content: AssistantPrompt.instructions + "\n" + context)] + messages
            var queriedDates = Set<String>()
            var repaired = false
            let requireLookup = AssistantTools.needsLookup(messages.last(where: { $0.role == "user" })?.content ?? "")
            for round in 0..<6 {
                let turn = try await remoteTurn(messages: turns, endpoint: endpoint, model: model, key: APIKeyStore.read(), tools: AssistantTools.definitions, requireTool: round == 0 && requireLookup, session: session)
                try Task.checkCancellation()
                if let calls = turn.tool_calls, !calls.isEmpty {
                    turns.append(turn)
                    for call in calls {
                        let content: String
                        do {
                            content = try AssistantTools.execute(call, table: table, profile: profile)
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
                    guard requiredDates.isSubset(of: queriedDates) else { throw AppFailure("请先调用 get_schedule_dates 查询所有调课源日和目标日，再返回方案。") }
                    return reply
                } catch {
                    guard !repaired else { throw error }
                    repaired = true
                    turns.append(turn)
                    turns.append(ChatMessage(role: "user", content: "方案校验未通过，尚未保存任何修改：" + error.localizedDescription + " 请依据本次权威课表修正；整天调课使用 dateMoves，其他修改保留全部现有课程和 UUID。"))
                }
            }
            throw AppFailure("本次查询次数已达上限，未应用任何修改。请缩小日期范围后重试。")
        }
    }
    static func test(endpoint: String, model: String, key: String) async throws -> String {
        let session = AIRemoteTransport.makeSession()
        defer { session.invalidateAndCancel() }
        let result = try await remoteTurn(messages: [ChatMessage(role: "user", content: "请只回复 OK")],
                                      endpoint: endpoint, model: model, key: key, testing: true, session: session)
        guard !result.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AppFailure("接口返回空内容。") }
        return "连接成功 · \(model)"
    }
    private static func remoteTurn(messages: [ChatMessage], endpoint: String, model: String, key: String,
                               testing: Bool = false, tools: [AssistantToolDefinition]? = nil, requireTool: Bool = false,
                               session: URLSession) async throws -> ChatMessage {
        try await AIRemoteTransport.remoteTurn(
            messages: messages,
            endpoint: endpoint,
            model: model,
            key: key,
            testing: testing,
            tools: tools,
            requireTool: requireTool,
            session: session
        )
    }

}

enum ImageTextRecognition {
    static func recognize(_ data: Data) async throws -> String {
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            guard data.count <= 20_000_000, let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 3000] as CFDictionary) else {
                throw AppFailure("无法读取图片，请选择 20 MB 以下的课表截图。")
            }
            return try recognizeSynchronously(cgImage: image)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func recognize(cgImage: CGImage) async throws -> String {
        let task = Task.detached(priority: .userInitiated) {
            try recognizeSynchronously(cgImage: cgImage)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func recognizeSynchronously(cgImage: CGImage) throws -> String {
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: cgImage).perform([request])
        let text = request.results?.sorted { a, b in
            if abs(a.boundingBox.midY - b.boundingBox.midY) > 0.015 { return a.boundingBox.midY > b.boundingBox.midY }
            return a.boundingBox.minX < b.boundingBox.minX
        }.compactMap { observation -> String? in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            let box = observation.boundingBox
            return String(format: "[x=%.3f y=%.3f w=%.3f h=%.3f] %@", box.minX, 1 - box.maxY, box.width, box.height, text)
        }.joined(separator: "\n") ?? ""
        guard !text.isEmpty else { throw AppFailure("没有识别到文字，请选择更清晰的课表截图。") }
        return text
    }
}
