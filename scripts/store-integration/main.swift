import Foundation
import YIClassCore
import UniformTypeIdentifiers

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); value += 1; lock.unlock() }
    func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
}

@main struct StoreCheck {
    @MainActor static func main() async throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP1sAAAAASUVORK5CYII=")!
        let attachment = try await ImageAttachment.read(png)
        precondition(attachment.data == png && attachment.mimeType == "image/png")
        precondition(ImageAttachment.plainText("[x=0.1 y=0.2 w=0.3 h=0.4] 关于调课的通知") == "关于调课的通知")
        print("PASS: original PNG is preserved byte-for-byte and OCR coordinates stay out of display text")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yi-store-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pdfBytes = try Data(contentsOf: URL(fileURLWithPath: "Tests/Fixtures/timetable-grid.pdf"))
        let providerCopy = directory.appendingPathComponent("provider-document.bin")
        try pdfBytes.write(to: providerCopy)
        let imported = try await DocumentFileReader.read(providerCopy, maximumBytes: 20_000_000)
        precondition(imported.data == pdfBytes && imported.type == .pdf)
        do { _ = try await DocumentFileReader.read(providerCopy, maximumBytes: 10); fatalError("Oversize file accepted") }
        catch is AppFailure { }
        let empty = directory.appendingPathComponent("empty.pdf")
        try Data().write(to: empty)
        do { _ = try await DocumentFileReader.read(empty, maximumBytes: 20_000_000); fatalError("Empty file accepted") }
        catch is AppFailure { }
        print("PASS: coordinated document read preserves PDF bytes, detects PDF with generic extension, rejects empty and oversized files")
        let file = directory.appendingPathComponent("library.json")
        let store = AppStore(storageURL: file)
        let english = Course(name: "英语", location: "", teacher: "", schedules: [CourseSchedule(weekday: 4, periods: [1,2], weekPattern: [7,8,9])])
        try store.saveCourse(english, tableID: store.table.id)
        var profile = store.profile; try profile.moveStart(0, to: 510)
        try store.updateProfile(profile)
        let snapshot = PlanSnapshot(table: store.table, profile: store.profile)
        let response: [String: Any] = ["message": "已取消今天这次英语课", "applyDirectly": true, "questions": [],
            "plans": [["title": "取消今天", "explanation": "保留其他周", "courses": [["id": english.id.uuidString,
                "name": "英语", "location": "", "teacher": "", "schedules": [["weekday": 4, "periods": [1,2], "weekPattern": [7,9]]]]]]]]
        let json = try JSONSerialization.data(withJSONObject: response)
        let reply = try AssistantReply.parse(String(decoding: json, as: UTF8.self), table: store.table, profile: store.profile)
        precondition(reply.applyDirectly == true)
        try store.apply(reply.plans[0], snapshot: snapshot)
        let saved = try JSONCoding.decoder().decode(AppData.self, from: Data(contentsOf: file))
        let course = saved.timetables.first { $0.id == saved.selectedID }!.courses[0]
        precondition(course.id == english.id && course.location.isEmpty && course.schedules[0].weekPattern == [7,9])
        precondition(saved.timeProfile == profile)
        let reopened = AppStore(storageURL: file)
        precondition(!reopened.loadFailed && reopened.data == saved)
        try store.undo()
        let undone = try JSONCoding.decoder().decode(AppData.self, from: Data(contentsOf: file))
        precondition(undone.timetables[0].courses[0].schedules[0].weekPattern == [7,8,9])
        precondition(undone.timeProfile == profile)
        let currentBytes = try Data(contentsOf: file)
        do { try store.apply(reply.plans[0], snapshot: PlanSnapshot(table: Timetable(), profile: .standard)); fatalError("Stale plan was accepted") }
        catch is AppFailure { }
        let afterRejectedEdit = try Data(contentsOf: file)
        precondition(afterRejectedEdit == currentBytes)
        let profileXML = try PropertyListSerialization.data(fromPropertyList: ["Entitlements": ["com.apple.security.application-groups": ["group.signer.shared", "group.signer.extra", "group.*", "group.signer.shared"]]], format: .xml, options: 0)
        let signedProfile = Data([0x30, 0x82, 0x00, 0x00]) + profileXML + Data([0x00, 0xFF])
        let discovered = SharedGroup.candidates(configured: "group.com.ddyec.YIClassNative", profile: signedProfile)
        precondition(discovered == ["group.com.ddyec.YIClassNative", "group.signer.extra", "group.signer.shared"])
        precondition(SharedGroup.candidates(configured: "$(UNEXPANDED)", profile: Data("bad profile".utf8)) == [SharedGroup.defaultIdentifier])
        precondition(SharedGroup.candidates(configured: nil, profile: nil) == [SharedGroup.defaultIdentifier])
        let profileLoads = AtomicCounter()
        let containerLookups = AtomicCounter()
        let containerCache = SharedGroup.ContainerCache {
            SharedGroup.resolveContainers(
                configured: "group.com.ddyec.YIClassNative",
                loadProfile: {
                    profileLoads.increment()
                    return signedProfile
                },
                containerURL: { identifier in
                    containerLookups.increment()
                    return directory.appendingPathComponent(identifier)
                }
            )
        }
        let firstContainers = containerCache.containers()
        for _ in 0..<10 {
            let repeated = containerCache.containers()
            precondition(repeated.map(\.identifier) == firstContainers.map(\.identifier))
            precondition(repeated.map(\.url) == firstContainers.map(\.url))
        }
        precondition(profileLoads.get() == 1, "SharedGroup re-parsed embedded.mobileprovision \(profileLoads.get()) times")
        precondition(containerLookups.get() == discovered.count, "SharedGroup re-queried container URLs \(containerLookups.get()) times")
        print("PASS: legacy provisioned App Group discovery extracts signer-replaced groups, deduplicates candidates, rejects wildcards, tolerates missing/malformed profiles, and caches containers once per process")
        let sharedFile = directory.appendingPathComponent("widget-library.json")
        if case .success = SharedLibrary.readResult(from: nil) { fatalError("Missing group was accepted") }
        if case .success = SharedLibrary.readResult(from: sharedFile) { fatalError("Missing snapshot was accepted") }
        try Data("broken".utf8).write(to: sharedFile)
        if case .success = SharedLibrary.readResult(from: sharedFile) { fatalError("Corrupt snapshot was accepted") }
        try SharedLibrary.write(store.data, to: sharedFile)
        let widgetData = try SharedLibrary.readResult(from: sharedFile).get()
        precondition(widgetData == undone) // Compare persisted data; JSON date precision is lower than in-memory Date.
        precondition(widgetData.selectedID == store.table.id && widgetData.timeProfile == profile)
        var primaryReadCount = 0
        let singleReadResult = SharedLibrary.readResult(candidates: [sharedFile]) { file in
            primaryReadCount += 1
            return SharedLibrary.readResult(from: file)
        }
        precondition(primaryReadCount == 1, "SharedLibrary.readResult read primary file \(primaryReadCount) times instead of 1")
        precondition((try? singleReadResult.get()) == undone)
        let corruptNewerFile = directory.appendingPathComponent("widget-library-corrupt.json")
        try Data("corrupt".utf8).write(to: corruptNewerFile)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: corruptNewerFile.path)
        var fallbackReadFiles: [URL?] = []
        let fallbackResult = SharedLibrary.readResult(candidates: [sharedFile, corruptNewerFile]) { file in
            fallbackReadFiles.append(file)
            return SharedLibrary.readResult(from: file)
        }
        precondition(fallbackReadFiles == [corruptNewerFile, sharedFile], "Unexpected candidate inspection order: \(fallbackReadFiles)")
        precondition((try? fallbackResult.get()) == undone)
        if case .failure(let emptyError) = SharedLibrary.readResult(candidates: []) {
            precondition(emptyError.message == "小组件共享权限不可用，请检查重签时的 App Group。")
        } else { fatalError("Empty candidate list succeeded") }
        let missingFile = directory.appendingPathComponent("missing-widget-library.json")
        if case .failure(let missingError) = SharedLibrary.readResult(candidates: [missingFile]) {
            precondition(missingError.message == "尚未同步课表，请打开应用并在设置中同步小组件。")
        } else { fatalError("Missing candidate file succeeded") }
        if case .failure(let corruptError) = SharedLibrary.readResult(candidates: [corruptNewerFile]) {
            precondition(corruptError.message == "共享课表读取失败，请解锁并打开应用重新同步。")
        } else { fatalError("Corrupt candidate file succeeded") }
        var benchmarkCalendar = Calendar(identifier: .gregorian)
        benchmarkCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let benchMonday = benchmarkCalendar.date(from: DateComponents(year: 2026, month: 9, day: 7))!
        let benchNow = benchmarkCalendar.date(bySettingHour: 7, minute: 30, second: 0, of: benchMonday)!
        let benchHorizon = benchmarkCalendar.date(byAdding: .day, value: 1, to: benchNow)!
        let benchCourse = Course(name: "高等数学", location: "理教101", teacher: "张老师",
                                 schedules: [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1])])
        let benchTable = Timetable(startDate: benchMonday, courses: [benchCourse])
        let benchData = AppData(timetables: [benchTable], selectedID: benchTable.id)
        let benchFile = directory.appendingPathComponent("bench-widget-library.json")
        try SharedLibrary.write(benchData, to: benchFile)
        var benchDates = WidgetSchedule.displayTimelineDates(data: benchData, from: benchNow, until: benchHorizon, calendar: benchmarkCalendar)
        let benchWindows = WideLessonPlanner.windows(data: benchData, at: benchNow, calendar: benchmarkCalendar)
        benchDates += benchWindows.flatMap { [$0.visibleFrom, $0.end] }.filter { $0 > benchNow && $0 < benchHorizon }
        benchDates = Array(Set(benchDates)).sorted()
        precondition(benchDates.count >= 20, "Expected 5-minute progress ticks across the 24-hour horizon")
        var hoistedReads = 0
        let hoistedStart = Date()
        let hoistedData = try SharedLibrary.readResult(candidates: [benchFile]) { file in
            hoistedReads += 1
            return SharedLibrary.readResult(from: file)
        }.get()
        var hoistedCovered = 0
        for date in benchDates {
            let schedule = WidgetSchedule.daySchedule(data: hoistedData, at: date, calendar: benchmarkCalendar)
            if schedule.lessons.count == 1, benchWindows.contains(where: { $0.covers(schedule.lessons[0], tableID: hoistedData.selectedID, at: date) }) {
                hoistedCovered += 1
            }
        }
        let hoistedMs = Date().timeIntervalSince(hoistedStart) * 1000
        precondition(hoistedReads == 1 && hoistedCovered > 0)
        print("PASS: production widget snapshot write/read preserves selected timetable and global times; single-read candidate inspection, error messages, and hoisted 24h timeline (\(benchDates.count) entries, \(hoistedReads) file read, \(String(format: "%.2f", hoistedMs)) ms) verified")
        let conversationID = UUID()
        try store.saveConversation(id: conversationID,
            messages: [ChatMessage(role: "user", content: "按通知调课", images: [attachment])],
            modelHistory: [ChatMessage(role: "user", content: "原排9月28日调整至10月18日", images: [attachment])], importing: false, importTable: nil)
        let reopenedHistory = AppStore(storageURL: file)
        precondition(reopenedHistory.conversations.first?.id == conversationID)
        precondition(reopenedHistory.conversations.first?.messages.first?.images.isEmpty == true)
        precondition(reopenedHistory.conversations.first?.modelHistory.first?.content.contains("10月18日") == true)
        let beforeFirstEdit = reopenedHistory.revisions.last!
        try reopenedHistory.restoreRevision(beforeFirstEdit.id)
        let restoredHistory = AppStore(storageURL: file)
        precondition(restoredHistory.table.courses.isEmpty)
        precondition(restoredHistory.revisions.first?.title == "恢复历史记录")
        try restoredHistory.restoreRevision(restoredHistory.revisions.first!.id)
        let recoveredHistory = AppStore(storageURL: file)
        precondition(recoveredHistory.table.courses.first?.name == "英语" && recoveredHistory.profile == profile)
        precondition(recoveredHistory.conversations.first?.id == conversationID)
        print("PASS: conversations persist across reopen without original image storage; historical restore preserves current state and can be reversed after restart")
        print("PASS: actual AppStore direct AI edit → atomic library.json save → reopen → undo → stale edit rejected without file mutation; empty location and global time preserved")
    }
}
