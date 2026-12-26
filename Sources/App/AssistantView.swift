import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import YIClassCore

struct AssistantView: View {
    var importMode = false
    var todoMode = false
    @Environment(\.dismiss) private var dismiss
    @State private var importTable: Timetable?
    @State private var pendingImages: [ChatImage] = []
    @State private var pendingFiles: [ChatFile] = []
    @State private var pendingFallbackImages: [ChatImage] = []
    @State private var planningImport = false
    @State private var pendingSubmission: AssistantSubmission?
    @State private var retrySubmission: AssistantSubmission?
    @State private var historyShowing = false
    @State private var conversationID = UUID()
    @State private var sourceReviewDraft: SourceReviewDraft?
    @State private var directImport: ImportPreview?
    @State private var pendingImport: ImportPreview?
    @State private var reading = false
    @State private var localError: String?
    @Environment(AppStore.self) private var store
    @AppStorage("ai.activeConversation") private var activeConversation = ""
    @AppStorage("ai.mode") private var modeName = AssistantMode.onDevice.rawValue
    @AppStorage("ai.endpoint") private var endpoint = "https://api.openai.com/v1/chat/completions"
    @AppStorage("ai.model") private var model = ""
    @AppStorage("ai.fallbackToAI") private var fallbackToAI = true
    @AppStorage("ai.preferRawFile") private var preferRawFile = false
    @State private var composerSync = ComposerDraftSync()
    @State private var messages: [ChatMessage] = []
    @State private var modelHistory: [ChatMessage] = []
    @State private var conversationHasUntrustedAttachment = false
    @State private var inFlightPreviousConversationTaint: Bool?
    @State private var pendingReply: PendingAssistantReply?
    @State private var agendaSnapshot = DayAgendaDocument()
    @State private var selections: [String: String] = [:]
    @State private var busy = false
    @State private var requestTask: Task<Void, Never>?
    @State private var requestID = UUID()
    @State private var selectedPlan: PlanSelection?
    @State private var photo: PhotosPickerItem?
    @State private var importing = false
    @State private var importStatus = ""
    @State private var importFilename = ""
    @State private var importTask: Task<Void, Never>?
    @State private var importTimeout: Task<Void, Never>?
    @State private var importID = UUID()
    @State private var activeImportFile: ImportedDocument?
    private var mode: AssistantMode { AssistantMode(rawValue: modeName) ?? .onDevice }
    private var canDirectFallbackToAI: Bool { fallbackToAI && mode == .remote }

    private func syncComposer(text: String? = nil, focus: Bool? = nil) {
        composerSync = ComposerDraftSync(text: text, focus: focus)
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(messages) { message in
                            VStack(alignment: .leading, spacing: 8) {
                                if let image = message.images.first {
                                    AttachmentThumbnailView(image: image, maxHeight: 160)
                                    if message.images.count > 1 {
                                        Text("已附 \(message.images.count) 页图像").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                if !message.files.isEmpty {
                                    ForEach(Array(message.files.enumerated()), id: \.offset) { _, file in
                                        Label(file.filename, systemImage: "doc.fill")
                                            .font(.caption)
                                            .padding(.horizontal, 10).padding(.vertical, 6)
                                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                                    }
                                }
                                Text(message.content).font(.subheadline).textSelection(.enabled)
                            }
                                .padding(14).frame(maxWidth: .infinity, alignment: message.role == "user" ? .trailing : .leading)
                                .background(message.role == "user" ? Color.accentColor.opacity(0.1) : Color(.secondarySystemGroupedBackground),
                                            in: RoundedRectangle(cornerRadius: 18))
                        }
                        if let pendingReply {
                            let reply = pendingReply.reply
                            questionChoices(pendingReply)
                            if reply.hasTaskChanges && reply.questions.isEmpty && !planningImport {
                                VStack(alignment: .leading, spacing: 8) {
                                    ForEach(reply.todos.indices, id: \.self) { index in
                                        Text(reply.todos[index].title)
                                        let item = pendingReply.todoPreviews[index]
                                        Text(item?.deadline?.formatted(date: .abbreviated, time: .shortened) ?? "未设截止时间").font(.caption).foregroundStyle(.secondary)
                                        if let notes = item?.notes, !notes.isEmpty { Text(notes).font(.caption).foregroundStyle(.secondary) }
                                    }
                                    if !reply.todoChanges.isEmpty { Text("待办变更：\(reply.todoChanges.count) 项").font(.caption) }
                                    if !reply.agendaChanges.isEmpty { Text("时间安排变更：\(reply.agendaChanges.count) 项").font(.caption) }
                                    Button("保存待办与日程") {
                                        do {
                                            let receipt = try store.applyTaskReply(reply, expected: agendaSnapshot)
                                            messages.append(ChatMessage(role: "assistant", content: receipt))
                                            self.pendingReply = nil; persistConversation()
                                        } catch { localError = error.localizedDescription }
                                    }.buttonStyle(.glassProminent)
                                }
                            }
                            ForEach(pendingReply.previews) { preview in
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(preview.plan.title).font(.headline)
                                    Text(preview.plan.explanation).font(.subheadline).foregroundStyle(.secondary)
                                    Text("\(preview.uniqueCourseCount) 门课程 · \(preview.conflictCount) 组冲突")
                                        .font(.caption).foregroundStyle(preview.conflicts.isEmpty ? Color.secondary : Color.orange)
                                    if !preview.conflicts.isEmpty {
                                        VStack(alignment: .leading, spacing: 4) {
                                            ForEach(preview.conflicts) { conflict in
                                                Text("• \(conflict.title)：\(conflict.detail)")
                                                    .font(.caption)
                                                    .foregroundStyle(.orange)
                                            }
                                        }
                                    }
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
                .overlay {
                    if messages.isEmpty && !busy && !reading {
                        VStack(spacing: 20) {
                            AssistantLogo(size: 88)
                            Text("我们应该安排什么？")
                                .font(.title2.weight(.medium))
                                .multilineTextAlignment(.center)
                        }
                        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                    }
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
                        draftSync: composerSync,
                        busy: busy,
                        reading: reading,
                        pendingImages: $pendingImages,
                        pendingFiles: $pendingFiles,
                        pendingFallbackImages: $pendingFallbackImages,
                        photo: $photo,
                        onOpenFiles: {
                            syncComposer(focus: false)
                            importing = true
                        },
                        onSend: { text in
                            send(text, images: pendingImages, files: pendingFiles, fallbackImages: pendingFallbackImages)
                        }
                    )
                }
                .navigationTitle("")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            syncComposer(focus: false); cancel(); cancelImport(); persistConversation(); dismiss()
                        } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("关闭助手")
                    }
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button("新对话", systemImage: "square.and.pencil") {
                            reset(); syncComposer(text: "", focus: true)
                        }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("assistant-new-conversation")
                        Button("历史记录", systemImage: "clock.arrow.circlepath") { persistConversation(); syncComposer(focus: false); historyShowing = true }
                            .disabled(busy || reading)
                    }
                }
            }
            .sheet(item: $selectedPlan) { selection in
                PlanReviewView(preview: selection.preview, snapshot: selection.snapshot, importing: planningImport) {
                    let imported = planningImport
                    pendingReply = nil; selectedPlan = nil
                    messages.append(ChatMessage(role: "assistant", content: imported ? "课表已导入，可在课表页切换查看。" : "方案已应用。"))
                    persistConversation()
                }
            }
            .sheet(isPresented: $historyShowing) {
                AssistantHistoryView(onOpen: openConversation, onNew: { reset(); historyShowing = false }, onRestored: { reset(); historyShowing = false })
            }
            .sheet(item: $sourceReviewDraft, onDismiss: {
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
            }) { draft in
                SourceReviewSheet(
                    draft: draft,
                    importMode: importMode,
                    mode: mode,
                    template: store.table,
                    profile: store.profile,
                    onSubmit: { submission in
                        guard sourceReviewDraft?.id == draft.id else { return }
                        pendingSubmission = submission
                        sourceReviewDraft = nil
                    },
                    onDirectImport: { preview in
                        guard sourceReviewDraft?.id == draft.id else { return }
                        pendingImport = preview
                        sourceReviewDraft = nil
                    },
                    onCancel: {
                        if sourceReviewDraft?.id == draft.id {
                            sourceReviewDraft = nil
                        }
                    }
                )
            }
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
                if messages.isEmpty {
                    planningImport = importMode
                    if !importMode && !todoMode,
                       let conversation = store.conversations.first(where: { $0.id.uuidString == activeConversation && !$0.importing }) {
                        openConversation(conversation)
                    }
                }
                if let url = URL(string: endpoint) { model = AIChatRequest.resolvedModel(model, endpoint: url) }
                #if DEBUG
                if importMode, let encoded = ProcessInfo.processInfo.environment["YICLASS_UI_PDF"], let bytes = Data(base64Encoded: encoded) {
                    do {
                        let payload = try await ImportSource.read(bytes, type: .pdf, template: store.table, profile: store.profile)
                        review(payload)
                    }
                    catch { localError = error.localizedDescription }
                }
                #endif
            }
            .onDisappear {
                cancel(); cancelImport(); persistConversation()
            }
            .onChange(of: store.table.id) { _, _ in reset() }
            .onChange(of: store.table) { _, _ in invalidatePlans() }
            .onChange(of: store.profile) { _, _ in invalidatePlans() }
            .onChange(of: modeName) { _, _ in reset() }
            .onChange(of: photo) { _, value in
                guard let value else { return }
                cancelImport()
                let token = UUID(); importID = token
                syncComposer(focus: false)
                importFilename = "课表截图"
                importStatus = "正在识别图片…"
                reading = true
                let allowFallback = canDirectFallbackToAI
                let rawFile = preferRawFile
                let template = store.table
                let profile = store.profile
                importTask = Task {
                    do {
                        guard let data = try await value.loadTransferable(type: Data.self) else { throw AppFailure("图片读取失败。") }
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
        activeImportFile = nil
        reading = false
    }
    private func importChosenFile(_ url: URL) {
        cancelImport()
        syncComposer(focus: false)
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
            let timeoutToken = importID
            if allowFallback, let loadedFile {
                do {
                    let fallback = try await Task.detached(priority: .userInitiated) {
                        try ImportSource.rawFallbackPayload(
                            data: loadedFile.data,
                            type: loadedFile.type,
                            filename: filename,
                            preferRawFile: rawFile,
                            skipSpreadsheetExtraction: true
                        )
                    }.value
                    guard timeoutToken == importID else { return }
                    deliverDirectlyToAI(fallback, filename: filename)
                } catch is CancellationError { }
                catch {
                    guard timeoutToken == importID else { return }
                    localError = error.localizedDescription
                }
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
                    if allowFallback,
                       let loadedFile = activeImportFile,
                       !ImportSource.isImage(data: loadedFile.data, type: loadedFile.type, filename: filename) {
                        reading = false; importTask = nil; activeImportFile = nil
                        importTimeout?.cancel(); importTimeout = nil
                        do {
                            let fallback = try await Task.detached(priority: .userInitiated) {
                                try ImportSource.rawFallbackPayload(
                                    data: loadedFile.data,
                                    type: loadedFile.type,
                                    filename: filename,
                                    preferRawFile: rawFile
                                )
                            }.value
                            guard token == importID else { return }
                            deliverDirectlyToAI(fallback, filename: filename)
                            return
                        } catch is CancellationError {
                            return
                        } catch {
                            guard token == importID else { return }
                            localError = error.localizedDescription
                            return
                        }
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
        sourceReviewDraft = SourceReviewDraft(
            text: payload.text,
            grid: payload.grid,
            directPreview: payload.directPreview,
            images: payload.images,
            files: payload.files,
            fallbackImages: payload.fallbackImages,
            changesCurrent: AssistantSafetyPolicy.shouldModifyCurrentTimetable(importMode: importMode, sourceText: payload.text),
            filename: importFilename.isEmpty ? "课表文件" : importFilename
        )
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
                        }.padding(12).background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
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
            conversationHasUntrustedAttachment = false
        }
        let submissionHasUntrustedAttachment = fromUntrustedAttachment || !images.isEmpty || !files.isEmpty
        let previousConversationTaint = conversationHasUntrustedAttachment
        let effectiveUntrustedAttachment = AssistantSafetyPolicy.conversationHasUntrustedAttachment(
            history: modelHistory,
            persistedFlag: conversationHasUntrustedAttachment,
            currentSubmissionHasAttachment: submissionHasUntrustedAttachment
        )
        conversationHasUntrustedAttachment = effectiveUntrustedAttachment
        inFlightPreviousConversationTaint = previousConversationTaint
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
        syncComposer(text: "", focus: false)
        pendingImages = []; pendingFiles = []; pendingFallbackImages = []; busy = true; pendingReply = nil; selections = [:]
        messages.append(ChatMessage(role: "user", content: submission.display, images: images, files: files))
        modelHistory.append(ChatMessage(role: "user", content: text, images: deliveredImages, files: deliveredFiles))
        persistConversation()
        if planningImport && importTable == nil { importTable = store.table.emptyCopy(name: "导入课表") }
        let captured = PlanSnapshot(table: planningImport ? importTable! : store.table, profile: store.profile)
        let capturedAgenda = store.agenda
        agendaSnapshot = capturedAgenda
        let history = modelHistory
        let token = UUID(); requestID = token
        requestTask = Task {
            do {
                var result: AssistantReply
                do {
                    result = try await AIService.reply(mode: mode, messages: history, table: captured.table,
                        profile: captured.profile, endpoint: endpoint, model: model, agenda: capturedAgenda)
                } catch let failure as AppFailure
                    where PDFFallbackPolicy.shouldAttemptFileRejectionFallback(
                        hasDeliveredFiles: !deliveredFiles.isEmpty,
                        hasFallbackImages: !fallbackImages.isEmpty,
                        hasExtractedAttachmentText: text.contains(AssistantSafetyPolicy.untrustedAttachmentStart),
                        hasPDFFile: ImportSource.hasPDFFile(in: deliveredFiles),
                        failureMessage: failure.message
                    ) {
                    // Remote provider rejected the file part; retry once with rendered page images or extracted text.
                    let hasExtractedAttachmentText = text.contains(AssistantSafetyPolicy.untrustedAttachmentStart)
                    let hasPDFFile = ImportSource.hasPDFFile(in: deliveredFiles)
                    var resolvedFallbackImages = fallbackImages
                    if PDFFallbackPolicy.shouldRenderLazyFallbackImages(
                        existingFallbackImageCount: resolvedFallbackImages.count,
                        hasPDFFile: hasPDFFile
                    ) {
                        let filesToRender = deliveredFiles
                        let worker = Task.detached(priority: .userInitiated) {
                            ImportSource.renderFallbackImages(for: filesToRender)
                        }
                        resolvedFallbackImages = await withTaskCancellationHandler {
                            await worker.value
                        } onCancel: {
                            worker.cancel()
                        }
                        try Task.checkCancellation()
                    }
                    guard PDFFallbackPolicy.canRetryAfterFallbackResolution(
                        resolvedImageCount: resolvedFallbackImages.count,
                        hasExtractedAttachmentText: hasExtractedAttachmentText
                    ) else {
                        throw failure
                    }
                    let fallbackHistory = PDFFallbackPolicy.fallbackRetryHistory(
                        from: history,
                        resolvedFallbackImages: resolvedFallbackImages
                    )
                    result = try await AIService.reply(mode: mode, messages: fallbackHistory, table: captured.table,
                        profile: captured.profile, endpoint: endpoint, model: model, agenda: capturedAgenda)
                    if token == requestID {
                        modelHistory = fallbackHistory
                        if let lastIdx = messages.indices.last, messages[lastIdx].role == "user" {
                            messages[lastIdx].files = []
                            if !resolvedFallbackImages.isEmpty { messages[lastIdx].images = resolvedFallbackImages }
                        }
                    }
                }
                try Task.checkCancellation()
                guard token == requestID else { return }
                try captured.check(current: planningImport ? (importTable ?? store.table) : store.table, profile: store.profile)
                // Keep the full structured answer in model history, but display human-readable text only.
                if planningImport && result.hasTaskChanges { throw AppFailure("当前正在导入课表，请在待办页或普通助手对话中添加待办。") }
                if AssistantSafetyPolicy.canAutoApplyTasks(
                    reply: result,
                    planningImport: planningImport,
                    fromUntrustedAttachment: effectiveUntrustedAttachment
                ) {
                    result.message = try store.applyTaskReply(result, expected: capturedAgenda)
                    pendingReply = nil
                    messages.append(ChatMessage(role: "assistant", content: result.message))
                } else if let plan = result.plans.first,
                          AssistantSafetyPolicy.canAutoApply(
                              reply: result,
                              plan: plan,
                              planningImport: planningImport,
                              fromUntrustedAttachment: effectiveUntrustedAttachment
                          ) {
                    let receipt: String
                    if let preview = result.planPreviews.first {
                        receipt = AssistantDateEdits.summary(before: captured.table, after: preview.proposedTable, moves: plan.dateMoves ?? [])
                    } else {
                        receipt = try plan.appliedSummary(from: captured.table, profile: captured.profile)
                    }
                    try store.apply(plan, snapshot: captured)
                    result.message = receipt
                    pendingReply = nil
                    messages.append(ChatMessage(role: "assistant", content: "已保存。\n" + receipt))
                } else {
                    if result.applyDirectly == true {
                        result.applyDirectly = false
                        result.message = AssistantSafetyPolicy.interceptedReviewMessage(originalMessage: result.message)
                    }
                    pendingReply = PendingAssistantReply(
                        reply: result,
                        snapshot: captured,
                        fromUntrustedAttachment: effectiveUntrustedAttachment
                    )
                    messages.append(ChatMessage(role: "assistant", content: result.message))
                }
                let structured = try JSONEncoder().encode(result)
                modelHistory.append(ChatMessage(role: "assistant", content: String(decoding: structured, as: UTF8.self)))
            } catch is CancellationError { }
            catch {
                if token == requestID {
                    localError = error.localizedDescription
                    retrySubmission = submission
                    syncComposer(text: submission.display)
                    pendingImages = images; pendingFiles = files; pendingFallbackImages = fallbackImages
                    modelHistory = Array(history.dropLast())
                    if messages.last?.role == "user" { messages.removeLast() }
                    conversationHasUntrustedAttachment = AssistantSafetyPolicy.conversationHasUntrustedAttachment(
                        history: modelHistory,
                        persistedFlag: previousConversationTaint
                    )
                }
            }
            if token == requestID {
                busy = false
                requestTask = nil
                inFlightPreviousConversationTaint = nil
                persistConversation()
            }
        }
    }
    private func cancel() {
        requestID = UUID(); requestTask?.cancel(); requestTask = nil
        let rollbackTaint = inFlightPreviousConversationTaint
        inFlightPreviousConversationTaint = nil
        if busy, modelHistory.last?.role == "user" {
            let canceled = modelHistory.removeLast()
            if messages.last?.role == "user" {
                syncComposer(text: messages.removeLast().content)
                pendingImages = canceled.images
                pendingFiles = canceled.files
            }
            if modelHistory.isEmpty {
                conversationHasUntrustedAttachment = false
            } else {
                conversationHasUntrustedAttachment = AssistantSafetyPolicy.conversationHasUntrustedAttachment(
                    history: modelHistory,
                    persistedFlag: rollbackTaint ?? conversationHasUntrustedAttachment
                )
            }
        }
        busy = false
    }
    private func invalidatePlans() { cancel(); pendingReply = nil; selectedPlan = nil; selections = [:] }
    @discardableResult private func persistConversation() -> Bool {
        guard !messages.isEmpty else { return true }
        do {
            try store.saveConversation(
                id: conversationID,
                messages: messages,
                modelHistory: modelHistory,
                importing: planningImport,
                importTable: importTable,
                hasUntrustedAttachment: conversationHasUntrustedAttachment
            )
            if !planningImport { activeConversation = conversationID.uuidString }
            return true
        } catch {
            store.error = error.localizedDescription
            return false
        }
    }
    private func openConversation(_ conversation: ConversationRecord) {
        guard persistConversation() else { return }
        invalidatePlans()
        conversationID = conversation.id; messages = conversation.messages; modelHistory = conversation.modelHistory
        planningImport = conversation.importing; importTable = conversation.importTable
        conversationHasUntrustedAttachment = AssistantSafetyPolicy.conversationHasUntrustedAttachment(
            history: conversation.modelHistory,
            persistedFlag: conversation.hasUntrustedAttachment
        )
        syncComposer(text: ""); pendingImages = []; pendingFiles = []; pendingFallbackImages = []; retrySubmission = nil; historyShowing = false
    }
    private func reset() {
        guard persistConversation() else { invalidatePlans(); cancelImport(); return }
        invalidatePlans(); messages = []; modelHistory = []; conversationHasUntrustedAttachment = false; syncComposer(text: ""); importTable = nil
        cancelImport(); photo = nil
        conversationID = UUID(); activeConversation = ""; planningImport = importMode
        pendingImages = []; pendingFiles = []; pendingFallbackImages = []; retrySubmission = nil
        sourceReviewDraft = nil
        pendingSubmission = nil; pendingImport = nil; directImport = nil
        localError = nil
        importStatus = ""; importFilename = ""; agendaSnapshot = store.agenda
    }
}

private struct SourceReviewDraft: Identifiable {
    let id = UUID()
    let text: String
    let grid: PDFGridDocument?
    let directPreview: ImportPreview?
    let images: [ChatImage]
    let files: [ChatFile]
    let fallbackImages: [ChatImage]
    let changesCurrent: Bool
    let filename: String
}

private struct SourceReviewSheet: View {
    let draft: SourceReviewDraft
    let importMode: Bool
    let mode: AssistantMode
    let template: Timetable
    let profile: TimeProfile
    let onSubmit: (AssistantSubmission) -> Void
    let onDirectImport: (ImportPreview) -> Void
    let onCancel: () -> Void

    @State private var sourceText: String
    @State private var changesCurrent: Bool
    @State private var metrics: SourceReviewMetrics
    @State private var sourceIssue: String?
    @State private var parsingDirectPreview = false
    @State private var directPreviewTask: Task<Void, Never>?
    @FocusState private var sourceFocused: Bool

    init(
        draft: SourceReviewDraft,
        importMode: Bool,
        mode: AssistantMode,
        template: Timetable,
        profile: TimeProfile,
        onSubmit: @escaping (AssistantSubmission) -> Void,
        onDirectImport: @escaping (ImportPreview) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.draft = draft
        self.importMode = importMode
        self.mode = mode
        self.template = template
        self.profile = profile
        self.onSubmit = onSubmit
        self.onDirectImport = onDirectImport
        self.onCancel = onCancel
        _sourceText = State(initialValue: draft.text)
        _changesCurrent = State(initialValue: draft.changesCurrent)
        _metrics = State(initialValue: SourceReviewMetrics(text: draft.text, grid: draft.grid))
    }

    private func parseDirectPreview(from grid: PDFGridDocument) {
        if let cached = draft.directPreview {
            onDirectImport(cached)
            return
        }
        guard !parsingDirectPreview else { return }
        parsingDirectPreview = true
        let template = self.template
        let profile = self.profile
        directPreviewTask?.cancel()
        directPreviewTask = Task {
            let worker = Task.detached(priority: .userInitiated) {
                try Task.checkCancellation()
                return try PDFTimetableImporter.parse(grid, template: template, profile: profile)
            }
            do {
                let table = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                parsingDirectPreview = false
                directPreviewTask = nil
                onDirectImport(ImportPreview(table: table, suggestedProfile: nil))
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

    var body: some View {
        NavigationStack {
            let canDirectPreview = metrics.canDirectPreview(changesCurrent: changesCurrent)
            let hasAttachments = !draft.images.isEmpty || !draft.files.isEmpty
            Form {
                if !importMode {
                    Picker("用途", selection: $changesCurrent) {
                        Text("修改当前课表").tag(true)
                        Text("导入新课表").tag(false)
                    }.pickerStyle(.segmented)
                }
                if let image = draft.images.first {
                    Section(draft.images.count > 1 ? "页面图像（共 \(draft.images.count) 页）" : "原图") {
                        AttachmentThumbnailView(image: image, maxHeight: 220)
                            .frame(maxWidth: .infinity)
                    }
                }
                if !draft.files.isEmpty {
                    Section("附件") {
                        ForEach(Array(draft.files.enumerated()), id: \.offset) { _, file in
                            Label(file.filename, systemImage: "doc.fill").font(.subheadline)
                        }
                    }
                }
                if canDirectPreview, let sourceGrid = draft.grid {
                    Section {
                        Button {
                            parseDirectPreview(from: sourceGrid)
                        } label: {
                            HStack {
                                Text(parsingDirectPreview ? "正在解析结构化课表…" : "直接预览结构化课表")
                                if parsingDirectPreview { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(parsingDirectPreview)
                    } footer: { Text("已识别星期列；可直接预览，或交给 AI 整理。") }
                }
                if metrics.exceedsAITextLimit(limit: ImportSource.maxTextCharacters) {
                    Text(canDirectPreview ? "内容超过 18,000 字，可直接预览结构化课表，或分批交给 AI 处理。" : "内容超过 18,000 字，请分批导入，避免漏课。")
                        .font(.footnote).foregroundStyle(.orange)
                }
                Section("识别内容 · 可修正") {
                    TextEditor(text: $sourceText)
                        .focused($sourceFocused)
                        .frame(height: 260)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: sourceText) { _, newValue in
                metrics = SourceReviewMetrics(text: newValue, grid: draft.grid)
            }
            .onDisappear {
                directPreviewTask?.cancel()
                directPreviewTask = nil
                parsingDirectPreview = false
            }
            .alert("无法直接导入", isPresented: Binding(get: { sourceIssue != nil }, set: { if !$0 { sourceIssue = nil } })) {
                if mode == .remote {
                    Button("直接交给 AI 识别") {
                        sourceIssue = nil
                        let instruction = AssistantSafetyPolicy.directFileRecognitionPrompt(
                            filename: draft.filename,
                            extractedText: sourceText,
                            modifyingCurrent: changesCurrent,
                            hasImages: !draft.images.isEmpty,
                            hasFiles: !draft.files.isEmpty
                        )
                        let submission = AssistantSubmission(
                            text: instruction,
                            images: draft.images,
                            files: draft.files,
                            fallbackImages: draft.fallbackImages,
                            importing: !changesCurrent,
                            display: "本地解析未完成，已将「\(draft.filename)」直接交给 AI 识别并生成标准课表格式。",
                            fromUntrustedAttachment: true
                        )
                        sourceFocused = false
                        onSubmit(submission)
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
                        directPreviewTask?.cancel()
                        directPreviewTask = nil
                        parsingDirectPreview = false
                        sourceFocused = false
                        onCancel()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(changesCurrent ? "调整课表" : "识别并生成") {
                        let instruction = AssistantSafetyPolicy.sourceAttachmentPrompt(sourceText: sourceText, modifyingCurrent: changesCurrent)
                        let submission = AssistantSubmission(
                            text: instruction,
                            images: draft.images,
                            files: draft.files,
                            fallbackImages: draft.fallbackImages,
                            importing: !changesCurrent,
                            display: changesCurrent ? "请按这份资料调整当前课表。" : "请识别这份资料，导入为新课表。",
                            fromUntrustedAttachment: true
                        )
                        sourceFocused = false
                        onSubmit(submission)
                    }
                    .disabled(
                        parsingDirectPreview
                            || !metrics.canSubmitToAI(hasAttachments: hasAttachments, limit: ImportSource.maxTextCharacters)
                    )
                }
            }
        }
    }
}

private struct ComposerDraftSync: Equatable {
    let token: UUID
    let text: String?
    let focus: Bool?

    init(token: UUID = UUID(), text: String? = nil, focus: Bool? = nil) {
        self.token = token
        self.text = text
        self.focus = focus
    }
}

private struct AssistantComposerView: View {
    let draftSync: ComposerDraftSync
    let busy: Bool
    let reading: Bool
    @Binding var pendingImages: [ChatImage]
    @Binding var pendingFiles: [ChatFile]
    @Binding var pendingFallbackImages: [ChatImage]
    @Binding var photo: PhotosPickerItem?
    let onOpenFiles: () -> Void
    let onSend: (String) -> Void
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
                        Button("移除") {
                            pendingImages = []
                            pendingFiles = []
                            pendingFallbackImages = []
                        }.font(.caption)
                    }.padding(.horizontal, 4)
                }
                TextField("说说你的安排…", text: $input, axis: .vertical).lineLimit(1...5)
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
                    Button { inputFocused = false; onOpenFiles() } label: {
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
                    Button {
                        let text = input
                        onSend(text)
                    } label: {
                        Image(systemName: "arrow.up").font(.body.weight(.semibold))
                            .frame(width: 32, height: 32)
                            .foregroundStyle(.white)
                            .background(Color.accentColor, in: Circle())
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
            if let text = sync.text { input = text }
            if let focus = sync.focus { inputFocused = focus }
        }
    }
}

private struct PendingAssistantReply {
    let reply: AssistantReply
    let snapshot: PlanSnapshot
    let previews: [AssistantPlanPreview]
    let todoPreviews: [TodoItem?]
    let fromUntrustedAttachment: Bool

    init(reply: AssistantReply, snapshot: PlanSnapshot, fromUntrustedAttachment: Bool) {
        self.reply = reply
        self.snapshot = snapshot
        self.fromUntrustedAttachment = fromUntrustedAttachment
        if reply.planPreviews.count == reply.plans.count {
            self.previews = reply.planPreviews
        } else {
            self.previews = reply.plans.compactMap { plan in
                try? AssistantPlanPreview(plan: plan, table: snapshot.table, profile: snapshot.profile)
            }
        }
        let now = Date()
        let upcomingLessons = reply.todos.contains(where: { $0.nextCourseID != nil })
            ? AssistantUpcomingCourses.nextLessonsByCourseID(table: snapshot.table, profile: snapshot.profile, now: now)
            : nil
        self.todoPreviews = reply.todos.map { todo in
            try? todo.materialize(now: now, table: snapshot.table, profile: snapshot.profile, upcomingLessons: upcomingLessons)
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

private struct PlanSelection: Identifiable {
    let id = UUID()
    let preview: AssistantPlanPreview
    let snapshot: PlanSnapshot
}

struct PlanReviewView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let preview: AssistantPlanPreview
    let snapshot: PlanSnapshot
    let importing: Bool
    let onApply: () -> Void
    private let proposed: [Course]
    private let removed: [Course]
    private let existingByID: [UUID: Course]
    private let conflicts: [CourseConflict]
    private let conflictsByCourseID: [UUID: [CourseConflict]]
    @State private var issue: String?
    @State private var removedConfirmation = false
    @State private var semesterStart: Date
    @State private var exportingJSON = false
    @State private var exportDocument = JSONDocument(data: Data())

    init(preview: AssistantPlanPreview, snapshot: PlanSnapshot, importing: Bool = false, onApply: @escaping () -> Void) {
        self.preview = preview
        self.snapshot = snapshot
        self.importing = importing
        self.onApply = onApply
        let proposedCourses = preview.proposedTable.courses
        self.proposed = proposedCourses
        let proposedIDs = Set(proposedCourses.map(\.id))
        self.removed = snapshot.table.courses.filter { !proposedIDs.contains($0.id) }
        self.existingByID = Dictionary(uniqueKeysWithValues: snapshot.table.courses.map { ($0.id, $0) })
        self.conflicts = preview.conflicts
        var byCourse: [UUID: [CourseConflict]] = [:]
        for conflict in preview.conflicts {
            byCourse[conflict.firstCourseID, default: []].append(conflict)
            byCourse[conflict.secondCourseID, default: []].append(conflict)
        }
        self.conflictsByCourseID = byCourse
        _semesterStart = State(initialValue: snapshot.table.startDate)
    }

    private var plan: AssistantPlan { preview.plan }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(plan.explanation)
                    if importing { DatePicker("开学日期", selection: $semesterStart, displayedComponents: .date) }
                    Text(importing ? "导入为新课表，保留已有课表与统一时间。" : "应用到“\(snapshot.table.name)”。")
                        .font(.footnote).foregroundStyle(.secondary)
                    Label("\(conflicts.count) 组课程冲突", systemImage: conflicts.isEmpty ? "checkmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(conflicts.isEmpty ? Color.green : Color.orange)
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
                if !conflicts.isEmpty {
                    Section("课程冲突明细（\(conflicts.count) 组）") {
                        ForEach(conflicts) { conflict in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(conflict.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.orange)
                                Text(conflict.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section("应用后的课程记录（\(proposed.count) 条）") {
                    ForEach(Array(proposed.enumerated()), id: \.offset) { _, course in
                        let old = existingByID[course.id]
                        let relatedConflicts = conflictsByCourseID[course.id] ?? []
                        VStack(alignment: .leading, spacing: 6) {
                            Text(course.name).font(.headline)
                            Text(old == nil ? "新增" : (old == course ? "保留" : "已调整"))
                                .font(.caption).foregroundStyle(old == course ? Color.secondary : Color.accentColor)
                            ForEach(relatedConflicts) { conflict in
                                let other = conflict.firstCourseID == course.id ? conflict.secondCourseName : conflict.firstCourseName
                                Label("与「\(other)」冲突 · \(conflict.detail)", systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.orange)
                            }
                            if let weeks = course.unscheduledWeeks {
                                Text("未排时间 · 第 \(CourseConflictSlot.formatRanges(weeks)) 周").font(.caption).foregroundStyle(.secondary)
                            }
                            let meta = [course.location, course.teacher].filter { !$0.isEmpty }.joined(separator: " · ")
                            if !meta.isEmpty {
                                Text(meta).font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(course.schedules.indices, id: \.self) { index in
                                let schedule = course.schedules[index]
                                Text("\(weekdayNames[schedule.weekday - 1]) · 第 \(CourseConflictSlot.formatRanges(schedule.periods)) 节 · 第 \(CourseConflictSlot.formatRanges(schedule.weekPattern)) 周")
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
    @State private var testing = false
    @State private var loadingKey = true
    @State private var keyLoadFailed = false
    @State private var saving = false
    @State private var testResult: String?
    @State private var testTask: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    var body: some View {
        Form {
            Section {
                Picker("处理方式", selection: $mode) {
                    ForEach(AssistantMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if mode == .onDevice {
                    Text(availability).font(.footnote).foregroundStyle(.secondary)
                    Button("重新检测设备端状态") {
                        availability = AIService.availability; testResult = nil
                    }
                    Button(action: testOnDevice) {
                        HStack {
                            Text(testing ? "测试中…" : "测试设备端 AI")
                            if testing { ProgressView() }
                        }
                    }
                    if let testResult { Text(testResult).font(.footnote).textSelection(.enabled) }
                }
            }.disabled(testing || saving)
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
            }.disabled(testing || saving)
            if mode == .remote {
                Section("快捷配置") {
                    Button("DeepSeek · 支持原图") {
                        endpoint = "https://api.deepseek.com/chat/completions"; model = "deepseek-flash"; testResult = nil
                    }
                }
                Section("OpenAI 兼容接口") {
                    TextField("Chat Completions HTTPS 地址", text: $endpoint).textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                    TextField("模型名称", text: $model).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField(loadingKey ? "正在读取 API Key…" : "API Key", text: $apiKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().disabled(loadingKey)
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
                    }.disabled(testing || saving || loadingKey || endpoint.isEmpty || model.isEmpty || apiKey.isEmpty)
                    if let testResult { Text(testResult).font(.footnote).textSelection(.enabled) }
                }.disabled(testing || saving)
            }
        }.navigationTitle("AI 配置").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "保存中…" : "保存") {
                        saving = true
                        let capturedKey = apiKey
                        let capturedMode = mode
                        let capturedEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
                        let capturedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
                        let capturedFallback = fallbackToAI
                        let capturedPreferRaw = preferRawFile
                        let skipKeyOverwrite = keyLoadFailed && capturedKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        Task {
                            defer { saving = false }
                            do {
                                if !skipKeyOverwrite {
                                    try await APIKeyStore.save(capturedKey)
                                    keyLoadFailed = false
                                }
                                savedMode = capturedMode.rawValue
                                savedEndpoint = capturedEndpoint
                                savedModel = capturedModel
                                savedFallbackToAI = capturedFallback
                                savedPreferRawFile = capturedPreferRaw
                                dismiss()
                            } catch { store.error = error.localizedDescription }
                        }
                    }.disabled(testing || loadingKey || saving)
                }
            }.task {
                mode = AssistantMode(rawValue: savedMode) ?? .onDevice; endpoint = savedEndpoint
                model = URL(string: savedEndpoint).map { AIChatRequest.resolvedModel(savedModel, endpoint: $0) } ?? savedModel
                fallbackToAI = savedFallbackToAI
                preferRawFile = savedPreferRawFile
                if mode == .onDevice { availability = AIService.availability }
                loadingKey = true
                do {
                    apiKey = try await APIKeyStore.read()
                    keyLoadFailed = false
                } catch {
                    keyLoadFailed = true
                    store.error = error.localizedDescription
                }
                loadingKey = false
            }.onChange(of: mode) { _, value in
                testTask?.cancel(); testResult = nil
                if value == .onDevice { availability = AIService.availability }
            }.onChange(of: scenePhase) { _, value in
                if value == .active && mode == .onDevice { availability = AIService.availability }
            }.onDisappear { testTask?.cancel() }
    }
    private func testOnDevice() {
        testing = true; testResult = nil
        availability = AIService.availability
        testTask = Task {
            do { testResult = try await AIService.testOnDevice() }
            catch { if !Task.isCancelled { testResult = error.localizedDescription } }
            availability = AIService.availability
            testing = false
        }
    }
}
