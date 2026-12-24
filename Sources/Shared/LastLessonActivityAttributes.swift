#if os(iOS)
import ActivityKit
import Foundation
import YIClassCore

struct LastLessonActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let window: WideLessonWindow
        var following: [WideLessonWindow] = []
        var remainingCount = 1
        var referenceDate = Date()
        var tableName = ""
        var islandEnabled = true
        var lessons: [WideLessonWindow] { [window] + following }
    }
    let windowID: String
}

/// Only successful ActivityKit requests suppress the corresponding narrow card.
/// Resolve all accessible signing groups, just like the shared timetable.
enum WideLessonBridge {
    struct Record: Codable, Equatable, Sendable {
        let activityID: String
        let window: WideLessonWindow
    }
    struct Snapshot: Sendable {
        let activeWindows: [WideLessonWindow]

        func covers(_ lesson: ScheduledLesson, tableID: UUID, at date: Date) -> Bool {
            activeWindows.contains { $0.covers(lesson, tableID: tableID, at: date) }
        }
    }
    static func write(_ records: [Record]) throws {
        let bytes = try JSONEncoder().encode(records)
        var written = false
        for container in SharedGroup.containers() {
            do {
                try bytes.write(to: container.url.appendingPathComponent("wide-lesson.json"),
                    options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                written = true
            } catch { continue }
        }
        if !written { throw AppFailure("课程活动状态未能同步。") }
    }
    static func timelineDates(tableID: UUID, from now: Date, until horizon: Date) -> [Date] {
        Activity<LastLessonActivityAttributes>.activities
            .filter { $0.activityState != .ended && $0.activityState != .dismissed }
            .flatMap { activity -> [Date] in
                let window = activity.content.state.window
                guard window.tableID == tableID else { return [] }
                return [window.visibleFrom, window.end].filter { $0 > now && $0 < horizon }
            }
    }
    private static func readNewestRecords(from files: [URL]) -> [Record] {
        let sorted: [URL]
        if files.count <= 1 {
            sorted = files
        } else {
            sorted = files
                .map { url -> (url: URL, modified: Date) in
                    let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return (url, modified)
                }
                .sorted { $0.modified > $1.modified }
                .map(\.url)
        }
        for file in sorted {
            guard let bytes = try? Data(contentsOf: file),
                  let records = try? JSONDecoder().decode([Record].self, from: bytes) else { continue }
            return records
        }
        return []
    }
    static func snapshot() -> Snapshot {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return Snapshot(activeWindows: []) }
        let activeByID = Dictionary(
            Activity<LastLessonActivityAttributes>.activities
                .filter { $0.activityState != .ended && $0.activityState != .dismissed }
                .map { ($0.id, $0.content.state.window) },
            uniquingKeysWith: { first, _ in first }
        )
        guard !activeByID.isEmpty else { return Snapshot(activeWindows: []) }
        let files = SharedGroup.containers().map { $0.url.appendingPathComponent("wide-lesson.json") }
        let records = readNewestRecords(from: files)
        let matched = records.compactMap { record -> WideLessonWindow? in
            guard let activeWindow = activeByID[record.activityID], activeWindow == record.window else { return nil }
            return record.window
        }
        return Snapshot(activeWindows: matched)
    }
    static func covers(_ lesson: ScheduledLesson, tableID: UUID, at date: Date) -> Bool {
        snapshot().covers(lesson, tableID: tableID, at: date)
    }
}
#endif
