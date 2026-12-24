import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import YIClassCore

struct AssistantView: View {
    var importMode = false
    @Environment(\.dismiss) private var dismiss
    @State private var importTable: Timetable?
    @State private var sourceText = ""
    @State private var sourceImages: [ChatImage] = []
    @State private var sourceFiles: [ChatFile] = []
    @State private var sourceFallbackImages: [ChatImage] = []
    @State private var sourceDirectPreview: ImportPreview?
    @State private var pendingImages: [ChatImage] = []
    @State private var pendingFiles: [ChatFile] = []
    @State private var pendingFallbackImages: [ChatImage] = []
    @State private var sourceChangesCurrent = true
    @State private var planningImport = false
    @State private var pendingSubmission: AssistantSubmission?
    @State private var retrySubmission: AssistantSubmission?
    @State private var historyShowing = false
    @State private var conversationID = UUID()
    @State private var lastSavedSnapshot: ConversationSnapshotKey?
    @State private var inFlightSnapshot: ConversationSnapshotKey?
    @State private var sourceGrid: PDFGridDocument?
    @State private var directImport: ImportPreview?
    @State private var pendingImport: ImportPreview?
    @State private var sourceIssue: String?
    @State private var sourceReview = false
    @State private var reading = false
    @State private var localError: String?
    @Environment(AppStore.self) private var store
    @AppStorage("ai.mode") private var modeName = AssistantMode.onDevice.rawValue
    @AppStorage("ai.endpoint") private var endpoint = "https://api.openai.com/v1/chat/completions"
    @AppStorage("ai.model") private var model = ""
    @AppStorage("ai.fallbackToAI") private var fallbackToAI = true
    @AppStorage("ai.preferRawFile") private var preferRawFile = false
    @State private var composerSync: ComposerDraftSync?
    @State private var messages: [ChatMessage] = []
    @State private var modelHistory: [ChatMessage] = []
    @State private var pendingReply: PendingAssistantReply?
    @State private var selections: [String: String] = [:]
    @State private var busy = false
    @State private var requestTask: Task<Void, Never>?
    @State private var requestID = UUID()
    @State private var selectedPlan: PlanSelection?
    @State private var photo: PhotosPickerItem?
    @State private var importing = false
    @FocusState private var sourceFocused: Bool
    @State private var importStatus = ""
    @State private var importFilename = ""
    @State private var activeImportFile: ImportedDocument?
    @State private var importTask: Task<Void, Never>?
    @State private var importTimeout: Task<Void, Never>?
    @State private var importID = UUID()
    @State private var parsingDirectPreview = false
    @State private var directPreviewTask: Task<Void, Never>?
    private var mode: AssistantMode { AssistantMode(rawValue: modeName) ?? .onDevice }
    private var canDirectFallbackToAI: Bool { fallbackToAI && mode == .remote }

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        intro
                        ForEach(messages) { message in
                            VStack(alignment: .leading, spacing: 8) {
                                if let image = message.images.first {
                                    AttachmentThumbnailView(image: image, maxHeight: 160)
                                    if message.images.count > 1 {
                                        Text("共 \(message.images.count) 页图像").font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                if !message.files.isEmpty {
                                    ForEach(Array(message.files.enumerated()), id: \.offset) { _, file in
                                        Label(file.filename, systemImage: "doc.fill")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Text(message.content).font(.subheadline).textSelection(.enabled)
                            }
                                .padding(14).frame(maxWidth: .infinity, alignment: message.role == "user" ? .trailing : .leading)
                                .background(message.role == "user" ? Color.indigo.opacity(0.1) : Color(.secondarySystemGroupedBackground),
                                            in: RoundedRectangle(cornerRadius: 18))
                        }
                        if let pendingReply {
                            questionChoices(pendingReply)
                            ForEach(pendingReply.previews) { preview in
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(preview.plan.title).font(.headline)
                                    Text(preview.plan.explanation).font(.subheadline).foregroundStyle(.secondary)
                                    Text("\(preview.uniqueCourseCount) 门课程 · \(preview.conflictCount) 组冲突")
                                        .font(.caption).foregroundStyle(.secondary)
                                    Button("查看变更并选择") {
                                        selectedPlan = PlanSelection(preview: preview, snapshot: pendingReply.snapshot)
                                    }.buttonStyle(.glassProminent)
                                }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22))
                            }
                        }

                        if busy { HStack { ProgressView(); Text("正在整理…").foregroundStyle(.secondary); Spacer(); Button("取消") { cancel() } } }
                        Color.clear.frame(height: 1).id("end")
                    }.padding(18)
                        .background { TabBarScrollConnection() }
                }
                .scrollBounceBehavior(.always, axes: .vertical)
                .scrollDismissesKeyboard(.interactively)
                .background { AppBackdrop() }
                .safeAreaInset(edge: .top) {
                    if reading {
                        HStack(spacing: 12) {
                            ProgressView()
                            VStack(alignment: .leading, spacing: 3) {
                                Text(importStatus).font(.subheadline)
                                if !importFilename.isEmpty { Text(importFilename).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                            }
                            Spacer()
                            Button("取消") { cancelImport() }
                        }.padding(12).background(.regularMaterial)
                    }
                }
                .onChange(of: messages.count) { _, _ in reader.scrollTo("end", anchor: .bottom) }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    AssistantComposerView(
                        busy: busy,
                        reading: reading,
                        pendingImages: pendingImages,
                        pendingFiles: pendingFiles,
                        photo: $photo,
                        draftSync: composerSync,
                        onSend: {
                            send(
                                $0,
                                images: pendingImages,
                                files: pendingFiles,
                                fallbackImages: pendingFallbackImages,
                                fromUntrustedAttachment: !pendingImages.isEmpty || !pendingFiles.isEmpty
                            )
                        },
                        onImportFile: { importing = true },
                        onRemovePendingAttachments: { pendingImages = []; pendingFiles = []; pendingFallbackImages = [] }
                    )
                }
                .navigationTitle("课表助手")
                .toolbar {
                    if importMode { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("历史记录", systemImage: "clock.arrow.circlepath") { persistConversation(); syncComposer(dismissKeyboard: true); historyShowing = true }
                            .disabled(busy || reading)
                    }
                }
            }
            .sheet(item: $selectedPlan) { PlanReviewView(preview: $0.preview, snapshot: $0.snapshot, importing: planningImport) {
                let imported = planningImport
                pendingReply = nil; selectedPlan = nil
                messages.append(ChatMessage(role: "assistant", content: imported ? "课表已导入，可在课表页切换查看。" : "方案已应用。"))
                persistConversation()
            } }
            .sheet(isPresented: $historyShowing) {
                AssistantHistoryView(onOpen: openConversation, onNew: { reset(); historyShowing = false }, onRestored: { reset(); historyShowing = false })
            }
            .sheet(isPresented: $sourceReview, onDismiss: {
                directPreviewTask?.cancel(); directPreviewTask = nil; parsingDirectPreview = false
                if let pendingImport { directImport = pendingImport; self.pendingImport = nil }
                if let submission = pendingSubmission {
                    pendingSubmission = nil
                    send(
                        submission.text,
                        images: submission.images,
                        files: submission.files,
                        fallbackImages: submission.fallbackImages,
                        importing: submission.importing,
                        display: submission.display,
                        fromUntrustedAttachment: submission.fromUntrustedAttachment
                    )
                }
            }) { sourceReviewView }
            .sheet(isPresented: Binding(get: { directImport != nil }, set: { if !$0 { directImport = nil } })) {
                if let directImport { ImportReviewView(preview: directImport) }
            }
            .alert("识别未完成", isPresented: Binding(get: { localError != nil }, set: { if !$0 { localError = nil } })) {
                if let submission = retrySubmission {
                    Button("重试") {
                        localError = nil
                        send(
                            submission.text,
                            images: submission.images,
                            files: submission.files,
                            fallbackImages: submission.fallbackImages,
                            importing: submission.importing,
                            display: submission.display,
                            fromUntrustedAttachment: submission.fromUntrustedAttachment
                        )
                    }
                }
                Button("关闭", role: .cancel) { localError = nil }
            } message: { Text(localError ?? "") }
            .task {
                if messages.isEmpty { planningImport = importMode; sourceChangesCurrent = !importMode }
                if let url = URL(string: endpoint) { model = AIChatRequest.resolvedModel(model, endpoint: url) }
                #if DEBUG
                if importMode, let encoded = ProcessInfo.processInfo.environment["YICLASS_UI_PDF"], let bytes = Data(base64Encoded: encoded) {
                    do { let payload = try await ImportSource.read(bytes, type: .pdf); review(payload) }
                    catch { localError = error.localizedDescription }
                } else if importMode, let text = ProcessInfo.processInfo.environment["YICLASS_UI_IMPORT_TEXT"] {
                    review(ImportPayload(text: text))
                }
                #endif
            }
            .onChange(of: store.table.id) { _, _ in reset() }
            .onChange(of: store.table) { _, _ in invalidatePlans() }
            .onChange(of: store.profile) { _, _ in invalidatePlans() }
            .onChange(of: modeName) { _, _ in reset() }
            .onChange(of: photo) { _, value in
                guard let value else { return }
                cancelImport()
                let token = UUID(); importID = token
                syncComposer(dismissKeyboard: true)
                importFilename = "课表截图"
                importStatus = "正在识别图片…"
                reading = true
                let allowFallback = canDirectFallbackToAI
                let rawFile = preferRawFile
                let template = store.table
                let profile = store.profile
                importTask = Task {
                    var loadedData: Data?
                    do {
                        guard let data = try await value.loadTransferable(type: Data.self) else { throw AppFailure("图片读取失败。") }
                        loadedData = data
                        let payload = try await ImportSource.read(
                            data,
                            type: .image,
                            filename: "课表截图.jpg",
                            template: template,
                            profile: profile,
                            allowDirectAIFallback: allowFallback,
                            preferRawFile: rawFile
                        )
                        try Task.checkCancellation()
                        guard token == importID else { return }
                        photo = nil; reading = false; importTask = nil
                        if payload.autoDeliverToAI && allowFallback {
                            deliverDirectlyToAI(payload, filename: "课表截图")
                        } else {
                            review(payload)
                        }
                        return
                    } catch is CancellationError { }
                    catch {
                        if token == importID {
                            if allowFallback, let data = loadedData {
                                photo = nil; reading = false; importTask = nil
                                let fallback = ImportSource.rawFallbackPayload(data: data, type: .image, filename: "课表截图.jpg", preferRawFile: rawFile)
                                deliverDirectlyToAI(fallback, filename: "课表截图")
                                return
                            }
                            localError = error.localizedDescription
                        }
                    }
                    if token == importID { photo = nil; reading = false; importTask = nil }
                }
            }
            .background {
                DocumentImportPicker(
                    isPresented: $importing,
                    contentTypes: [.pdf, .image, .spreadsheet, .commaSeparatedText, .tabSeparatedText, .text, .json, .html, .xml, .data, .item]
                ) { url in
                    if let url { importChosenFile(url) }
                }.frame(width: 0, height: 0)
            }
        }
    }
    private func cancelImport() {
        importID = UUID()
        importTask?.cancel(); importTask = nil
        importTimeout?.cancel(); importTimeout = nil
        directPreviewTask?.cancel(); directPreviewTask = nil
        activeImportFile = nil
        parsingDirectPreview = false
        reading = false
    }
    private func importChosenFile(_ url: URL) {
        cancelImport()
        syncComposer(dismissKeyboard: true)
        let filename = url.lastPathComponent
        importFilename = filename
        importStatus = "正在读取文件…"
        reading = true
        let token = UUID(); importID = token
        let allowFallback = canDirectFallbackToAI
        let rawFile = preferRawFile
        let template = store.table
        let profile = store.profile
        importTimeout = Task {
            do { try await Task.sleep(for: allowFallback ? .seconds(15) : .seconds(90)) } catch { return }
            guard token == importID else { return }
            let loadedFile = activeImportFile
            cancelImport()
            if allowFallback, let loadedFile {
                let fallback = await Task.detached(priority: .userInitiated) {
                    ImportSource.rawFallbackPayload(
                        data: loadedFile.data,
                        type: loadedFile.type,
                        filename: filename,
                        preferRawFile: rawFile
                    )
                }.value
                deliverDirectlyToAI(fallback, filename: filename)
            } else {
                localError = "读取或解析超时。请将文件下载到‘我的 iPhone’后重试，或改用课表表格/截图。"
            }
        }
        importTask = Task {
            do {
                let file = try await DocumentFileReader.read(url, maximumBytes: 20_000_000)
                try Task.checkCancellation()
                guard token == importID else { return }
                activeImportFile = file
                if file.type?.conforms(to: .pdf) == true {
                    importStatus = "正在解析 PDF…"
                } else if file.type?.conforms(to: .spreadsheet) == true
                    || file.type?.conforms(to: .commaSeparatedText) == true
                    || ["xlsx", "xls", "csv", "tsv"].contains((filename as NSString).pathExtension.lowercased()) {
                    importStatus = "正在读取表格…"
                } else {
                    importStatus = "正在识别课表…"
                }
                let worker = Task.detached(priority: .userInitiated) {
                    try await ImportSource.read(
                        file.data,
                        type: file.type,
                        filename: filename,
                        template: template,
                        profile: profile,
                        allowDirectAIFallback: allowFallback,
                        preferRawFile: rawFile
                    )
                }
                let payload = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                guard token == importID else { return }
                reading = false; importTask = nil; activeImportFile = nil
                importTimeout?.cancel(); importTimeout = nil
                if let direct = payload.directPreview, payload.grid == nil {
                    directImport = direct
                } else if payload.autoDeliverToAI && allowFallback {
                    deliverDirectlyToAI(payload, filename: filename)
                } else {
                    review(payload)
                }
                return
            } catch is CancellationError { }
            catch {
                if token == importID {
                    if allowFallback, let loadedFile = activeImportFile {
                        reading = false; importTask = nil; activeImportFile = nil
                        importTimeout?.cancel(); importTimeout = nil
                        let fallback = await Task.detached(priority: .userInitiated) {
                            ImportSource.rawFallbackPayload(
                                data: loadedFile.data,
                                type: loadedFile.type,
                                filename: filename,
                                preferRawFile: rawFile
                            )
                        }.value
                        deliverDirectlyToAI(fallback, filename: filename)
                        return
                    }
                    localError = error.localizedDescription
                }
            }
            if token == importID {
                reading = false; importTask = nil; activeImportFile = nil
                importTimeout?.cancel(); importTimeout = nil
            }
        }
    }
    private func looksLikeFullTimetable(filename: String) -> Bool {
        let lower = filename.lowercased()
        let ext = (filename as NSString).pathExtension.lowercased()
        if ["xlsx", "xls", "csv", "tsv", "numbers"].contains(ext) { return true }
        return lower.contains("课表") || lower.contains("课程表") || lower.contains("timetable") || lower.contains("schedule")
    }
    private func deliverDirectlyToAI(_ payload: ImportPayload, filename: String) {
        let modifyingCurrent = !importMode && !store.table.courses.isEmpty && !looksLikeFullTimetable(filename: filename)
        let prompt = AssistantSafetyPolicy.directFileRecognitionPrompt(
            filename: filename,
            extractedText: payload.text,
            modifyingCurrent: modifyingCurrent,
            hasImages: !payload.images.isEmpty,
            hasFiles: !payload.files.isEmpty
        )
        let actionDesc = modifyingCurrent ? "交给 AI 识别并生成课表调整方案" : "交给 AI 识别并生成标准课表格式"
        let display: String
        if let reason = payload.fallbackReason, !reason.isEmpty {
            display = "\(reason)，已将「\(filename)」直接\(actionDesc)。"
        } else {
            display = "已将「\(filename)」直接\(actionDesc)。"
        }
        send(
            prompt,
            images: payload.images,
            files: payload.files,
            fallbackImages: payload.fallbackImages,
            importing: !modifyingCurrent,
            display: display,
            fromUntrustedAttachment: true
        )
    }
    private func review(_ payload: ImportPayload) {
        sourceText = payload.text; sourceGrid = payload.grid; sourceDirectPreview = payload.directPreview
        sourceImages = payload.images; sourceFiles = payload.files; sourceFallbackImages = payload.fallbackImages
        sourceChangesCurrent = AssistantSafetyPolicy.shouldModifyCurrentTimetable(importMode: importMode, sourceText: payload.text)
        sourceReview = true
    }
    private var intro: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: "sparkles").font(.largeTitle).foregroundStyle(.indigo.gradient)
            Text(importMode ? "AI 导入课表" : "一起找到合适的安排").font(.title2.bold())
            Text(importMode ? "支持表格（.xlsx/.xls/.csv）、PDF、截图或文本；本地无法解析时自动交由 AI 生成标准课表。" : "直接说要怎么改，改完可以撤销。")
                .font(.subheadline).foregroundStyle(.secondary)
            NavigationLink("\(mode.rawValue) · 配置", destination: AISettingsView()).font(.caption)
            if store.undoData != nil {
                Button("撤销最近一次更改", systemImage: "arrow.uturn.backward") {
                    store.perform { try store.undo() }
                }.font(.subheadline)
            }
            if messages.isEmpty && !importMode {
                Button("试试：我想每周安排两次自习，怎么选时间？") {
                    syncComposer(text: "我想每周安排两次自习，怎么选时间？")
                }.font(.subheadline)
            }
        }
    }
    private func questionChoices(_ pending: PendingAssistantReply) -> some View {
        let reply = pending.reply
        return VStack(alignment: .leading, spacing: 14) {
            ForEach(reply.questions) { question in
                Text(question.title).font(.headline)
                ForEach(question.options, id: \.self) { option in
                    Button { selections[question.title] = option } label: {
                        HStack {
                            Image(systemName: selections[question.title] == option ? "checkmark.circle.fill" : "circle")
                            Text(option).multilineTextAlignment(.leading)
                            Spacer()
                        }.padding(12).background(Color.indigo.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
                    }.buttonStyle(.plain).disabled(busy)
                }
            }
            if !reply.questions.isEmpty {
                Button("按所选继续生成") {
                    let answer = reply.questions.map { "\($0.title)：\(selections[$0.title] ?? "")" }.joined(separator: "\n")
                    send(answer, fromUntrustedAttachment: pending.fromUntrustedAttachment)
                }.buttonStyle(.glassProminent)
                    .disabled(busy || reply.questions.contains { selections[$0.title] == nil })
            }
        }
    }
    private func syncComposer(text: String? = nil, dismissKeyboard: Bool = false) {
        composerSync = ComposerDraftSync(text: text, dismissKeyboard: dismissKeyboard)
    }
    private func send(
        _ text: String,
        images: [ChatImage] = [],
        files: [ChatFile] = [],
        fallbackImages: [ChatImage] = [],
        importing: Bool? = nil,
        display: String? = nil,
        fromUntrustedAttachment: Bool = false
    ) {
        guard !busy else { return }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count <= 20_000 else { store.error = "请输入 1–20,000 字的说明。"; return }
        guard modelHistory.reduce(0, { $0 + $1.content.count }) + text.count <= 80_000 else {
            store.error = "这段对话过长，请开始新对话，并简要说明需求。"; return
        }
        let deliveredImages = mode == .remote ? images : []
        let deliveredFiles = mode == .remote ? files : []
        let deliveredBytes = deliveredImages.reduce(0, { $0 + $1.data.count }) + deliveredFiles.reduce(0, { $0 + $1.data.count })
        guard deliveredBytes <= 25_000_000 else { localError = "附件过大，请减少图片或文件后重试。"; return }
        if let importing, importing != planningImport {
            planningImport = importing; importTable = nil; modelHistory = []
        }
        let submissionHasUntrustedAttachment = fromUntrustedAttachment || !images.isEmpty || !files.isEmpty
        let submission = AssistantSubmission(
            text: text,
            images: images,
            files: files,
            fallbackImages: fallbackImages,
            importing: planningImport,
            display: display ?? text,
            fromUntrustedAttachment: submissionHasUntrustedAttachment
        )
        retrySubmission = nil
        syncComposer(text: "", dismissKeyboard: true)
        pendingImages = []; pendingFiles = []; pendingFallbackImages = []
        busy = true; pendingReply = nil; selections = [:]
        messages.append(ChatMessage(role: "user", content: submission.display, images: images, files: files))
        modelHistory.append(ChatMessage(role: "user", content: text, images: deliveredImages, files: deliveredFiles))
        persistConversation()
        if planningImport && importTable == nil { importTable = store.table.emptyCopy(name: "导入课表") }
        let captured = PlanSnapshot(table: planningImport ? importTable! : store.table, profile: store.profile)
        let history = modelHistory
        let token = UUID(); requestID = token
        requestTask = Task {
            do {
                let result: AssistantReply
                do {
                    result = try await AIService.reply(mode: mode, messages: history, table: captured.table,
                        profile: captured.profile, endpoint: endpoint, model: model)
                } catch let failure as AppFailure
                    where !deliveredFiles.isEmpty && !fallbackImages.isEmpty
                        && (failure.message.contains("HTTP 400") || failure.message.contains("HTTP 422")) {
                    // Remote provider does not accept OpenAI `file` parts; retry once with rendered page images.
                    var fallbackHistory = history
                    if var last = fallbackHistory.last, last.role == "user" {
                        last.files = []
                        last.images = fallbackImages
                        fallbackHistory[fallbackHistory.count - 1] = last
                    }
                    result = try await AIService.reply(mode: mode, messages: fallbackHistory, table: captured.table,
                        profile: captured.profile, endpoint: endpoint, model: model)
                    if token == requestID {
                        modelHistory = fallbackHistory
                        if let lastIdx = messages.indices.last, messages[lastIdx].role == "user" {
                            messages[lastIdx].files = []
                            messages[lastIdx].images = fallbackImages
                        }
                    }
                }
                try Task.checkCancellation()
                guard token == requestID else { return }
                try captured.check(current: planningImport ? (importTable ?? store.table) : store.table, profile: store.profile)
                // Keep the full structured answer in model history, but display human-readable text only.
                if let preview = result.planPreviews.first,
                   AssistantSafetyPolicy.canAutoApply(reply: result, plan: preview.plan, planningImport: planningImport, fromUntrustedAttachment: submissionHasUntrustedAttachment) {
                    let receipt = AssistantDateEdits.summary(before: captured.table, after: preview.proposedTable, moves: preview.plan.dateMoves ?? [])
                    var recorded = result
                    recorded.message = receipt
                    let structured = try JSONEncoder().encode(recorded)
                    try store.apply(preview.plan, snapshot: captured)
                    pendingReply = nil
                    messages.append(ChatMessage(role: "assistant", content: "已保存。\n" + receipt))
                    modelHistory.append(ChatMessage(role: "assistant", content: String(decoding: structured, as: UTF8.self)))
                } else {
                    var reviewReply = result
                    if reviewReply.applyDirectly == true {
                        reviewReply.applyDirectly = false
                        reviewReply.message = AssistantSafetyPolicy.interceptedReviewMessage(originalMessage: result.message)
                    }
                    let structured = try JSONEncoder().encode(reviewReply)
                    pendingReply = PendingAssistantReply(reply: reviewReply, snapshot: captured, fromUntrustedAttachment: submissionHasUntrustedAttachment)
                    messages.append(ChatMessage(role: "assistant", content: reviewReply.message))
                    modelHistory.append(ChatMessage(role: "assistant", content: String(decoding: structured, as: UTF8.self)))
                }
            } catch is CancellationError { }
            catch {
                if token == requestID {
                    localError = error.localizedDescription
                    retrySubmission = submission
                    syncComposer(text: submission.display); pendingImages = images; pendingFiles = files; pendingFallbackImages = fallbackImages
                    modelHistory = Array(history.dropLast())
                    if messages.last?.role == "user" { messages.removeLast() }
                }
            }
            if token == requestID { busy = false; requestTask = nil; persistConversation() }
        }
    }
    private func cancel() {
        requestID = UUID(); requestTask?.cancel(); requestTask = nil
        if busy, modelHistory.last?.role == "user" {
            let canceled = modelHistory.removeLast()
            if messages.last?.role == "user" {
                syncComposer(text: messages.removeLast().content)
                pendingImages = canceled.images
                pendingFiles = canceled.files
            }
        }
        busy = false
    }
    private func invalidatePlans() { cancel(); pendingReply = nil; selectedPlan = nil; selections = [:] }
    private func persistConversation() {
        guard !messages.isEmpty else { return }
        let snapshotKey = ConversationSnapshotKey(
            id: conversationID,
            messages: messages,
            modelHistory: modelHistory,
            importing: planningImport,
            importTable: importTable
        )
        guard snapshotKey != lastSavedSnapshot && snapshotKey != inFlightSnapshot else { return }
        inFlightSnapshot = snapshotKey
        do {
            let saveTask = try store.saveConversation(
                id: conversationID,
                messages: messages,
                modelHistory: modelHistory,
                importing: planningImport,
                importTable: importTable
            )
            Task {
                let succeeded = await saveTask.value
                if inFlightSnapshot == snapshotKey {
                    inFlightSnapshot = nil
                }
                if succeeded && conversationID == snapshotKey.id {
                    lastSavedSnapshot = snapshotKey
                }
            }
        } catch {
            if inFlightSnapshot == snapshotKey {
                inFlightSnapshot = nil
            }
            store.error = error.localizedDescription
        }
    }
    private func openConversation(_ conversation: ConversationRecord) {
        persistConversation(); invalidatePlans()
        conversationID = conversation.id; messages = conversation.messages; modelHistory = conversation.modelHistory
        planningImport = conversation.importing; importTable = conversation.importTable
        inFlightSnapshot = nil
        lastSavedSnapshot = ConversationSnapshotKey(
            id: conversation.id,
            messages: conversation.messages,
            modelHistory: conversation.modelHistory,
            importing: conversation.importing,
            importTable: conversation.importTable
        )
        syncComposer(text: "", dismissKeyboard: true); pendingImages = []; pendingFiles = []; pendingFallbackImages = []; retrySubmission = nil; historyShowing = false
    }
    private func reset() {
        persistConversation(); invalidatePlans(); messages = []; modelHistory = []; syncComposer(text: "", dismissKeyboard: true); importTable = nil
        cancelImport(); photo = nil
        conversationID = UUID(); lastSavedSnapshot = nil; inFlightSnapshot = nil; planningImport = importMode; sourceChangesCurrent = !importMode
        pendingImages = []; pendingFiles = []; pendingFallbackImages = []; retrySubmission = nil
        sourceImages = []; sourceFiles = []; sourceFallbackImages = []; sourceDirectPreview = nil; sourceText = ""; sourceGrid = nil
    }
    private var sourceReviewView: some View {
        let modifyingCurrent = !importMode && sourceChangesCurrent
        return NavigationStack {
            Form {
                if !importMode {
                    Picker("用途", selection: $sourceChangesCurrent) {
                        Text("修改当前课表").tag(true)
                        Text("导入新课表").tag(false)
                    }.pickerStyle(.segmented)
                }
                if let image = sourceImages.first {
                    Section(sourceImages.count > 1 ? "页面图像（共 \(sourceImages.count) 页）" : "原图") {
                        AttachmentThumbnailView(image: image, maxHeight: 220).frame(maxWidth: .infinity)
                    }
                }
                if !sourceFiles.isEmpty {
                    Section("附件") {
                        ForEach(Array(sourceFiles.enumerated()), id: \.offset) { _, file in
                            Label(file.filename, systemImage: "doc.fill").font(.subheadline)
                        }
                    }
                }
                if !modifyingCurrent, let sourceGrid, sourceText == sourceGrid.source {
                    Section {
                        Button {
                            if let cached = sourceDirectPreview {
                                sourceReview = false
                                pendingImport = cached
                            } else {
                                parseDirectPreview(sourceGrid)
                            }
                        } label: {
                            if parsingDirectPreview {
                                HStack(spacing: 8) { ProgressView(); Text("正在解析结构化课表…") }
                            } else {
                                Text("直接预览结构化课表")
                            }
                        }.disabled(parsingDirectPreview || sourceText.count > PDFTimetableImporter.maxSourceCharacters)
                    } footer: { Text("已识别星期列；可直接预览，或交给 AI 整理。") }
                }
                if sourceText.count > ImportSource.maxTextCharacters {
                    Text(
                        !modifyingCurrent && sourceGrid != nil && sourceText == sourceGrid?.source
                            ? "内容超过 18,000 字，超出 AI 识别上限；可直接预览结构化课表，或分批交给 AI。"
                            : "内容超过 18,000 字，请分批导入，避免漏课。"
                    ).font(.footnote).foregroundStyle(.orange)
                }
                Section("识别内容 · 可修正") { TextEditor(text: $sourceText).focused($sourceFocused).frame(height: 260) }
                Section {
                    Text(
                        mode == .remote
                            ? (sourceImages.isEmpty && sourceFiles.isEmpty ? "文字将发送到已配置的 AI 接口。" : "附件与文字将发送到已配置的 AI 接口。")
                            : "设备端使用本机识别的文字。"
                    ).font(.footnote).foregroundStyle(.secondary)
                }
            }.scrollDismissesKeyboard(.interactively).alert("无法直接导入", isPresented: Binding(get: { sourceIssue != nil }, set: { if !$0 { sourceIssue = nil } })) {
                if mode == .remote {
                    Button("直接交给 AI 识别") {
                        sourceIssue = nil
                        let instruction = AssistantSafetyPolicy.directFileRecognitionPrompt(
                            filename: importFilename.isEmpty ? "课表文件" : importFilename,
                            extractedText: sourceText,
                            modifyingCurrent: modifyingCurrent,
                            hasImages: !sourceImages.isEmpty,
                            hasFiles: !sourceFiles.isEmpty
                        )
                        pendingSubmission = AssistantSubmission(
                            text: instruction,
                            images: sourceImages,
                            files: sourceFiles,
                            fallbackImages: sourceFallbackImages,
                            importing: !modifyingCurrent,
                            display: modifyingCurrent ? "本地未能直接导入，已交给 AI 调整当前课表。" : "本地未能直接导入，已交给 AI 识别并生成标准课表。",
                            fromUntrustedAttachment: true
                        )
                        sourceFocused = false; sourceReview = false
                    }
                }
                Button("好", role: .cancel) { sourceIssue = nil }
            } message: { Text(sourceIssue ?? "") }
            .navigationTitle("识别课表").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItemGroup(placement: .keyboard) {
                        Spacer()
                        Button("收起键盘", systemImage: "keyboard.chevron.compact.down") { sourceFocused = false }
                    }
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") {
                            directPreviewTask?.cancel(); directPreviewTask = nil; parsingDirectPreview = false
                            sourceFocused = false; sourceReview = false
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(modifyingCurrent ? "调整课表" : "识别并生成") {
                            let instruction = AssistantSafetyPolicy.sourceReviewPrompt(sourceText: sourceText, modifyingCurrent: modifyingCurrent)
                            pendingSubmission = AssistantSubmission(
                                text: instruction,
                                images: sourceImages,
                                files: sourceFiles,
                                fallbackImages: sourceFallbackImages,
                                importing: !modifyingCurrent,
                                display: modifyingCurrent ? "请按这份资料调整当前课表。" : "请识别这份资料，导入为新课表。",
                                fromUntrustedAttachment: true
                            )
                            sourceFocused = false; sourceReview = false
                        }.disabled((sourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && sourceImages.isEmpty && sourceFiles.isEmpty) || sourceText.count > ImportSource.maxTextCharacters)
                    }
                }
        }
    }
    private func parseDirectPreview(_ grid: PDFGridDocument) {
        guard !parsingDirectPreview, sourceText.count <= PDFTimetableImporter.maxSourceCharacters else { return }
        directPreviewTask?.cancel()
        parsingDirectPreview = true
        let template = store.table
        let profile = store.profile
        directPreviewTask = Task {
            do {
                let worker = Task.detached(priority: .userInitiated) {
                    try PDFTimetableImporter.parse(grid, template: template, profile: profile)
                }
                let table = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                parsingDirectPreview = false
                directPreviewTask = nil
                sourceReview = false
                pendingImport = ImportPreview(table: table, suggestedProfile: nil)
            } catch is CancellationError {
                parsingDirectPreview = false
                directPreviewTask = nil
            } catch {
                parsingDirectPreview = false
                directPreviewTask = nil
                sourceIssue = error.localizedDescription
            }
        }
    }
}

private struct ComposerDraftSync: Equatable {
    let id = UUID()
    let text: String?
    let dismissKeyboard: Bool
}

private struct AssistantComposerView: View {
    let busy: Bool
    let reading: Bool
    let pendingImages: [ChatImage]
    let pendingFiles: [ChatFile]
    @Binding var photo: PhotosPickerItem?
    let draftSync: ComposerDraftSync?
    let onSend: (String) -> Void
    let onImportFile: () -> Void
    let onRemovePendingAttachments: () -> Void

    @State private var input = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        GlassPanel(inset: 8) {
            VStack(alignment: .leading, spacing: 0) {
                if !pendingImages.isEmpty || !pendingFiles.isEmpty {
                    HStack {
                        if let file = pendingFiles.first {
                            Label(pendingFiles.count > 1 ? "\(file.filename) 等 \(pendingFiles.count) 个文件" : file.filename, systemImage: "doc.fill").font(.caption).lineLimit(1)
                        } else {
                            Label(pendingImages.count > 1 ? "已附 \(pendingImages.count) 页图像" : "已附原图", systemImage: "photo").font(.caption)
                        }
                        Spacer()
                        Button("移除") { onRemovePendingAttachments() }.font(.caption)
                    }.padding(.horizontal, 4)
                }
                TextField("描述课程，或补充你的偏好…", text: $input, axis: .vertical).lineLimit(1...5)
                    .focused($inputFocused)
                    .padding(.horizontal, 4).padding(.top, 2).disabled(busy || reading)
                HStack(alignment: .bottom, spacing: 8) {
                    PhotosPicker(selection: $photo, matching: .images) {
                        Label("截图", systemImage: "photo")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 10).padding(.bottom, 6)
                            .frame(minHeight: 44, alignment: .bottom)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(.tint)
                        .accessibilityLabel("选择课表截图").disabled(busy || reading)
                    Button { inputFocused = false; onImportFile() } label: {
                        Label("文件", systemImage: "doc")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 10).padding(.bottom, 6)
                            .frame(minHeight: 44, alignment: .bottom)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(.tint)
                        .accessibilityLabel("导入课表表格或文件").disabled(busy || reading)
                    Spacer(minLength: 0)
                    if inputFocused {
                        Button { inputFocused = false } label: {
                            Image(systemName: "keyboard.chevron.compact.down")
                                .font(.body)
                                .padding(.bottom, 6)
                                .frame(width: 44, height: 44, alignment: .bottom)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).foregroundStyle(.tint).accessibilityLabel("收起键盘")
                    }
                    Button { onSend(input) } label: {
                        Image(systemName: "arrow.up").font(.body.weight(.semibold))
                            .frame(width: 32, height: 32)
                            .foregroundStyle(.white)
                            .background(.indigo, in: Circle())
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .opacity(busy || reading || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.35 : 1)
                        .accessibilityLabel("发送")
                        .disabled(busy || reading || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, inputFocused ? 2 : 8)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("收起键盘", systemImage: "keyboard.chevron.compact.down") { inputFocused = false }
            }
        }
        .onChange(of: draftSync) { _, sync in
            guard let sync else { return }
            if let text = sync.text { input = text }
            if sync.dismissKeyboard { inputFocused = false }
        }
    }
}

private struct AssistantSubmission {
    let text: String
    let images: [ChatImage]
    let files: [ChatFile]
    let fallbackImages: [ChatImage]
    let importing: Bool
    let display: String
    let fromUntrustedAttachment: Bool
}

private struct PendingAssistantReply {
    let reply: AssistantReply
    let snapshot: PlanSnapshot
    let fromUntrustedAttachment: Bool
    var previews: [AssistantPlanPreview] { reply.planPreviews }
}

private struct PlanSelection: Identifiable {
    let id = UUID(); let preview: AssistantPlanPreview; let snapshot: PlanSnapshot
}

struct PlanReviewView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let preview: AssistantPlanPreview
    let snapshot: PlanSnapshot
    var importing = false
    let onApply: () -> Void
    @State private var issue: String?
    @State private var removedConfirmation = false
    @State private var semesterStart = Date()
    @State private var exportingJSON = false
    @State private var exportDocument = JSONDocument(data: Data())
    private let removed: [Course]
    private let existingByID: [UUID: Course]
    private var plan: AssistantPlan { preview.plan }
    private var proposed: [Course] { preview.proposedTable.courses }
    private var conflicts: Int { preview.conflictCount }

    init(preview: AssistantPlanPreview, snapshot: PlanSnapshot, importing: Bool = false, onApply: @escaping () -> Void) {
        self.preview = preview
        self.snapshot = snapshot
        self.importing = importing
        self.onApply = onApply
        let proposedIDs = Set(preview.proposedTable.courses.map(\.id))
        self.removed = snapshot.table.courses.filter { !proposedIDs.contains($0.id) }
        self.existingByID = Dictionary(snapshot.table.courses.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(plan.explanation)
                    if importing { DatePicker("开学日期", selection: $semesterStart, displayedComponents: .date) }
                    Text(importing ? "导入为新课表，保留已有课表与统一时间。" : "应用到“\(snapshot.table.name)”。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Label("\(conflicts) 组课程冲突", systemImage: conflicts > 0 ? "exclamationmark.triangle" : "checkmark.circle")
                        .foregroundStyle(conflicts > 0 ? Color.orange : Color.green)
                    Button("导出标准 JSON 课表文件", systemImage: "square.and.arrow.up") {
                        do {
                            var table = preview.proposedTable
                            if importing {
                                table.startDate = semesterStart
                                if table.courses.flatMap(\.schedules).contains(where: { $0.weekday >= 6 }) { table.showWeekend = true }
                            }
                            exportDocument = JSONDocument(data: try TimetableTransfer.encode(table: table, profile: snapshot.profile))
                            exportingJSON = true
                        } catch { issue = error.localizedDescription }
                    }
                }
                Section("应用后的课程记录（\(proposed.count) 条）") {
                    ForEach(Array(proposed.enumerated()), id: \.offset) { _, course in
                        let old = existingByID[course.id]
                        VStack(alignment: .leading, spacing: 6) {
                            Text(course.name).font(.headline)
                            Text(old == nil ? "新增" : (old == course ? "保留" : "已调整"))
                                .font(.caption).foregroundStyle(old == course ? Color.secondary : Color.indigo)
                            if let weeks = course.unscheduledWeeks {
                                Text("未排时间 · 第 \(weeks.map(String.init).joined(separator: ",")) 周").font(.caption).foregroundStyle(.secondary)
                            }
                            Text([course.location, course.teacher].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                            ForEach(course.schedules.indices, id: \.self) { index in
                                let schedule = course.schedules[index]
                                Text("\(weekdayNames[schedule.weekday - 1]) · 第 \(schedule.periods.map(String.init).joined(separator: ",")) 节 · 第 \(schedule.weekPattern.map(String.init).joined(separator: ",")) 周")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if !removed.isEmpty {
                    Section("将移除 \(removed.count) 门课程") {
                        ForEach(removed) { Text($0.name).foregroundStyle(.red) }
                    }
                }
            }
            .navigationTitle(plan.title).navigationBarTitleDisplayMode(.inline)
            .onAppear { semesterStart = snapshot.table.startDate }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("返回") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(importing ? "导入课表" : "应用方案") { if removed.isEmpty { apply() } else { removedConfirmation = true } }
                }
            }
            .fileExporter(isPresented: $exportingJSON, document: exportDocument, contentType: .json, defaultFilename: plan.title.isEmpty ? "YIClass-课表" : plan.title) { result in
                if case .failure(let error) = result { issue = error.localizedDescription }
            }
            .alert("无法应用", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
                Button("好", role: .cancel) { issue = nil }
            } message: { Text(issue ?? "") }
            .confirmationDialog("方案会移除 \(removed.count) 门现有课程", isPresented: $removedConfirmation, titleVisibility: .visible) {
                Button("应用这份方案", role: .destructive) { apply() }
            }
        }
    }
    private func apply() {
        do {
            if importing {
                guard store.profile == snapshot.profile else { throw AppFailure("课节时间已变化，请重新识别。") }
                var table = preview.proposedTable
                table.startDate = semesterStart
                if table.courses.flatMap(\.schedules).contains(where: { $0.weekday >= 6 }) { table.showWeekend = true }
                try store.importTable(ImportPreview(table: table, suggestedProfile: nil), adoptTimes: false)
            } else { try store.apply(plan, snapshot: snapshot) }
            dismiss(); onApply()
        } catch { issue = error.localizedDescription }
    }
}

struct AISettingsView: View {
    @Environment(AppStore.self) private var store
    @AppStorage("ai.mode") private var savedMode = AssistantMode.onDevice.rawValue
    @AppStorage("ai.endpoint") private var savedEndpoint = "https://api.openai.com/v1/chat/completions"
    @AppStorage("ai.model") private var savedModel = ""
    @AppStorage("ai.fallbackToAI") private var savedFallbackToAI = true
    @AppStorage("ai.preferRawFile") private var savedPreferRawFile = false
    @State private var mode = AssistantMode.onDevice
    @State private var endpoint = ""
    @State private var model = ""
    @State private var apiKey = ""
    @State private var fallbackToAI = true
    @State private var preferRawFile = false
    @State private var availability = ""
    @State private var loadingKey = true
    @State private var keyLoadFailed = false
    @State private var saving = false
    @State private var testing = false
    @State private var isPresented = true
    @State private var testResult: String?
    @State private var testTask: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        Form {
            Section {
                Picker("处理方式", selection: $mode) {
                    ForEach(AssistantMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if mode == .onDevice { Text(availability).font(.footnote).foregroundStyle(.secondary) }
            }
            Section {
                Toggle("本地识别失败时直接交由 AI", isOn: $fallbackToAI)
                if mode == .remote && fallbackToAI {
                    Toggle("PDF 优先直传原始文件", isOn: $preferRawFile)
                }
            } header: {
                Text("文件与表格导入")
            } footer: {
                if mode == .remote {
                    Text(
                        preferRawFile
                            ? "支持直接上传表格（.xlsx/.xls/.csv）、PDF 与截图。本地无法完整识别或超时时，不回退卡死，直接交由 AI 生成标准课表格式；接口不支持 file 类型时会自动回退为高清页图。"
                            : "支持直接上传表格（.xlsx/.xls/.csv）、PDF 与截图。本地无法完整识别或超时时，不回退耗时 OCR，表格无损提取行列、PDF 快速转高清页图并直接交由 AI 生成标准课表格式。"
                    )
                } else {
                    Text("支持上传表格（.xlsx/.xls/.csv）与文本；直接交付原始 PDF/图片文件需切换到「自定义 AI 接口」。")
                }
            }
            if mode == .remote {
                Section("快捷配置") {
                    Button("DeepSeek · 支持原图") {
                        endpoint = "https://api.deepseek.com/chat/completions"; model = "deepseek-flash"; testResult = nil
                    }
                }
                Section("OpenAI 兼容接口") {
                    TextField("Chat Completions HTTPS 地址", text: $endpoint).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    TextField("模型名称", text: $model).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("API Key", text: $apiKey).textInputAutocapitalization(.never).autocorrectionDisabled()
                    if keyLoadFailed && apiKey.isEmpty {
                        Text("未能读取已保存的 API Key；留空保存将保留原密钥，输入新密钥则会覆盖。")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    Button {
                        testing = true; testResult = nil
                        let capturedEndpoint = endpoint, capturedModel = model, capturedKey = apiKey
                        testTask = Task {
                            do { testResult = try await AIService.test(endpoint: capturedEndpoint, model: capturedModel, key: capturedKey) }
                            catch { if !Task.isCancelled { testResult = error.localizedDescription } }
                            testing = false
                        }
                    } label: {
                        HStack { Text(testing ? "测试中…" : "测试 API"); if testing { ProgressView() } }
                    }.disabled(testing || loadingKey || saving || endpoint.isEmpty || model.isEmpty || apiKey.isEmpty)
                    if let testResult { Text(testResult).font(.footnote).textSelection(.enabled) }
                }.disabled(testing || loadingKey || saving)
                Section { Text("密钥存于本机钥匙串。对话与当前课表会发送至所选服务；测试仅发送连接检查。")
                    .font(.footnote).foregroundStyle(.secondary) }
            }
        }.navigationTitle("AI 配置").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard !loadingKey, !saving else { return }
                        saving = true
                        let capturedKey = apiKey
                        let shouldSaveKey = !keyLoadFailed || !capturedKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        let capturedMode = mode.rawValue
                        let capturedEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
                        let capturedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
                        let capturedFallback = fallbackToAI
                        let capturedPreferRawFile = preferRawFile
                        Task {
                            do {
                                if shouldSaveKey {
                                    try await APIKeyStore.save(capturedKey)
                                    keyLoadFailed = false
                                }
                                savedMode = capturedMode
                                savedEndpoint = capturedEndpoint
                                savedModel = capturedModel
                                savedFallbackToAI = capturedFallback
                                savedPreferRawFile = capturedPreferRawFile
                                saving = false
                                if isPresented { dismiss() }
                            } catch {
                                saving = false
                                store.error = error.localizedDescription
                            }
                        }
                    }.disabled(testing || loadingKey || saving)
                }
            }.onAppear {
                isPresented = true
                mode = AssistantMode(rawValue: savedMode) ?? .onDevice; endpoint = savedEndpoint
                model = URL(string: savedEndpoint).map { AIChatRequest.resolvedModel(savedModel, endpoint: $0) } ?? savedModel
                fallbackToAI = savedFallbackToAI
                preferRawFile = savedPreferRawFile
                if mode == .onDevice { availability = AIService.availability }
            }.task {
                loadingKey = true
                keyLoadFailed = false
                do {
                    let loaded = try await APIKeyStore.read()
                    guard !Task.isCancelled else { return }
                    apiKey = loaded
                    loadingKey = false
                } catch is CancellationError {
                    return
                } catch {
                    guard !Task.isCancelled else { return }
                    keyLoadFailed = true
                    loadingKey = false
                    store.error = error.localizedDescription
                }
            }.onChange(of: mode) { _, value in
                testTask?.cancel(); testResult = nil
                if value == .onDevice { availability = AIService.availability }
            }.onDisappear {
                isPresented = false
                testTask?.cancel()
            }
    }
}
