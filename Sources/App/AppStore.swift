import Foundation
import Observation
import WidgetKit
import YIClassCore

actor AppStorePersistence {
    struct LoadResult: Sendable {
        var data: AppData?
        var loadError: String?
        var archive: AssistantArchive?
        var historyIssue: String?
    }

    private let file: URL
    private var historyFile: URL { file.appendingPathExtension("history.json") }
    private var backup: URL { file.appendingPathExtension("backup") }
    private let widgetWriter: @Sendable (AppData) throws -> Void
    private var historyDamaged = false

    init(file: URL, widgetWriter: @escaping @Sendable (AppData) throws -> Void = { try SharedLibrary.write($0) }) {
        self.file = file
        self.widgetWriter = widgetWriter
    }

    func load() -> LoadResult {
        var result = LoadResult()
        do {
            if FileManager.default.fileExists(atPath: file.path) {
                let loaded = try JSONCoding.decoder().decode(AppData.self, from: Data(contentsOf: file))
                try loaded.validate(enforceMetadataBounds: false)
                result.data = loaded
            }
        } catch {
            result.loadError = "本地数据读取失败，原文件已保留。\(error.localizedDescription)"
        }
        if FileManager.default.fileExists(atPath: historyFile.path) {
            do {
                result.archive = try JSONCoding.decoder().decode(AssistantArchive.self, from: Data(contentsOf: historyFile))
                historyDamaged = false
            } catch {
                historyDamaged = true
                result.historyIssue = "历史记录读取失败，原文件将保留备份。"
            }
        }
        return result
    }

    func recoverBackup() throws -> AppData {
        let restored = try JSONCoding.decoder().decode(AppData.self, from: Data(contentsOf: backup))
        try restored.validate(enforceMetadataBounds: false)
        let preserved = file.deletingLastPathComponent().appending(path: "library-damaged-\(UUID()).json")
        try FileManager.default.copyItem(at: file, to: preserved)
        try JSONCoding.compactEncoder().encode(restored).write(to: file, options: [.atomic, .completeFileProtection])
        return restored
    }

    func writeLibrary(_ next: AppData, archive: AssistantArchive?) throws {
        let encoded = try JSONCoding.compactEncoder().encode(next)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: file.path) {
            try Data(contentsOf: file).write(to: backup, options: [.atomic, .completeFileProtection])
        }
        if let archive {
            try writeArchive(archive)
        }
        try encoded.write(to: file, options: [.atomic, .completeFileProtection])
    }

    func writeArchive(_ history: AssistantArchive) throws {
        try FileManager.default.createDirectory(at: historyFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        if historyDamaged {
            let preserved = historyFile.appendingPathExtension("damaged-\(UUID())")
            try FileManager.default.copyItem(at: historyFile, to: preserved)
            historyDamaged = false
        }
        try JSONCoding.compactEncoder().encode(history).write(to: historyFile, options: [.atomic, .completeFileProtection])
    }

    func writeWidgets(_ data: AppData) throws {
        try widgetWriter(data)
    }
}

@MainActor @Observable final class AppStore {
    private(set) var data = AppData.fresh()
    var error: String?
    private(set) var loadFailed = false
    private(set) var isLoaded = false
    private(set) var undoData: AppData?
    private let file: URL
    private let persistence: AppStorePersistence
    @ObservationIgnored private var pendingWork: Task<Void, Never>?
    @ObservationIgnored private var initialLoadTask: Task<Void, Never>?
    @ObservationIgnored private var workGeneration: UInt64 = 0
    @ObservationIgnored private var lastSyncedWidgetData: AppData?
    private(set) var archive = AssistantArchive()
    private(set) var historyIssue: String?
    var conversations: [ConversationRecord] { archive.conversations }
    var revisions: [LibraryRevision] { archive.revisions }
    var table: Timetable { data.timetables.first { $0.id == data.selectedID }! }
    var profile: TimeProfile { data.timeProfile }

    init(storageURL: URL? = nil, widgetWriter: (@Sendable (AppData) throws -> Void)? = nil) {
        let writer: @Sendable (AppData) throws -> Void = widgetWriter ?? { try SharedLibrary.write($0) }
        #if DEBUG
        if CommandLine.arguments.contains("--ui-testing-demo") {
            // Isolate UI fixtures from real user data; this branch is absent from Release builds.
            let demoFile = FileManager.default.temporaryDirectory.appending(path: "yi-ui-\(UUID()).json")
            file = demoFile
            persistence = AppStorePersistence(file: demoFile, widgetWriter: writer)
            let entries: [(String, String, Int, [Int], UInt32)] = [
                ("高等数学", "教学楼 A301", 1, [1, 2], 0xFF637EEA),
                ("大学英语", "外语楼 202", 2, [3, 4], 0xFF298F84),
                ("程序设计", "实验楼 B102", 3, [1, 2, 3], 0xFFB77938),
                ("线性代数", "教学楼 A206", 4, [5, 6], 0xFFAE65A3),
                ("体育", "田径场", 5, [7, 8], 0xFFD36D71),
                ("大学物理", "理学楼 108", 1, [5, 6], 0xFF658AAB),
                ("自习", "图书馆", 3, [7, 8], 0xFF298F84)
            ]
            let today = ScheduleEngine.monday(of: Date())
            let semesterStart = CommandLine.arguments.contains("--ui-testing-pdf") ? Calendar.current.date(byAdding: .day, value: -49, to: today)! : today
            let table = Timetable(name: "秋季学期", startDate: semesterStart, showWeekend: false,
                courses: entries.map { name, location, day, periods, color in
                    Course(name: name, location: location, color: color,
                        schedules: [CourseSchedule(weekday: day, periods: periods, weekPattern: Array(1...20))])
                })
            data = AppData(timetables: [table], selectedID: table.id)
            isLoaded = true
            return
        }
        #endif
        let resolvedFile = storageURL ?? URL.applicationSupportDirectory.appending(path: "YIClass", directoryHint: .isDirectory)
            .appending(path: "library.json")
        file = resolvedFile
        let actor = AppStorePersistence(file: resolvedFile, widgetWriter: writer)
        persistence = actor
        enqueue { [weak self] in
            let result = await actor.load()
            guard let self else { return }
            if let loadError = result.loadError {
                self.error = loadError
                self.loadFailed = true
            } else {
                if let loaded = result.data { self.data = loaded }
                self.loadFailed = false
            }
            if let loadedArchive = result.archive {
                self.archive = loadedArchive
                self.historyIssue = nil
            } else if let issue = result.historyIssue {
                self.historyIssue = issue
            }
            self.isLoaded = true
            if !self.loadFailed {
                await self.performWidgetWriteIfNeeded(self.data, force: false)
            }
        }
        initialLoadTask = pendingWork
    }

    func waitForInitialLoad() async {
        await initialLoadTask?.value
    }

    func waitForPendingWrites() async {
        while true {
            let generation = workGeneration
            guard let task = pendingWork else { return }
            await task.value
            if workGeneration == generation { return }
        }
    }

    private func enqueue(_ operation: @escaping @Sendable @MainActor () async -> Void) {
        workGeneration &+= 1
        let previous = pendingWork
        pendingWork = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }

    var damagedFile: URL { file }

    func recoverBackup() {
        guard isLoaded else { return }
        let actor = persistence
        enqueue { [weak self] in
            guard let self else { return }
            do {
                let restored = try await actor.recoverBackup()
                self.data = restored
                self.loadFailed = false
                self.error = nil
                #if os(iOS)
                LessonReminderManager.shared.refresh(data: restored)
                LastLessonActivityManager.shared.refresh(data: restored, reloadWidgets: false)
                #endif
                await self.performWidgetWriteIfNeeded(restored, force: true)
            } catch {
                self.error = "恢复失败：\(error.localizedDescription)"
            }
        }
    }

    private func commit(_ next: AppData, undoable: Bool = false, reason: String = "修改课表") throws {
        guard isLoaded else { throw AppFailure("正在加载本地数据，请稍后再试。") }
        guard !loadFailed else { throw AppFailure("请先恢复本地数据。") }
        try next.validate(enforceMetadataBounds: false)
        let previousData = data
        var archiveToPersist: AssistantArchive?
        if next.timetables != previousData.timetables || next.timeProfile != previousData.timeProfile {
            var history = archive
            history.revisions.insert(LibraryRevision(title: reason, data: previousData), at: 0)
            history.revisions = Array(history.revisions.prefix(30))
            archive = history
            historyIssue = nil
            archiveToPersist = history
        }
        undoData = undoable ? previousData : nil
        data = next
        #if os(iOS)
        LessonReminderManager.shared.refresh(data: next)
        LastLessonActivityManager.shared.refresh(data: next, reloadWidgets: false)
        #endif
        let actor = persistence
        let historySnapshot = archiveToPersist
        enqueue { [weak self] in
            do {
                try await actor.writeLibrary(next, archive: historySnapshot)
                await self?.performWidgetWriteIfNeeded(next, force: false)
            } catch {
                self?.error = error.localizedDescription
            }
        }
    }

    func saveConversation(id: UUID, messages: [ChatMessage], modelHistory: [ChatMessage], importing: Bool, importTable: Timetable?) throws {
        guard isLoaded else { throw AppFailure("正在加载本地数据，请稍后再试。") }
        func withoutImages(_ messages: [ChatMessage]) -> [ChatMessage] {
            messages.suffix(100).map { message in
                ChatMessage(role: message.role, content: message.content + (message.images.isEmpty ? "" : "\n[曾附原图，原图不存入历史，重新识图需再附图。]"))
            }
        }
        var history = archive
        history.conversations.removeAll { $0.id == id }
        let title = String((messages.first { $0.role == "user" }?.content ?? "对话").prefix(40))
        history.conversations.insert(ConversationRecord(id: id, title: title, date: Date(), messages: withoutImages(messages),
            modelHistory: withoutImages(modelHistory), importing: importing, importTable: importTable), at: 0)
        history.conversations = Array(history.conversations.prefix(20))
        archive = history
        historyIssue = nil
        let actor = persistence
        let historySnapshot = history
        enqueue { [weak self] in
            do {
                try await actor.writeArchive(historySnapshot)
            } catch {
                self?.historyIssue = error.localizedDescription
                self?.error = error.localizedDescription
            }
        }
    }

    func restoreRevision(_ id: UUID) throws {
        guard isLoaded else { throw AppFailure("正在加载本地数据，请稍后再试。") }
        guard let revision = archive.revisions.first(where: { $0.id == id }) else { throw AppFailure("恢复记录不存在。") }
        try commit(revision.data, undoable: true, reason: "恢复历史记录")
    }
    func syncWidgets(force: Bool = false, includeReminders: Bool = true) {
        guard isLoaded, !loadFailed else { return }
        let snapshot = data
        #if os(iOS)
        if includeReminders {
            LessonReminderManager.shared.refresh(data: snapshot)
        }
        LastLessonActivityManager.shared.refresh(data: snapshot, reloadWidgets: false)
        #endif
        if !force, lastSyncedWidgetData == snapshot { return }
        enqueue { [weak self] in
            await self?.performWidgetWriteIfNeeded(snapshot, force: force)
        }
    }

    private func performWidgetWriteIfNeeded(_ snapshot: AppData, force: Bool) async {
        guard !loadFailed else { return }
        if !force, lastSyncedWidgetData == snapshot { return }
        do {
            try await persistence.writeWidgets(snapshot)
            lastSyncedWidgetData = snapshot
            widgetSyncIssue = nil
            widgetLastSync = Date()
            WidgetCenter.shared.reloadAllTimelines()
        } catch {
            widgetSyncIssue = error.localizedDescription
            widgetLastSync = nil
        }
    }
    private(set) var widgetLastSync: Date?
    private(set) var widgetSyncIssue: String?
    func perform(_ operation: () throws -> Void) {
        do { try operation() } catch { self.error = error.localizedDescription }
    }
    func select(_ id: UUID) throws { var next = data; next.selectedID = id; try commit(next) }
    func create(name: String) throws {
        var next = data
        let created = table.emptyCopy(name: name)
        try created.validate(profile: next.timeProfile, enforceMetadataBounds: true)
        next.timetables.append(created); next.selectedID = created.id; try commit(next)
    }
    func deleteTable(_ id: UUID) throws {
        guard data.timetables.count > 1 else { throw AppFailure("请至少保留一份课表。") }
        var next = data; next.timetables.removeAll { $0.id == id }
        if next.selectedID == id { next.selectedID = next.timetables[0].id }
        try commit(next, undoable: true)
    }
    func updateTable(_ table: Timetable) throws {
        var next = data
        guard let index = next.timetables.firstIndex(where: { $0.id == table.id }) else { throw AppFailure("课表已删除。") }
        let existing = next.timetables[index]
        if table.name != existing.name {
            try Timetable.validateNameBounds(table.name)
        }
        let existingCourses = Dictionary(existing.courses.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for course in table.courses where existingCourses[course.id] != course {
            try course.validate(profile: next.timeProfile, totalWeeks: table.totalWeeks, enforceMetadataBounds: true)
        }
        next.timetables[index] = table; try commit(next)
    }
    func updateProfile(_ profile: TimeProfile) throws {
        try commit(data.replacingTimeProfile(profile), undoable: true, reason: "调整课节时间")
    }
    func saveCourse(_ course: Course, tableID: UUID) throws {
        guard table.id == tableID else { throw AppFailure("当前课表已切换，请重新打开课程。") }
        try course.validate(profile: profile, totalWeeks: table.totalWeeks, enforceMetadataBounds: true)
        var changed = table
        if let index = changed.courses.firstIndex(where: { $0.id == course.id }) { changed.courses[index] = course }
        else { changed.courses.append(course) }
        try updateTable(changed)
    }
    func deleteCourse(_ id: UUID) throws {
        var next = data
        let index = next.timetables.firstIndex { $0.id == table.id }!
        next.timetables[index].courses.removeAll { $0.id == id }; try commit(next, undoable: true)
    }
    func importTable(_ preview: ImportPreview, adoptTimes: Bool) throws {
        try commit(TimetableTransfer.applying(preview, to: data, adoptTimes: adoptTimes), undoable: true, reason: "导入课表")
    }
    func apply(_ plan: AssistantPlan, snapshot: PlanSnapshot) throws {
        try snapshot.check(current: table, profile: profile)
        let proposed = try plan.proposedTable(from: table, profile: profile)
        var next = data
        let index = next.timetables.firstIndex { $0.id == table.id }!
        next.timetables[index] = proposed
        try commit(next, undoable: true, reason: plan.title)
    }
    func undo() throws {
        guard let previous = undoData else { return }
        try commit(previous, reason: "撤销更改")
    }
}
