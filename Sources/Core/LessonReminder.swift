import Foundation

public struct LessonReminder: Identifiable, Sendable {
    public let id: String
    public let date: Date
    public let title: String
    public let body: String
    public let tableID: UUID
    public let courseID: UUID
}

public enum LessonReminderPlanner {
    public static let identifierPrefix = "yiclass.lesson."
    public static func reminders(data: AppData, now: Date = Date(), leadMinutes: Int = 10,
                                 limit: Int = 60, calendar: Calendar = .current) -> [LessonReminder] {
        reminders(data: data, now: now, leadMinutes: leadMinutes, limit: limit, calendar: calendar,
                  blocksForWeek: ScheduleEngine.blocks)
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
}
