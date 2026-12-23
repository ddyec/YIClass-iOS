import Foundation

public struct LessonReminder: Identifiable, Equatable, Sendable {
    public let id: String
    public let date: Date
    public let title: String
    public let body: String
    public let tableID: UUID
    public let courseID: UUID

    public init(id: String, date: Date, title: String, body: String, tableID: UUID, courseID: UUID) {
        self.id = id
        self.date = date
        self.title = title
        self.body = body
        self.tableID = tableID
        self.courseID = courseID
    }
}

public struct LessonReminderTriggerDate: Equatable, Sendable {
    public let year: Int?
    public let month: Int?
    public let day: Int?
    public let hour: Int?
    public let minute: Int?
    public let second: Int?
    public let timeZoneIdentifier: String?

    public init(year: Int?, month: Int?, day: Int?, hour: Int?, minute: Int?, second: Int?, timeZoneIdentifier: String?) {
        self.year = year
        self.month = month
        self.day = day
        self.hour = hour
        self.minute = minute
        self.second = second
        self.timeZoneIdentifier = timeZoneIdentifier
    }

    public init(dateComponents: DateComponents) {
        self.year = dateComponents.year
        self.month = dateComponents.month
        self.day = dateComponents.day
        self.hour = dateComponents.hour
        self.minute = dateComponents.minute
        self.second = dateComponents.second
        self.timeZoneIdentifier = dateComponents.timeZone?.identifier
    }

    public init(date: Date, calendar: Calendar = .current) {
        var components = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        components.timeZone = calendar.timeZone
        self.init(dateComponents: components)
    }
}

public struct LessonReminderSnapshot: Equatable, Sendable {
    public let id: String
    public let title: String
    public let body: String
    public let tableID: String?
    public let courseID: String?
    public let trigger: LessonReminderTriggerDate?

    public init(id: String, title: String, body: String, tableID: String?, courseID: String?, trigger: LessonReminderTriggerDate?) {
        self.id = id
        self.title = title
        self.body = body
        self.tableID = tableID
        self.courseID = courseID
        self.trigger = trigger
    }

    public init(reminder: LessonReminder, calendar: Calendar = .current) {
        self.id = reminder.id
        self.title = reminder.title
        self.body = reminder.body
        self.tableID = reminder.tableID.uuidString
        self.courseID = reminder.courseID.uuidString
        self.trigger = LessonReminderTriggerDate(date: reminder.date, calendar: calendar)
    }
}

public struct LessonReminderDiff: Equatable, Sendable {
    public let removeIdentifiers: [String]
    public let addReminders: [LessonReminder]
    public let unchangedIdentifiers: [String]

    public var isEmpty: Bool { removeIdentifiers.isEmpty && addReminders.isEmpty }

    public init(removeIdentifiers: [String], addReminders: [LessonReminder], unchangedIdentifiers: [String]) {
        self.removeIdentifiers = removeIdentifiers
        self.addReminders = addReminders
        self.unchangedIdentifiers = unchangedIdentifiers
    }
}

public enum LessonReminderPlanner {
    public static let identifierPrefix = "yiclass.lesson."
    public static func reminders(data: AppData, now: Date = Date(), leadMinutes: Int = 10,
                                 limit: Int = 60, calendar: Calendar = .current) -> [LessonReminder] {
        guard (0...60).contains(leadMinutes), limit > 0,
              let table = data.timetables.first(where: { $0.id == data.selectedID }),
              !table.courses.isEmpty else { return [] }
        let semesterMonday = ScheduleEngine.monday(of: table.startDate, calendar: calendar)
        let holidayDays = ScheduleEngine.holidayDays(for: table, calendar: calendar)
        return reminders(data: data, now: now, leadMinutes: leadMinutes, limit: limit, calendar: calendar) { table, week, calendar in
            ScheduleEngine.blocks(table: table, week: week, semesterMonday: semesterMonday,
                                  holidayDays: holidayDays, calendar: calendar)
        }
    }
    internal static func reminders(data: AppData, now: Date = Date(), leadMinutes: Int = 10,
                                   limit: Int = 60, calendar: Calendar = .current,
                                   blocksForWeek: (Timetable, Int, Calendar) -> [CourseBlock]) -> [LessonReminder] {
        guard (0...60).contains(leadMinutes), limit > 0,
              let table = data.timetables.first(where: { $0.id == data.selectedID }),
              !table.courses.isEmpty else { return [] }
        let maxCount = min(60, limit)
        let semesterMonday = ScheduleEngine.monday(of: table.startDate, calendar: calendar)
        let startDay = calendar.startOfDay(for: now)
        let end = calendar.date(byAdding: .day, value: table.totalWeeks * 7, to: semesterMonday) ?? now
        let days = max(1, min(800, (calendar.dateComponents([.day], from: startDay, to: end).day ?? 0) + 1))
        let periodByNumber = Dictionary(data.timeProfile.periods.map { ($0.period, $0) }, uniquingKeysWith: { first, _ in first })
        let leadInterval = Double(leadMinutes) * 60
        let titleSuffix = leadMinutes == 0 ? "开始上课" : "快上课了"
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar; formatter.timeZone = calendar.timeZone; formatter.dateFormat = "HH:mm"
        var weeklyBlocks: [Int: [Int: [CourseBlock]]] = [:]
        var seen = Set<String>()
        var reminders: [LessonReminder] = []
        reminders.reserveCapacity(maxCount)
        for offset in 0..<days {
            guard let day = calendar.date(byAdding: .day, value: offset, to: startDay) else { continue }
            let week = ScheduleEngine.week(on: day, semesterMonday: semesterMonday, calendar: calendar)
            if week < 1 { continue }
            if week > table.totalWeeks { break }
            let weekday = (calendar.component(.weekday, from: day) + 5) % 7 + 1
            let blocksByWeekday: [Int: [CourseBlock]]
            if let cached = weeklyBlocks[week] {
                blocksByWeekday = cached
            } else {
                let grouped = Dictionary(grouping: blocksForWeek(table, week, calendar), by: \.weekday)
                weeklyBlocks[week] = grouped
                blocksByWeekday = grouped
            }
            guard let dayBlocks = blocksByWeekday[weekday] else { continue }
            var dayLessons = WidgetSchedule.dayLessons(blocks: dayBlocks, on: day, now: now,
                                                       periodByNumber: periodByNumber, calendar: calendar)
            if dayLessons.count > 1 {
                dayLessons.sort { $0.start == $1.start ? $0.course.name < $1.course.name : $0.start < $1.start }
            }
            for lesson in dayLessons {
                let fire = lesson.start.addingTimeInterval(-leadInterval)
                guard fire > now else { continue }
                let id = identifierPrefix + "\(table.id).\(lesson.course.id).\(Int(lesson.start.timeIntervalSince1970))"
                guard seen.insert(id).inserted else { continue }
                let clock = formatter.string(from: lesson.start) + "–" + formatter.string(from: lesson.end)
                let body = clock + (lesson.course.location.isEmpty ? "" : " · " + lesson.course.location)
                reminders.append(LessonReminder(id: id, date: fire, title: lesson.course.name + titleSuffix,
                                                body: body, tableID: table.id, courseID: lesson.course.id))
                if reminders.count == maxCount { return reminders }
            }
        }
        return reminders
    }

    public static func diff(existing: [LessonReminderSnapshot], desired: [LessonReminder],
                            calendar: Calendar = .current) -> LessonReminderDiff {
        var existingByID: [String: LessonReminderSnapshot] = [:]
        var duplicateExistingIDs = Set<String>()
        var existingOrder: [String] = []
        for snapshot in existing where snapshot.id.hasPrefix(identifierPrefix) {
            if existingByID[snapshot.id] == nil {
                existingByID[snapshot.id] = snapshot
                existingOrder.append(snapshot.id)
            } else {
                duplicateExistingIDs.insert(snapshot.id)
            }
        }

        var desiredSnapshotsByID: [String: LessonReminderSnapshot] = [:]
        desiredSnapshotsByID.reserveCapacity(desired.count)
        for reminder in desired {
            desiredSnapshotsByID[reminder.id] = LessonReminderSnapshot(reminder: reminder, calendar: calendar)
        }

        var removeIdentifiers: [String] = []
        for id in existingOrder {
            if duplicateExistingIDs.contains(id) {
                removeIdentifiers.append(id)
                continue
            }
            guard let desiredSnapshot = desiredSnapshotsByID[id],
                  let currentSnapshot = existingByID[id],
                  currentSnapshot == desiredSnapshot else {
                removeIdentifiers.append(id)
                continue
            }
        }

        var addReminders: [LessonReminder] = []
        var unchangedIdentifiers: [String] = []
        for reminder in desired {
            if !duplicateExistingIDs.contains(reminder.id),
               let currentSnapshot = existingByID[reminder.id],
               let desiredSnapshot = desiredSnapshotsByID[reminder.id],
               currentSnapshot == desiredSnapshot {
                unchangedIdentifiers.append(reminder.id)
            } else {
                addReminders.append(reminder)
            }
        }

        return LessonReminderDiff(
            removeIdentifiers: removeIdentifiers,
            addReminders: addReminders,
            unchangedIdentifiers: unchangedIdentifiers
        )
    }
}

public enum LessonReminderSync {
    public static let defaultMaxConcurrency = 8

    public struct Result: Equatable, Sendable {
        public let diff: LessonReminderDiff
        public let addedCount: Int
        public let finalPendingCount: Int
        public let cancelled: Bool
        public let errorMessage: String?

        public init(diff: LessonReminderDiff, addedCount: Int, finalPendingCount: Int, cancelled: Bool, errorMessage: String?) {
            self.diff = diff
            self.addedCount = addedCount
            self.finalPendingCount = finalPendingCount
            self.cancelled = cancelled
            self.errorMessage = errorMessage
        }
    }

    private enum AddOutcome: Sendable {
        case success
        case cancelled
        case failed(String)
    }

    public static func apply(
        diff: LessonReminderDiff,
        maxConcurrency: Int = defaultMaxConcurrency,
        remove: @Sendable ([String]) async -> Void,
        add: @escaping @Sendable (LessonReminder) async throws -> Void
    ) async -> Result {
        guard !Task.isCancelled else {
            return Result(diff: diff, addedCount: 0, finalPendingCount: diff.unchangedIdentifiers.count, cancelled: true, errorMessage: nil)
        }
        if !diff.removeIdentifiers.isEmpty {
            await remove(diff.removeIdentifiers)
        }
        guard !Task.isCancelled else {
            return Result(diff: diff, addedCount: 0, finalPendingCount: diff.unchangedIdentifiers.count, cancelled: true, errorMessage: nil)
        }
        guard !diff.addReminders.isEmpty else {
            return Result(diff: diff, addedCount: 0, finalPendingCount: diff.unchangedIdentifiers.count, cancelled: false, errorMessage: nil)
        }

        let limit = max(1, maxConcurrency)
        var addedCount = 0
        var firstErrorMessage: String?
        var wasCancelled = false

        await withTaskGroup(of: AddOutcome.self) { group in
            var iterator = diff.addReminders.makeIterator()
            var inFlight = 0

            while inFlight < limit, !Task.isCancelled, let reminder = iterator.next() {
                inFlight += 1
                group.addTask {
                    do {
                        try Task.checkCancellation()
                        try await add(reminder)
                        return .success
                    } catch is CancellationError {
                        return .cancelled
                    } catch {
                        return .failed(error.localizedDescription)
                    }
                }
            }

            while let outcome = await group.next() {
                inFlight -= 1
                switch outcome {
                case .success:
                    addedCount += 1
                case .cancelled:
                    wasCancelled = true
                    group.cancelAll()
                case .failed(let message):
                    if firstErrorMessage == nil {
                        firstErrorMessage = message
                    }
                }
                if Task.isCancelled {
                    wasCancelled = true
                    group.cancelAll()
                }
                if !wasCancelled, firstErrorMessage == nil, let reminder = iterator.next() {
                    inFlight += 1
                    group.addTask {
                        do {
                            try Task.checkCancellation()
                            try await add(reminder)
                            return .success
                        } catch is CancellationError {
                            return .cancelled
                        } catch {
                            return .failed(error.localizedDescription)
                        }
                    }
                }
            }
        }

        if Task.isCancelled {
            wasCancelled = true
        }

        return Result(
            diff: diff,
            addedCount: addedCount,
            finalPendingCount: diff.unchangedIdentifiers.count + addedCount,
            cancelled: wasCancelled,
            errorMessage: wasCancelled ? nil : firstErrorMessage
        )
    }
}

public enum AppScenePhase: Sendable, Equatable {
    case active
    case inactive
    case background
}

public enum LaunchSyncAction: Sendable, Equatable {
    case none
    case initialLaunch
    case foregroundRefresh
}

public struct LaunchSyncCoordinator: Sendable {
    public private(set) var hasStartedLaunchSync = false
    public private(set) var hasEnteredBackground = false

    public init() {}

    public mutating func handleLaunchTask(loadFailed: Bool) -> LaunchSyncAction {
        guard !hasStartedLaunchSync else { return .none }
        hasStartedLaunchSync = true
        guard !loadFailed else { return .none }
        return .initialLaunch
    }

    public mutating func handleScenePhaseChange(_ phase: AppScenePhase, loadFailed: Bool) -> LaunchSyncAction {
        switch phase {
        case .background:
            if hasStartedLaunchSync {
                hasEnteredBackground = true
            }
            return .none
        case .inactive:
            return .none
        case .active:
            guard hasStartedLaunchSync, hasEnteredBackground else { return .none }
            hasEnteredBackground = false
            guard !loadFailed else { return .none }
            return .foregroundRefresh
        }
    }
}
