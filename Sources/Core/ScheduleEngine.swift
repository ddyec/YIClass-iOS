import Foundation

public struct CourseBlock: Identifiable, Equatable, Sendable {
    public var course: Course
    public var weekday: Int
    public var first: Int
    public var last: Int
    public var key: String
    public var id: String { key }
}

public enum ScheduleEngine {
    public static func monday(of date: Date, calendar: Calendar = .current) -> Date {
        let day = calendar.startOfDay(for: date)
        let offset = (calendar.component(.weekday, from: day) + 5) % 7
        return calendar.date(byAdding: .day, value: -offset, to: day)!
    }
    public static func week(on date: Date, table: Timetable, calendar: Calendar = .current) -> Int {
        week(on: date, semesterMonday: monday(of: table.startDate, calendar: calendar), calendar: calendar)
    }
    internal static func week(on date: Date, semesterMonday: Date, calendar: Calendar = .current) -> Int {
        let days = calendar.dateComponents([.day], from: semesterMonday, to: calendar.startOfDay(for: date)).day ?? 0
        return Int(floor(Double(days) / 7)) + 1
    }
    public static func date(week: Int, weekday: Int, table: Timetable, calendar: Calendar = .current) -> Date {
        calendar.date(byAdding: .day, value: (week - 1) * 7 + weekday - 1,
                      to: monday(of: table.startDate, calendar: calendar))!
    }
    internal static func holidayDays(for table: Timetable, calendar: Calendar = .current) -> Set<Date> {
        guard !table.holidays.isEmpty else { return [] }
        var days = Set<Date>()
        days.reserveCapacity(table.holidays.count)
        for holiday in table.holidays {
            days.insert(calendar.startOfDay(for: holiday))
        }
        return days
    }
    public static func blocks(table: Timetable, week: Int, calendar: Calendar = .current) -> [CourseBlock] {
        guard !table.courses.isEmpty else { return [] }
        let semesterMonday = monday(of: table.startDate, calendar: calendar)
        let holidayDays = holidayDays(for: table, calendar: calendar)
        return blocks(table: table, week: week, semesterMonday: semesterMonday, holidayDays: holidayDays, calendar: calendar)
    }
    internal static func blocks(table: Timetable, week: Int, semesterMonday: Date, holidayDays: Set<Date>, calendar: Calendar = .current) -> [CourseBlock] {
        guard !table.courses.isEmpty else { return [] }
        var isHoliday = [Bool](repeating: false, count: 8)
        var nonHolidayCount = 7
        if !holidayDays.isEmpty {
            let weekOffset = (week - 1) * 7
            for day in 1...7 {
                if let d = calendar.date(byAdding: .day, value: weekOffset + day - 1, to: semesterMonday),
                   holidayDays.contains(calendar.startOfDay(for: d)) {
                    isHoliday[day] = true
                    nonHolidayCount -= 1
                }
            }
            guard nonHolidayCount > 0 else { return [] }
        }
        var blocks: [CourseBlock] = []
        for course in table.courses {
            var periodsByDay = Array(repeating: [Int](), count: 8)
            var activeDays = 0
            for schedule in course.schedules {
                let day = schedule.weekday
                guard (1...7).contains(day), !isHoliday[day], schedule.weekPattern.contains(week) else { continue }
                if periodsByDay[day].isEmpty { activeDays += 1 }
                periodsByDay[day].append(contentsOf: schedule.periods)
            }
            guard activeDays > 0 else { continue }
            for day in 1...7 where !periodsByDay[day].isEmpty {
                let sortedPeriods = periodsByDay[day].sorted()
                var runStart = sortedPeriods[0]
                var runEnd = sortedPeriods[0]
                for period in sortedPeriods.dropFirst() {
                    if period == runEnd { continue }
                    if period == runEnd + 1 {
                        runEnd = period
                    } else {
                        blocks.append(CourseBlock(course: course, weekday: day, first: runStart, last: runEnd,
                            key: "\(course.id)-\(day)-\(runStart)"))
                        runStart = period
                        runEnd = period
                    }
                }
                blocks.append(CourseBlock(course: course, weekday: day, first: runStart, last: runEnd,
                    key: "\(course.id)-\(day)-\(runStart)"))
            }
        }
        return blocks.sorted { ($0.weekday, $0.first, $0.course.name) < ($1.weekday, $1.first, $1.course.name) }
    }
    /// Transitive overlap groups stay together; no conflicting course is hidden.
    public static func overlapGroups(_ blocks: [CourseBlock]) -> [[CourseBlock]] {
        var groups: [[CourseBlock]] = []
        for block in blocks.sorted(by: { $0.first < $1.first }) {
            if let group = groups.last, let end = group.map(\.last).max(), block.first <= end {
                groups[groups.count - 1].append(block)
            } else { groups.append([block]) }
        }
        return groups
    }
    public static func conflicts(courses: [Course]) -> [CourseConflict] {
        let count = courses.count
        guard count > 1 else { return [] }

        // Index (weekday, period, week) slots so non-colliding course pairs are never compared pairwise.
        struct PairKey: Hashable {
            let left: Int
            let right: Int
        }

        var slotOwners: [ConflictSlotKey: [Int]] = [:]
        var collidingPairs = Set<PairKey>()

        for courseIndex in 0..<count {
            let schedules = courses[courseIndex].schedules
            guard !schedules.isEmpty else { continue }
            var seenForCourse = Set<ConflictSlotKey>()
            for schedule in schedules {
                for period in schedule.periods {
                    for week in schedule.weekPattern {
                        let key = ConflictSlotKey(weekday: schedule.weekday, period: period, week: week)
                        guard seenForCourse.insert(key).inserted else { continue }
                        if let existing = slotOwners[key] {
                            for other in existing {
                                collidingPairs.insert(PairKey(left: other, right: courseIndex))
                            }
                            slotOwners[key]?.append(courseIndex)
                        } else {
                            slotOwners[key] = [courseIndex]
                        }
                    }
                }
            }
        }

        guard !collidingPairs.isEmpty else { return [] }
        let orderedPairs = collidingPairs.sorted { ($0.left, $0.right) < ($1.left, $1.right) }

        var result: [CourseConflict] = []
        result.reserveCapacity(orderedPairs.count)
        for pair in orderedPairs {
            if let conflict = makeConflict(between: courses[pair.left], and: courses[pair.right]) {
                result.append(conflict)
            }
        }
        return result
    }
    public static func conflicts(forCourseID courseID: UUID, in courses: [Course]) -> [CourseConflict] {
        let count = courses.count
        guard count > 1,
              let targetIndex = courses.firstIndex(where: { $0.id == courseID }) else { return [] }
        let targetCourse = courses[targetIndex]
        guard !targetCourse.schedules.isEmpty else { return [] }

        var targetSlots = Set<ConflictSlotKey>()
        var targetWeekdays = Set<Int>()
        for schedule in targetCourse.schedules {
            guard !schedule.periods.isEmpty, !schedule.weekPattern.isEmpty else { continue }
            targetWeekdays.insert(schedule.weekday)
            for period in schedule.periods {
                for week in schedule.weekPattern {
                    targetSlots.insert(ConflictSlotKey(weekday: schedule.weekday, period: period, week: week))
                }
            }
        }
        guard !targetSlots.isEmpty else { return [] }

        var result: [CourseConflict] = []
        for otherIndex in 0..<count where otherIndex != targetIndex {
            let otherSchedules = courses[otherIndex].schedules
            guard !otherSchedules.isEmpty else { continue }
            var collides = false
            outer: for schedule in otherSchedules {
                guard targetWeekdays.contains(schedule.weekday) else { continue }
                for period in schedule.periods {
                    for week in schedule.weekPattern {
                        if targetSlots.contains(ConflictSlotKey(weekday: schedule.weekday, period: period, week: week)) {
                            collides = true
                            break outer
                        }
                    }
                }
            }
            guard collides else { continue }
            let left = min(otherIndex, targetIndex)
            let right = max(otherIndex, targetIndex)
            if let conflict = makeConflict(between: courses[left], and: courses[right]) {
                result.append(conflict)
            }
        }
        return result
    }
    private static func makeConflict(between first: Course, and second: Course) -> CourseConflict? {
        // Group by (weekday, sorted overlapping periods) and union overlapping weeks so split week segments merge cleanly.
        var grouped: [ConflictPeriodKey: Set<Int>] = [:]
        for a in first.schedules {
            let aPeriods = Set(a.periods)
            let aWeeks = Set(a.weekPattern)
            for b in second.schedules where a.weekday == b.weekday {
                let overlapPeriods = aPeriods.intersection(b.periods).sorted()
                guard !overlapPeriods.isEmpty else { continue }
                let overlapWeeks = aWeeks.intersection(b.weekPattern)
                guard !overlapWeeks.isEmpty else { continue }
                grouped[ConflictPeriodKey(weekday: a.weekday, periods: overlapPeriods), default: []].formUnion(overlapWeeks)
            }
        }
        guard !grouped.isEmpty else { return nil }
        let slots = grouped
            .map { CourseConflictSlot(weekday: $0.key.weekday, periods: $0.key.periods, weeks: $0.value.sorted()) }
            .sorted { ($0.weekday, $0.periods.first ?? 0, $0.weeks.first ?? 0) < ($1.weekday, $1.periods.first ?? 0, $1.weeks.first ?? 0) }
        return CourseConflict(
            firstCourseID: first.id,
            firstCourseName: first.name,
            secondCourseID: second.id,
            secondCourseName: second.name,
            slots: slots
        )
    }
    public static func conflictCount(courses: [Course]) -> Int {
        conflicts(courses: courses).count
    }
}

private struct ConflictSlotKey: Hashable {
    let weekday: Int
    let period: Int
    let week: Int
}

private struct ConflictPeriodKey: Hashable {
    let weekday: Int
    let periods: [Int]
}

public struct CourseConflictSlot: Equatable, Hashable, Sendable {
    public var weekday: Int
    public var periods: [Int]
    public var weeks: [Int]
    public init(weekday: Int, periods: [Int], weeks: [Int]) {
        self.weekday = weekday; self.periods = periods; self.weeks = weeks
    }
    public var summary: String {
        let dayNames = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]
        let day = (1...7).contains(weekday) ? dayNames[weekday - 1] : "周\(weekday)"
        return "\(day) 第\(Self.formatRanges(periods))节（第\(Self.formatRanges(weeks))周）"
    }
    public static func formatRanges(_ values: [Int]) -> String {
        let sorted = Array(Set(values)).sorted()
        guard !sorted.isEmpty else { return "" }
        var parts: [String] = []
        var start = sorted[0]
        var end = sorted[0]
        for value in sorted.dropFirst() {
            if value == end + 1 {
                end = value
            } else {
                parts.append(start == end ? "\(start)" : "\(start)-\(end)")
                start = value
                end = value
            }
        }
        parts.append(start == end ? "\(start)" : "\(start)-\(end)")
        return parts.joined(separator: ",")
    }
}

public struct CourseConflict: Identifiable, Equatable, Sendable {
    public var firstCourseID: UUID
    public var firstCourseName: String
    public var secondCourseID: UUID
    public var secondCourseName: String
    public var slots: [CourseConflictSlot]
    public var id: String { "\(firstCourseID.uuidString)-\(secondCourseID.uuidString)" }
    public var title: String { "\(firstCourseName) × \(secondCourseName)" }
    public var detail: String { slots.map(\.summary).joined(separator: "；") }
}
