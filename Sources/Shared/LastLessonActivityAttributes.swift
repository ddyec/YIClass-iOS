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
        let coveredWindows: [WideLessonWindow]

        init(coveredWindows: [WideLessonWindow] = []) {
            self.coveredWindows = coveredWindows
        }

        func covers(_ lesson: ScheduledLesson, tableID: UUID, at date: Date) -> Bool {
            coveredWindows.contains { $0.covers(lesson, tableID: tableID, at: date) }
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
        if !written { throw AppFailure("末课宽幅状态未能同步。") }
    }
    static func readNewestRecords(from files: [URL]) -> [Record] {
        let sorted = files.count <= 1 ? files : files
            .map { url in
                (url, (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
            }
            .sorted { $0.1 > $1.1 }
            .map(\.0)
        for file in sorted {
            guard let bytes = try? Data(contentsOf: file),
                  let records = try? JSONDecoder().decode([Record].self, from: bytes) else { continue }
            return records
        }
        return []
    }
    static func snapshot() -> Snapshot {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return Snapshot() }
        let activities = Activity<LastLessonActivityAttributes>.activities
            .filter { $0.activityState != .ended && $0.activityState != .dismissed }
            .map { (id: $0.id, window: $0.content.state.window) }
        guard !activities.isEmpty else { return Snapshot() }
        let files = SharedGroup.containers().map { $0.url.appendingPathComponent("wide-lesson.json") }
        let records = readNewestRecords(from: files)
        let covered = records.compactMap { record -> WideLessonWindow? in
            activities.contains { $0.id == record.activityID && $0.window == record.window } ? record.window : nil
        }
        return Snapshot(coveredWindows: covered)
    }
    static func covers(_ lesson: ScheduledLesson, tableID: UUID, at date: Date) -> Bool {
        snapshot().covers(lesson, tableID: tableID, at: date)
    }
}
#endif
