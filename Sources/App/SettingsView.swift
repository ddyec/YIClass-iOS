import SwiftUI
import UniformTypeIdentifiers
import UserNotifications
import YIClassCore

struct JSONDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw AppFailure("文件不可读。") }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

private struct AgendaImportSelection: Identifiable {
    let id = UUID()
    let document: DayAgendaDocument
    let expected: DayAgendaDocument
}

private struct ImportSelection: Identifiable { let id = UUID(); let preview: ImportPreview }

struct SettingsView: View {
    @Environment(AppStore.self) private var store
    @AppStorage("appearance") private var appearance = AppearanceMode.system.rawValue
    @State private var reminders = LessonReminderManager.shared
    @State private var wideLesson = LastLessonActivityManager.shared
    @Environment(\.openURL) private var openURL
    @State private var importing = false
    @State private var importingAgenda = false
    @State private var agendaSelection: AgendaImportSelection?
    @State private var reading = false
    @State private var aiImport = false
    @State private var exporting = false
    @State private var document = JSONDocument(data: Data())
    @State private var selection: ImportSelection?
    @State private var deleting = false
    @State private var importTask: Task<Void, Never>?
    @State private var importToken = UUID()
    @State private var exportTask: Task<Void, Never>?
    @State private var exportToken = UUID()
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("显示模式", selection: $appearance) {
                        ForEach(AppearanceMode.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    NavigationLink("自由配色") { ThemeSettingsView() }
                    NavigationLink("统一课节时间") { TimeSettingsView() }
                    NavigationLink("学期与课表设置") { SemesterSettingsView() }
                    NavigationLink { AISettingsView() } label: {
                        HStack { AssistantLogo(size: 20); Text("AI 模式与接口配置") }
                    }
                }
                Section("上课提醒") {
                    Toggle("提醒当前课表", isOn: Binding(get: { reminders.enabled }, set: { value in
                        Task { await reminders.setEnabled(value, data: store.data) }
                    })).disabled(reminders.requesting)
                    if reminders.enabled {
                        Picker("提醒时间", selection: Binding(get: { reminders.leadMinutes }, set: { reminders.setLeadMinutes($0, data: store.data) })) {
                            Text("上课时").tag(0)
                            ForEach([5, 10, 15, 30], id: \.self) { Text("提前 \($0) 分钟").tag($0) }
                        }
                        LabeledContent("已安排提醒", value: "\(reminders.pendingCount) 条")
                    }
                    if reminders.authorization == .denied {
                        Button("打开系统通知设置", systemImage: "bell.slash") {
                            if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
                        }
                    }
                    if let issue = reminders.issue { Text(issue).font(.footnote).foregroundStyle(.secondary) }
                }
                Section("导入与备份") {
                    Button { aiImport = true } label: {
                        HStack { AssistantLogo(size: 20); Text("AI 识别课表") }
                    }.accessibilityLabel("AI 识别课表")
                    Button("导入 JSON 课表", systemImage: "square.and.arrow.down") { importing = true }.disabled(reading)
                    Button("导出当前课表", systemImage: "square.and.arrow.up") {
                        exportCurrentTable()
                    }.disabled(exportTask != nil)
                }
                Section("日程与待办") {
                    ShareLink("导出日程 JSON", item: store.agendaURL)
                    Button("导入日程 JSON", systemImage: "square.and.arrow.down") { importingAgenda = true }.disabled(reading)
                    if let issue = store.agendaIssue { AgendaRecoveryPanel(issue: issue) }
                }
                if reading { ProgressView("正在读取课表…") }
                widgetSettings
                if store.undoData != nil {
                    Section { Button("撤销最近一次更改", systemImage: "arrow.uturn.backward") { store.perform { try store.undo() } } }
                }
                Section {
                    Button("删除当前课表", role: .destructive) { deleting = true }.disabled(store.data.timetables.count == 1)
                }
                Section("关于") {
                    Link("开源项目 · Apache 2.0", destination: URL(string: "https://github.com/ddyec/YIClass")!)
                }
            }.listSectionSpacing(.compact)
            .background { TabBarScrollConnection() }
            .navigationTitle("设置").navigationBarTitleDisplayMode(.inline)
            .background {
                DocumentImportPicker(isPresented: $importingAgenda, contentTypes: [.json]) { url in
                    if let url { importAgendaFile(url) }
                }.frame(width: 0, height: 0)
            }
            .sheet(item: $agendaSelection) { selection in
                NavigationStack {
                    Form {
                        LabeledContent("待办", value: "\(selection.document.todos.count) 项")
                        LabeledContent("时间安排", value: "\(selection.document.placements.count) 段")
                    }
                    .navigationTitle("导入日程").navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("取消") { agendaSelection = nil } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("替换日程") {
                                do { try store.replaceAgenda(selection.document, expected: selection.expected); agendaSelection = nil }
                                catch { store.error = error.localizedDescription }
                            }
                        }
                    }
                }.presentationDetents([.medium, .large])
            }

            .background {
                DocumentImportPicker(isPresented: $importing, contentTypes: [.json]) { url in
                    if let url { importChosenFile(url) }
                }.frame(width: 0, height: 0)
            }
            .fileExporter(isPresented: $exporting, document: document, contentType: .json, defaultFilename: "YIClass-课表") { result in
                if case .failure(let error) = result { store.error = error.localizedDescription }
            }
            .sheet(isPresented: $aiImport) { AssistantView(importMode: true) }
            .sheet(item: $selection) { ImportReviewView(preview: $0.preview) }
            .confirmationDialog("删除“\(store.table.name)”？", isPresented: $deleting, titleVisibility: .visible) {
                Button("删除课表", role: .destructive) { store.perform { try store.deleteTable(store.table.id) } }
            }
            .onDisappear { cancelTasks() }
        }
    }
    private var widgetSettings: some View {
        Section("小组件与实时活动") {
            Toggle("锁屏实时活动", isOn: Binding(get: { wideLesson.enabled }, set: {
                wideLesson.setEnabled($0, data: store.data)
            }))
            if wideLesson.enabled {
                Toggle("显示已安排的待办", isOn: Binding(get: { wideLesson.scheduledTasks }, set: { wideLesson.setScheduledTasks($0, data: store.data) }))
                Toggle("在灵动岛显示活动内容", isOn: Binding(get: { wideLesson.islandEnabled }, set: { wideLesson.setIslandEnabled($0, data: store.data) }))
            }
            NavigationLink {
                LiveActivityPreviewView()
            } label: {
                Label("实时活动样式测试", systemImage: "play.rectangle")
            }
            if let issue = wideLesson.issue {
                Text(issue).font(.footnote).foregroundStyle(.secondary)
            }
            Button("同步课表到小组件", systemImage: "arrow.triangle.2.circlepath") { store.syncWidgets(force: true) }
            if let date = store.widgetLastSync { LabeledContent("最近同步") { Text(date, style: .time) } }
            if let issue = store.widgetSyncIssue { Text(issue).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    private func cancelTasks() {
        importToken = UUID()
        importTask?.cancel()
        importTask = nil
        reading = false
        exportToken = UUID()
        exportTask?.cancel()
        exportTask = nil
    }

    private func exportCurrentTable() {
        guard exportTask == nil else { return }
        let table = store.table
        let profile = store.profile
        let token = UUID()
        exportToken = token
        exportTask = Task {
            defer {
                if exportToken == token {
                    exportTask = nil
                }
            }
            do {
                let data = try await TimetableTransfer.encodeAsync(table: table, profile: profile)
                try Task.checkCancellation()
                guard exportToken == token else { return }
                document = JSONDocument(data: data)
                exporting = true
            } catch is CancellationError {
            } catch {
                if exportToken == token {
                    store.error = error.localizedDescription
                }
            }
        }
    }

    private func importChosenFile(_ url: URL) {
        importTask?.cancel()
        let token = UUID()
        importToken = token
        reading = true
        importTask = Task {
            defer {
                if importToken == token {
                    reading = false
                    importTask = nil
                }
            }
            do {
                let file = try await DocumentFileReader.read(url, maximumBytes: 10_000_000)
                try Task.checkCancellation()
                let preview = try await TimetableTransfer.decodeAsync(file.data)
                try Task.checkCancellation()
                guard importToken == token else { return }
                selection = ImportSelection(preview: preview)
            } catch is CancellationError {
            } catch {
                if importToken == token {
                    store.error = error.localizedDescription
                }
            }
        }
    }

    private func importAgendaFile(_ url: URL) {
        importTask?.cancel()
        let expected = store.agenda
        let token = UUID()
        importToken = token
        reading = true
        importTask = Task {
            defer {
                if importToken == token {
                    reading = false
                    importTask = nil
                }
            }
            do {
                let file = try await DocumentFileReader.read(url, maximumBytes: 5_000_000)
                try Task.checkCancellation()
                let worker = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    let decoded = try JSONCoding.decode(DayAgendaDocument.self, from: file.data)
                    try decoded.validate()
                    try Task.checkCancellation()
                    return decoded
                }
                let decoded = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                guard importToken == token else { return }
                agendaSelection = AgendaImportSelection(document: decoded, expected: expected)
            } catch is CancellationError {
            } catch {
                if importToken == token {
                    store.error = "日程导入失败：" + error.localizedDescription
                }
            }
        }
    }

}

struct ImportReviewView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let preview: ImportPreview
    @State private var importName = ""
    @State private var startDate = Date()
    @State private var adoptTimes = false
    @State private var issue: String?
    @State private var cachedConflicts: [CourseConflict] = []
    var body: some View {
        NavigationStack {
            Form {
                Section("课表预览") {
                    TextField("课表名称", text: $importName)
                    DatePicker("开学日期", selection: $startDate, displayedComponents: .date)
                    LabeledContent("课程", value: "\(Set(preview.table.courses.map(\.name)).count) 门 · \(preview.table.courses.flatMap(\.schedules).count) 条安排")
                    LabeledContent("学期", value: "\(preview.table.totalWeeks) 周")
                    if let warning = preview.warning { Text(warning).font(.footnote).foregroundStyle(.secondary) }
                }
                if !cachedConflicts.isEmpty {
                    Section("课程冲突明细（\(cachedConflicts.count) 组）") {
                        ForEach(cachedConflicts) { conflict in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(conflict.title).font(.subheadline.weight(.medium)).foregroundStyle(.orange)
                                Text(conflict.detail).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if let profile = preview.suggestedProfile {
                    Section {
                        Toggle("采用文件内的课节时间", isOn: $adoptTimes)
                        if adoptTimes { ForEach(profile.periods) { Text("第 \($0.period) 节  \($0.label)").font(.footnote.monospacedDigit()) } }
                    }
                }
                Section("课程记录") {
                    ForEach(preview.table.courses) { course in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(course.name)
                            Text([course.location, course.teacher].filter { !$0.isEmpty }.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                            ForEach(course.schedules.indices, id: \.self) { index in
                                let schedule = course.schedules[index]
                                Text("\(weekdayNames[schedule.weekday - 1]) · \(schedule.periods.map(String.init).joined(separator: ",")) 节 · 第 \(schedule.weekPattern.map(String.init).joined(separator: ",")) 周").font(.caption).foregroundStyle(.secondary)
                            }
                            if let weeks = course.unscheduledWeeks { Text("未排时间 · 第 \(weeks.map(String.init).joined(separator: ",")) 周").font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            }
            .alert("无法导入", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
                Button("好", role: .cancel) { issue = nil }
            } message: { Text(issue ?? "") }
            .navigationTitle("确认导入").navigationBarTitleDisplayMode(.inline)
            .onAppear {
                importName = preview.table.name
                startDate = preview.table.startDate
                cachedConflicts = ScheduleEngine.conflicts(courses: preview.table.courses)
            }
            .onChange(of: preview.table.courses) { _, courses in
                cachedConflicts = ScheduleEngine.conflicts(courses: courses)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        do {
                            var confirmed = preview
                            confirmed.table.name = importName; confirmed.table.startDate = startDate
                            try store.importTable(confirmed, adoptTimes: adoptTimes); dismiss()
                        }
                        catch { issue = error.localizedDescription }
                    }
                }
            }
        }
    }
}

struct TimeSettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var draft = TimeProfile.standard
    @State private var duration = 45
    @State private var gap = 10
    @State private var issue: String?
    private let sessions = ["上午", "下午", "晚上"]
    var body: some View {
        Form {
            Section("每日课节 · 共 \(draft.periods.count) 节") {
                HStack {
                    ForEach(0..<3, id: \.self) { group in
                        Menu {
                            ForEach(0...12, id: \.self) { count in
                                Button("\(count) 节") { countBinding(group).wrappedValue = count }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Text("\(sessions[group]) \(draft.counts[group])")
                                Image(systemName: "chevron.up.chevron.down").font(.caption2)
                            }.frame(maxWidth: .infinity)
                        }.accessibilityLabel("\(sessions[group]) \(draft.counts[group]) 节")
                    }
                }
                HStack {
                    Picker("时长", selection: Binding(get: { duration }, set: { value in
                        change { try draft.setDuration(value) }; duration = draft.periods.first.map { $0.end - $0.start } ?? 45
                    })) { ForEach(Array(Set(Array(stride(from: 10, through: 120, by: 5)) + [duration])).sorted(), id: \.self) { Text("\($0) 分").tag($0) } }
                    Divider().frame(height: 24)
                    Picker("课间", selection: Binding(get: { gap }, set: { value in
                        change { try draft.setDuration(duration, gap: value) }; gap = typicalGap
                    })) { ForEach(Array(Set(Array(stride(from: 0, through: 60, by: 5)) + [gap])).sorted(), id: \.self) { Text("\($0) 分").tag($0) } }
                }.pickerStyle(.menu)
            }
            Section("课节时间") {
                ForEach(draft.periods.indices, id: \.self) { index in
                    HStack(spacing: 4) {
                        VStack(spacing: 1) {
                            Text("\(index + 1)").font(.subheadline.monospacedDigit())
                            if index == 0 || index == draft.counts[0] || index == draft.counts[0] + draft.counts[1] {
                                Text(sessionName(index)).font(.caption2)
                            }
                        }.foregroundStyle(.secondary).frame(width: 36)
                        DatePicker("第 \(index + 1) 节开始", selection: timeBinding(index, end: false), displayedComponents: .hourAndMinute).labelsHidden().frame(maxWidth: .infinity)
                        Text("–").foregroundStyle(.tertiary)
                        DatePicker("第 \(index + 1) 节结束", selection: timeBinding(index, end: true), displayedComponents: .hourAndMinute).labelsHidden().frame(maxWidth: .infinity)
                    }.frame(maxWidth: .infinity)
                        .listRowInsets(EdgeInsets(top: 2, leading: 12, bottom: 2, trailing: 12))
                }
            }
        }
        .environment(\.defaultMinListRowHeight, 44).listSectionSpacing(.compact)
        .navigationTitle("统一课节时间").navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    do { try store.updateProfile(draft); dismiss() } catch { issue = error.localizedDescription }
                }
            }
        }.onAppear { draft = store.profile; draft.sessionCounts = draft.counts; duration = draft.periods.first.map { $0.end - $0.start } ?? 45; gap = typicalGap }
        .alert("无法调整", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("好", role: .cancel) { issue = nil }
        } message: { Text(issue ?? "") }
    }
    private var typicalGap: Int {
        let boundaries = [draft.counts[0], draft.counts[0] + draft.counts[1]]
        guard let index = draft.periods.indices.dropFirst().first(where: { !boundaries.contains($0) }) else { return 10 }
        return max(0, draft.periods[index].start - draft.periods[index - 1].end)
    }
    private func sessionName(_ index: Int) -> String {
        index < draft.counts[0] ? "上午" : (index < draft.counts[0] + draft.counts[1] ? "下午" : "晚上")
    }
    private func change(_ operation: () throws -> Void) {
        do { try operation() } catch { issue = error.localizedDescription }
    }
    private func countBinding(_ group: Int) -> Binding<Int> {
        Binding(get: { draft.counts[group] }, set: { value in
            var counts = draft.counts; counts[group] = value
            change { try draft.resizeSessions(counts, duration: duration, gap: gap) }
        })
    }
    private func timeBinding(_ index: Int, end: Bool) -> Binding<Date> {
        Binding {
            let minutes = end ? draft.periods[index].end : draft.periods[index].start
            return Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: Date())!
        } set: { value in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: value)
            let minutes = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
            change { if end { try draft.moveEnd(index, to: minutes) } else { try draft.moveStart(index, to: minutes) } }
        }
    }
}

struct SemesterSettingsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var draft = Timetable()
    @State private var holiday = Date()
    var body: some View {
        Form {
            Section("学期") {
                TextField("课表名称", text: $draft.name)
                DatePicker("开学日期", selection: $draft.startDate, displayedComponents: .date)
                Stepper("共 \(draft.totalWeeks) 周", value: $draft.totalWeeks, in: 1...60)
                Toggle("周视图显示周末", isOn: $draft.showWeekend)
            }
            Section("停课日期") {
                DatePicker("选择日期", selection: $holiday, displayedComponents: .date)
                Button("添加停课日") {
                    if !draft.holidays.contains(where: { Calendar.current.isDate($0, inSameDayAs: holiday) }) {
                        draft.holidays.append(holiday); draft.holidays.sort()
                    }
                }
                ForEach(draft.holidays, id: \.self) { date in Text(date, format: .dateTime.year().month().day()) }
                    .onDelete { draft.holidays.remove(atOffsets: $0) }
            }
        }.navigationTitle("学期与课表").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { do { try store.updateTable(draft); dismiss() } catch { store.error = error.localizedDescription } }
                }
            }.onAppear { draft = store.table }
    }
}
