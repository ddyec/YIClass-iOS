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
    internal static func week(on date: Date, semesterMonday: Date, calendar: Calendar) -> Int {
        let days = calendar.dateComponents([.day], from: semesterMonday,
                                          to: calendar.startOfDay(for: date)).day ?? 0
        return Int(floor(Double(days) / 7)) + 1
    }
    public static func date(week: Int, weekday: Int, table: Timetable, calendar: Calendar = .current) -> Date {
        calendar.date(byAdding: .day, value: (week - 1) * 7 + weekday - 1,
                      to: monday(of: table.startDate, calendar: calendar))!
    }
    public static func blocks(table: Timetable, week: Int, calendar: Calendar = .current) -> [CourseBlock] {
        guard !table.courses.isEmpty else { return [] }
        let semesterMonday = monday(of: table.startDate, calendar: calendar)
        let holidayDays = Set(table.holidays.map { calendar.startOfDay(for: $0) })
        let weekOffset = (week - 1) * 7
        var isHoliday = [Bool](repeating: false, count: 8)
        var hasActiveDay = false
        for day in 1...7 {
            let dayDate = calendar.date(byAdding: .day, value: weekOffset + day - 1, to: semesterMonday)!
            let holiday = holidayDays.contains(calendar.startOfDay(for: dayDate))
            isHoliday[day] = holiday
            if !holiday { hasActiveDay = true }
        }
        guard hasActiveDay else { return [] }

        var blocks: [CourseBlock] = []
        for course in table.courses {
            var periodsByDay = [[Int]](repeating: [], count: 8)
            for schedule in course.schedules where (1...7).contains(schedule.weekday)
                && !isHoliday[schedule.weekday]
                && schedule.weekPattern.contains(week) {
                periodsByDay[schedule.weekday].append(contentsOf: schedule.periods)
            }
            for day in 1...7 where !periodsByDay[day].isEmpty {
                let periods = Set(periodsByDay[day]).sorted()
                var runStart = periods[0]
                var runEnd = periods[0]
                for period in periods.dropFirst() {
                    if runEnd + 1 == period {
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
    public static func conflictCount(courses: [Course]) -> Int {
        var count = 0
        for left in courses.indices {
            for right in courses.indices where right > left {
                if courses[left].schedules.contains(where: { a in
                    courses[right].schedules.contains { b in
                        a.weekday == b.weekday && !Set(a.periods).isDisjoint(with: b.periods)
                            && !Set(a.weekPattern).isDisjoint(with: b.weekPattern)
                    }
                }) { count += 1 }
            }
        }
        return count
    }
}
