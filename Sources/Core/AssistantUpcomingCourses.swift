import Foundation

public struct UpcomingCourseLesson: Codable, Equatable, Sendable {
    public var courseID: UUID
    public var name: String
    public var start: Date
    public var end: Date
    public var location: String
}

public enum AssistantUpcomingCourses {
    /// Search the whole semester, including alternate weeks and changes already saved to the timetable.
    /// A class that has already started is not the next class.
    public static func nextLessonsByCourseID(
        table: Timetable,
        profile: TimeProfile,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [UUID: UpcomingCourseLesson] {
        nextLessonsByCourseID(table: table, profile: profile, now: now, calendar: calendar) { table, week, semesterMonday, holidayDays in
            ScheduleEngine.blocks(table: table, week: week, semesterMonday: semesterMonday, holidayDays: holidayDays, calendar: calendar)
        }
    }

    internal static func nextLessonsByCourseID(
        table: Timetable,
        profile: TimeProfile,
        now: Date = Date(),
        calendar: Calendar = .current,
        blocksForWeek: (Timetable, Int, Date, Set<Date>) -> [CourseBlock]
    ) -> [UUID: UpcomingCourseLesson] {
        guard !table.courses.isEmpty else { return [:] }
        let semesterStartDay = calendar.startOfDay(for: table.startDate)
        let semesterMonday = ScheduleEngine.monday(of: table.startDate, calendar: calendar)
        let firstWeek = max(1, ScheduleEngine.week(on: now, semesterMonday: semesterMonday, calendar: calendar))
        guard firstWeek <= table.totalWeeks else { return [:] }

        let remainingWeeks = firstWeek...table.totalWeeks
        var candidateCourseIDs = Set<UUID>()
        candidateCourseIDs.reserveCapacity(table.courses.count)
        for course in table.courses {
            if course.schedules.contains(where: {
                (1...7).contains($0.weekday)
                    && !$0.periods.isEmpty
                    && $0.weekPattern.contains(where: { remainingWeeks.contains($0) })
            }) {
                candidateCourseIDs.insert(course.id)
            }
        }
        guard !candidateCourseIDs.isEmpty else { return [:] }

        let holidayDays = ScheduleEngine.holidayDays(for: table, calendar: calendar)
        let periodByNumber = Dictionary(profile.periods.map { ($0.period, $0) }, uniquingKeysWith: { first, _ in first })
        var next: [UUID: UpcomingCourseLesson] = [:]
        next.reserveCapacity(candidateCourseIDs.count)

        for week in remainingWeeks {
            let weekOffset = (week - 1) * 7
            for block in blocksForWeek(table, week, semesterMonday, holidayDays) {
                guard let day = calendar.date(byAdding: .day, value: weekOffset + block.weekday - 1, to: semesterMonday),
                      day >= semesterStartDay,
                      let first = periodByNumber[block.first],
                      let last = periodByNumber[block.last],
                      let start = calendar.date(bySettingHour: first.start / 60, minute: first.start % 60, second: 0, of: day),
                      let end = calendar.date(bySettingHour: last.end / 60, minute: last.end % 60, second: 0, of: day),
                      start > now else { continue }
                if let existing = next[block.course.id], existing.start <= start { continue }
                next[block.course.id] = UpcomingCourseLesson(
                    courseID: block.course.id,
                    name: block.course.name,
                    start: start,
                    end: end,
                    location: block.course.location
                )
            }
            if next.count == candidateCourseIDs.count { break }
        }
        return next
    }

    public static func nextLessons(table: Timetable, profile: TimeProfile, now: Date = Date(),
                                   calendar: Calendar = .current) -> [UpcomingCourseLesson] {
        nextLessonsByCourseID(table: table, profile: profile, now: now, calendar: calendar)
            .values
            .sorted { $0.start == $1.start ? $0.courseID.uuidString < $1.courseID.uuidString : $0.start < $1.start }
    }

    public static func ledger(table: Timetable, profile: TimeProfile, now: Date, calendar: Calendar) -> String {
        let lessonsByCourseID = nextLessonsByCourseID(table: table, profile: profile, now: now, calendar: calendar)
        let formatter = ISO8601DateFormatter(); formatter.timeZone = calendar.timeZone
        let lines = table.courses.map { course in
            if let next = lessonsByCourseID[course.id] {
                return "\(course.name){id:\(course.id)} 下一次：\(formatter.string(from: next.start))–\(formatter.string(from: next.end)) \(next.location)"
            }
            return "\(course.name){id:\(course.id)}：本学期无后续已排课程（可能未排时间或已结束），不能推测下次日期。"
        }
        return "各课程下一次实际开课（本地计算；排除停课、已开始及已结束课程，覆盖本学期全部后续周次）：\n" + lines.joined(separator: "\n")
    }
}
