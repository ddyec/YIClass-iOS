import Foundation

public struct ScheduledLesson: Identifiable, Equatable, Sendable {
    public let course: Course
    public let start: Date
    public let end: Date
    public var id: String { "\(course.id)-\(start.timeIntervalSince1970)" }
}

public struct WidgetDaySchedule: Equatable, Sendable {
    public let day: Date
    public let lessons: [ScheduledLesson]
    public let isTomorrow: Bool
    public var emptyMessage: String { isTomorrow ? "明天没有课程" : "今天没有更多课程" }
}

public enum WidgetSchedule {
    /// Every widget removes a lesson at its actual end; no completion grace.
    public static func lockScreenLessons(_ lessons: [ScheduledLesson], at date: Date) -> [ScheduledLesson] {
        Array(lessons.filter { $0.end > date }.sorted {
            let left = $0.start <= date, right = $1.start <= date
            if left != right { return left }
            if $0.start != $1.start { return $0.start < $1.start }
            return $0.id < $1.id
        }.prefix(2))
    }
    public static func displayDay(profile: TimeProfile, at date: Date, calendar: Calendar = .current) -> Date {
        let today = calendar.startOfDay(for: date)
        let minutes = profile.periods.last?.end ?? 1439
        let cutoff = calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: today) ?? today
        return date >= cutoff ? (calendar.date(byAdding: .day, value: 1, to: today) ?? today) : today
    }
    public static func daySchedule(data: AppData, at date: Date, calendar: Calendar = .current) -> WidgetDaySchedule {
        let day = displayDay(profile: data.timeProfile, at: date, calendar: calendar)
        let selected = lessons(data: data, from: day, days: 1, calendar: calendar).filter { $0.end > date }
        return WidgetDaySchedule(day: day, lessons: selected, isTomorrow: !calendar.isDate(day, inSameDayAs: date))
    }
    public static func daySchedules(data: AppData, for dates: [Date], calendar: Calendar = .current) -> [WidgetDaySchedule] {
        daySchedules(data: data, for: dates, calendar: calendar, blocksForWeek: ScheduleEngine.blocks)
    }
    internal static func daySchedules(data: AppData, for dates: [Date], calendar: Calendar = .current,
                                      blocksForWeek: (Timetable, Int, Calendar) -> [CourseBlock]) -> [WidgetDaySchedule] {
        var cachedLessons: [Date: [ScheduledLesson]] = [:]
        var result: [WidgetDaySchedule] = []
        result.reserveCapacity(dates.count)
        for date in dates {
            let day = displayDay(profile: data.timeProfile, at: date, calendar: calendar)
            let dayLessons: [ScheduledLesson]
            if let cached = cachedLessons[day] {
                dayLessons = cached
            } else {
                let loaded = lessons(data: data, from: day, days: 1, calendar: calendar, blocksForWeek: blocksForWeek)
                cachedLessons[day] = loaded
                dayLessons = loaded
            }
            let selected = dayLessons.filter { $0.end > date }
            result.append(WidgetDaySchedule(day: day, lessons: selected, isTomorrow: !calendar.isDate(day, inSameDayAs: date)))
        }
        return result
    }
    public static func displayTimelineDates(data: AppData, from now: Date, until horizon: Date,
                                             calendar: Calendar = .current) -> [Date] {
        let all = lessons(data: data, from: now, days: 3, calendar: calendar)
        var dates = Set(lockScreenTimelineDates(lessons: all, from: now, until: horizon, calendar: calendar))
        // Add the configured day's end even when there are no evening courses.
        let minutes = data.timeProfile.periods.last?.end ?? 1439
        for offset in 0...2 {
            guard let day = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now)),
                  let cutoff = calendar.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: day),
                  cutoff > now, cutoff < horizon else { continue }
            dates.insert(cutoff)
        }
        return dates.sorted()
    }
    public static func remainingFraction(_ lesson: ScheduledLesson, at date: Date) -> Double {
        guard lesson.end > lesson.start else { return 0 }
        return min(1, max(0, lesson.end.timeIntervalSince(date) / lesson.end.timeIntervalSince(lesson.start)))
    }
    public static func lockScreenTimelineDates(lessons: [ScheduledLesson], from now: Date, until horizon: Date, calendar: Calendar = .current) -> [Date] {
        var dates: Set<Date> = [now]
        let midnight = calendar.startOfDay(for: horizon)
        if midnight > now && midnight < horizon { dates.insert(midnight) }
        for lesson in lessons {
            for date in [lesson.start.addingTimeInterval(-3600), lesson.start, lesson.end.addingTimeInterval(-3600), lesson.end] where date > now && date < horizon { dates.insert(date) }
            // Pre-render progress states; no background timer or reload polling.
            var tick = lesson.start.addingTimeInterval(5 * 60)
            while tick < min(lesson.end, horizon) {
                if tick > now { dates.insert(tick) }
                tick = tick.addingTimeInterval(5 * 60)
            }
        }
        return dates.sorted()
    }
    public static func lessons(data: AppData, from now: Date, days: Int = 14, calendar: Calendar = .current) -> [ScheduledLesson] {
        guard days > 0, let table = data.timetables.first(where: { $0.id == data.selectedID }),
              !table.courses.isEmpty else { return [] }
        let semesterMonday = ScheduleEngine.monday(of: table.startDate, calendar: calendar)
        let holidayDays = ScheduleEngine.holidayDays(for: table, calendar: calendar)
        return lessons(data: data, from: now, days: days, calendar: calendar) { table, week, calendar in
            ScheduleEngine.blocks(table: table, week: week, semesterMonday: semesterMonday,
                                  holidayDays: holidayDays, calendar: calendar)
        }
    }
    internal static func lessons(data: AppData, from now: Date, days: Int = 14, calendar: Calendar = .current,
                                 blocksForWeek: (Timetable, Int, Calendar) -> [CourseBlock]) -> [ScheduledLesson] {
        guard days > 0, let table = data.timetables.first(where: { $0.id == data.selectedID }),
              !table.courses.isEmpty else { return [] }
        let periodByNumber = Dictionary(data.timeProfile.periods.map { ($0.period, $0) }, uniquingKeysWith: { first, _ in first })
        let startDay = calendar.startOfDay(for: now)
        let semesterMonday = ScheduleEngine.monday(of: table.startDate, calendar: calendar)
        var weeklyBlocks: [Int: [Int: [CourseBlock]]] = [:]
        var result: [ScheduledLesson] = []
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
            result.append(contentsOf: dayLessons(blocks: dayBlocks, on: day, now: now,
                                                 periodByNumber: periodByNumber, calendar: calendar))
        }
        return result.sorted { $0.start == $1.start ? $0.course.name < $1.course.name : $0.start < $1.start }
    }
    internal static func dayLessons(blocks: [CourseBlock], on day: Date, now: Date,
                                    periodByNumber: [Int: PeriodTime], calendar: Calendar) -> [ScheduledLesson] {
        var result: [ScheduledLesson] = []
        result.reserveCapacity(blocks.count)
        for block in blocks {
            guard let first = periodByNumber[block.first],
                  let last = periodByNumber[block.last],
                  let start = calendar.date(bySettingHour: first.start / 60, minute: first.start % 60, second: 0, of: day),
                  let end = calendar.date(bySettingHour: last.end / 60, minute: last.end % 60, second: 0, of: day),
                  end > now else { continue }
            result.append(ScheduledLesson(course: block.course, start: start, end: end))
        }
        return result
    }
}
