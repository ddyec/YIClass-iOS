import Foundation
import FoundationModels
import Security
import Vision
import ImageIO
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

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor enum AIService {
    static var availability: String {
        switch SystemLanguageModel.default.availability {
        case .available:
            return "设备端模型已就绪，可在本机生成，无需 API Key。"
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return "当前设备或系统区域尚不满足 Foundation Models 使用条件，请检查支持机型及当前系统的开放状态。"
            case .appleIntelligenceNotEnabled:
                return "Apple Intelligence 尚未启用。请到系统“Apple Intelligence 与 Siri”开启，完成准备后返回重新检测。"
            case .modelNotReady:
                return "系统设备端模型尚未就绪，可能正在下载或初始化。请稍后重新检测。"
            @unknown default:
                return "系统暂未向此应用提供设备端模型，请完成系统模型准备后重新检测。"
            }
        @unknown default:
            return "无法确认设备端模型状态，请重新检测。"
        }
    }
    /// Exercise the same public on-device API without sending timetable data.
    static func testOnDevice() async throws -> String {
        guard case .available = SystemLanguageModel.default.availability else { throw AppFailure(availability) }
        let session = LanguageModelSession(instructions: "请使用简体中文，简短回答。")
        let response = try await session.respond(to: "请只回复：设备端连接成功")
        try Task.checkCancellation()
        let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw AppFailure("设备端模型未返回内容，请稍后再试。") }
        return "设备端调用成功 · " + String(text.prefix(100))
    }
    static func reply(mode: AssistantMode, messages: [ChatMessage], table: Timetable, profile: TimeProfile,
                      endpoint: String, model: String, agenda: DayAgendaDocument = DayAgendaDocument()) async throws -> AssistantReply {
        var context = try AssistantPrompt.context(table: table, profile: profile, focusText: messages.suffix(20).map(\.content).joined(separator: "\n"))
        context += "\n日程与待办执行前快照（现有 UUID，deadline 不等于工作时间）：\n" + String(decoding: try JSONCoding.encoder().encode(agenda), as: UTF8.self)
        switch mode {
        case .onDevice:
            guard case .available = SystemLanguageModel.default.availability else { throw AppFailure(availability) }
            let session = LanguageModelSession(instructions: AssistantPrompt.instructions)
            let conversation = messages.map { "\($0.role): \($0.content)" }.joined(separator: "\n")
            let response = try await session.respond(to: "对话：\n" + conversation + "\n以下为本次执行前的权威数据，优先于历史方案：\n" + context)
            try Task.checkCancellation()
            return try AssistantReply.parse(response.content, table: table, profile: profile)
        case .remote:
            let key = try APIKeyStore.read()
            var turns = [ChatMessage(role: "system", content: AssistantPrompt.instructions + "\n" + context)] + messages
            if let url = URL(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
               let filesURL = ChatFile.deepSeekFilesEndpoint(for: url) {
                let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
                for msgIndex in turns.indices where !turns[msgIndex].files.isEmpty {
                    for fileIndex in turns[msgIndex].files.indices where turns[msgIndex].files[fileIndex].fileID == nil {
                        try Task.checkCancellation()
                        guard !trimmedKey.isEmpty else { throw AppFailure("请先在设置中保存 API Key。") }
                        let uploadedID = try await uploadDeepSeekFile(turns[msgIndex].files[fileIndex], filesURL: filesURL, key: trimmedKey)
                        turns[msgIndex].files[fileIndex].fileID = uploadedID
                    }
                }
            }
            var queriedDates = Set<String>()
            var queriedCourses = Set<UUID>()
            var queriedTodos = false
            var queriedAgendaDates = Set<String>()
            var repaired = false
            let requireLookup = AssistantTools.needsLookup(messages.last(where: { $0.role == "user" })?.content ?? "")
            for round in 0..<6 {
                let turn = try await remoteTurn(messages: turns, endpoint: endpoint, model: model, key: key, tools: AssistantTools.definitions, requireTool: round == 0 && requireLookup)
                try Task.checkCancellation()
                if let calls = turn.tool_calls, !calls.isEmpty {
                    turns.append(turn)
                    for call in calls {
                        let content: String
                        do {
                            content = try AssistantTools.execute(call, table: table, profile: profile, agenda: agenda)
                            if call.function.name == "get_todos" { queriedTodos = true }
                            if call.function.name == "get_day_agenda",
                               let args = try? JSONDecoder().decode([String: [String]].self, from: Data(call.function.arguments.utf8)) {
                                queriedAgendaDates.formUnion(args["dates"] ?? [])
                            }
                            if call.function.name == "get_next_course_lessons",
                               let args = try? JSONDecoder().decode([String: [String]].self, from: Data(call.function.arguments.utf8)) {
                                queriedCourses.formUnion((args["courseIDs"] ?? []).compactMap(UUID.init(uuidString:)))
                            }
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
                    if !reply.todoChanges.isEmpty || !reply.agendaChanges.isEmpty {
                        guard queriedTodos else { throw AppFailure("修改待办前请调用 get_todos 查询真实 UUID。") }
                    }
                    let starts = reply.agendaChanges.filter { $0.action == .schedule }.compactMap(\.start) + reply.todos.compactMap(\.scheduledStart)
                    let agendaFormatter = DateFormatter()
                    agendaFormatter.locale = Locale(identifier: "en_US_POSIX")
                    agendaFormatter.calendar = Calendar(identifier: .gregorian)
                    agendaFormatter.dateFormat = "yyyy-MM-dd"
                    let dates = try Set(starts.map { agendaFormatter.string(from: try AgendaDates.parse($0)) })
                    guard dates.isSubset(of: queriedAgendaDates) else { throw AppFailure("安排待办前请调用 get_day_agenda 查询目标日。") }
                    _ = try AgendaOperations.applying(additions: reply.todos, todoChanges: reply.todoChanges, agendaChanges: reply.agendaChanges, to: agenda, table: table, profile: profile)
                    let referencedCourses = Set(reply.todos.compactMap(\.nextCourseID))
                    guard referencedCourses.isSubset(of: queriedCourses) else {
                        throw AppFailure("请先调用 get_next_course_lessons 查询待办所引用课程的下一次开课，再返回待办。")
                    }
                    let requiredDates = Set(reply.plans.flatMap { $0.dateMoves ?? [] }.flatMap { [$0.from, $0.to] })
                    guard requiredDates.isSubset(of: queriedDates) else { throw AppFailure("请先调用 get_schedule_dates 查询所有调课源日和目标日，再返回方案。") }
                    return reply
                } catch {
                    guard !repaired else { throw error }
                    repaired = true
                    turns.append(turn)
                    turns.append(ChatMessage(role: "user", content: "方案校验未通过，尚未保存任何修改：" + error.localizedDescription + " 请依据本次权威课表修正；待办引用下一次课程时先查 get_next_course_lessons 并使用 nextCourseID；整天调课使用 dateMoves，其他修改保留全部现有课程和 UUID。"))
                }
            }
            throw AppFailure("本次查询次数已达上限，未应用任何修改。请缩小日期范围后重试。")
        }
    }
    static func test(endpoint: String, model: String, key: String) async throws -> String {
        let result = try await remoteTurn(messages: [ChatMessage(role: "user", content: "请只回复 OK")],
                                      endpoint: endpoint, model: model, key: key, testing: true)
        guard !result.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AppFailure("接口返回空内容。") }
        return "连接成功 · \(model)"
    }
    private static func uploadDeepSeekFile(_ file: ChatFile, filesURL: URL, key: String) async throws -> String {
        let boundary = "YIClass-\(UUID().uuidString)"
        let purpose = ChatFile.deepSeekFilesPurpose(filename: file.filename, mimeType: file.mimeType)
        let safeFilename = file.filename
            .replacingOccurrences(of: "\"", with: "_")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
        var body = Data()
        func appendField(name: String, value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }
        // DeepSeek requires `purpose` to appear before `file` in the multipart form body.
        appendField(name: "purpose", value: purpose)
        appendField(name: "expires_after[anchor]", value: "created_at")
        appendField(name: "expires_after[seconds]", value: "3600")
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(safeFilename)\"\r\n".utf8))
        body.append(Data("Content-Type: \(file.mimeType)\r\n\r\n".utf8))
        body.append(file.data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = 180
        let session = URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: filesURL)
        request.httpMethod = "POST"
        request.timeoutInterval = 180
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.httpBody = body

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            struct ServiceError: Decodable { struct Detail: Decodable { var message: String? }; var error: Detail? }
            let detail = (try? JSONDecoder().decode(ServiceError.self, from: data))?.error?.message ?? "文件上传失败。"
            let safeDetail = String(detail.replacingOccurrences(of: key, with: "[已隐藏]").prefix(350))
            throw AppFailure("DeepSeek 文件上传失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)）：\(safeDetail)")
        }
        struct UploadedFile: Decodable { var id: String }
        guard let uploaded = try? JSONDecoder().decode(UploadedFile.self, from: data), !uploaded.id.isEmpty else {
            throw AppFailure("DeepSeek 文件上传未返回有效 file_id。")
        }
        return uploaded.id
    }
    private static func remoteTurn(messages: [ChatMessage], endpoint: String, model: String, key: String,
                               testing: Bool = false, tools: [AssistantToolDefinition]? = nil, requireTool: Bool = false) async throws -> ChatMessage {
            let endpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
            let model = model.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let components = URLComponents(string: endpoint), components.scheme == "https",
                  components.host != nil, components.user == nil, components.password == nil,
                  let url = components.url, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw AppFailure("请配置完整的 HTTPS Chat Completions 地址和模型名。")
            }
            guard !key.isEmpty else { throw AppFailure("请先在设置中保存 API Key。") }
            let inlineFileBytes = messages.flatMap(\.files).filter { $0.fileID == nil }.reduce(0, { $0 + $1.data.count })
            let attachmentBytes = messages.flatMap(\.images).reduce(0, { $0 + $1.data.count }) + inlineFileBytes
            guard attachmentBytes <= 30_000_000 else {
                throw AppFailure("本轮对话的附件合计过大，请开始新对话后重试。")
            }
            let officialDeepSeek = url.host?.lowercased() == "api.deepseek.com"
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForResource = 190
            let session = URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            for attempt in 0..<2 {
                try Task.checkCancellation()
                let budget = testing ? 64 : (attempt == 0 ? 16_384 : 32_768)
                let body = AIChatRequest(model: model, messages: messages, maxTokens: budget, endpoint: url, testing: testing, tools: tools, requireTool: requireTool)
                var request = URLRequest(url: url)
                request.httpMethod = "POST"; request.timeoutInterval = 180
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
                let encoder = JSONEncoder()
                encoder.userInfo[ChatMessage.flatFilePartKey] = officialDeepSeek
                request.httpBody = try encoder.encode(body)
                guard (request.httpBody?.count ?? 0) <= 45_000_000 else { throw AppFailure("附件与对话合计过大，请开始新对话或减少附件。") }
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                    struct ServiceError: Decodable { struct Detail: Decodable { var message: String? }; var error: Detail? }
                    let detail = (try? JSONDecoder().decode(ServiceError.self, from: data))?.error?.message ?? "请核对接口、额度及模型。"
                    let safeDetail = String(detail.replacingOccurrences(of: key, with: "[已隐藏]").prefix(350))
                    let imageHint = messages.contains { !$0.images.isEmpty } ? " 请确认所选模型支持图片；DeepSeek 官方可选 deepseek-flash。" : ""
                    let fileHint = messages.contains { !$0.files.isEmpty } ? " 请确认所选模型与接口支持直接上传文件，或关闭「PDF 优先直传原始文件」。" : ""
                    throw AppFailure("AI 请求失败（HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)）：\(safeDetail)" + imageHint + fileHint)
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

enum ImageTextRecognition {
    static func recognize(_ data: Data) async throws -> String {
        try await Task.detached(priority: .userInitiated) {
            guard data.count <= 20_000_000, let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 3000] as CFDictionary) else {
                throw AppFailure("无法读取图片，请选择 20 MB 以下的课表截图。")
            }
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = false
            try VNImageRequestHandler(cgImage: image).perform([request])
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
        }.value
    }
}
