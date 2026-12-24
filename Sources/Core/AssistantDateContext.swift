import Foundation

public enum AssistantDateContext {
    public static func ledger(table: Timetable, profile: TimeProfile, text: String, now: Date,
                               calendar: Calendar = .current) -> String {
        let calendar = DateFormatting.gregorianCalendar(from: calendar)
        let semesterMonday = ScheduleEngine.monday(of: table.startDate, calendar: calendar)
        let holidayDays = ScheduleEngine.holidayDays(for: table, calendar: calendar)
        let periodByNumber = Dictionary(uniqueKeysWithValues: profile.periods.map { ($0.period, $0) })
        let startDay = calendar.startOfDay(for: now)
        var dates = Set<Date>()
        for offset in -1...7 { if let date = calendar.date(byAdding: .day, value: offset, to: startDay) { dates.insert(date) } }
        // Explicit dates may be earlier than today. Do not search only the next
        // two weeks when interpreting a historical make-up class notice.
        let chineseDateRegex = #/(?:(20\d{2})年)?(\d{1,2})月(\d{1,2})(?:日|号)?/#
        let isoDateRegex = #/(20\d{2})-(\d{2})-(\d{2})/#
        let startYear = calendar.component(.year, from: table.startDate)
        let nowYear = calendar.component(.year, from: now)

        func addParsedDate(explicitYear: Int?, month: Int, day: Int) {
            let year: Int
            if let explicitYear {
                year = explicitYear
            } else {
                // Prefer the year in which this month/day lies inside the
                // current semester, including semesters spanning New Year.
                year = [startYear, startYear + 1].first { value in
                    guard let date = DateFormatting.date(year: value, month: month, day: day, calendar: calendar) else { return false }
                    return (1...table.totalWeeks).contains(ScheduleEngine.week(on: date, semesterMonday: semesterMonday, calendar: calendar))
                } ?? nowYear
            }
            if let date = DateFormatting.date(year: year, month: month, day: day, calendar: calendar) {
                dates.insert(date)
            }
        }

        for match in text.matches(of: chineseDateRegex) {
            let explicitYear = match.output.1.flatMap { Int($0) }
            guard let month = Int(match.output.2), let day = Int(match.output.3) else { continue }
            addParsedDate(explicitYear: explicitYear, month: month, day: day)
        }
        for match in text.matches(of: isoDateRegex) {
            guard let year = Int(match.output.1), let month = Int(match.output.2), let day = Int(match.output.3) else { continue }
            addParsedDate(explicitYear: year, month: month, day: day)
        }

        let weeks = (1...table.totalWeeks).map { week in
            let mondayDate = calendar.date(byAdding: .day, value: (week - 1) * 7, to: semesterMonday)!
            return "第\(week)周=\(DateFormatting.yearMonthDay(mondayDate, calendar: calendar))起"
        }.joined(separator: "；")
        let lines = dates.sorted().prefix(90).map { date -> String in
            let week = ScheduleEngine.week(on: date, semesterMonday: semesterMonday, calendar: calendar)
            let day = (calendar.component(.weekday, from: date) + 5) % 7 + 1
            var rows: [String] = []
            for course in table.courses {
                let periods = Set(course.schedules.filter { $0.weekday == day && $0.weekPattern.contains(week) }.flatMap(\.periods)).sorted()
                if !periods.isEmpty {
                    let clocks = periods.compactMap { period -> String? in
                        guard let value = periodByNumber[period] else { return nil }
                        return "\(PeriodTime.clock(value.start))–\(PeriodTime.clock(value.end))"
                    }.joined(separator: ",")
                    rows.append("\(course.name){id:\(course.id)}第\(periods.map(String.init).joined(separator: ","))节[\(clocks)] \(course.location)")
                }
            }
            let holiday = holidayDays.contains(calendar.startOfDay(for: date))
            return "\(DateFormatting.yearMonthDay(date, calendar: calendar)) 第\(week)周/星期\(day)" + (holiday ? "【停课日，以下为原排课，当前不显示】" : "") + "：" + (rows.isEmpty ? "无固定排课" : rows.joined(separator: "；"))
        }
        return "学期周历（本地计算，周一为周起点）：\n\(weeks)\n相关日期全天原排课（包含下午和夜间；不含未排时间课程）：\n" + lines.joined(separator: "\n")
    }
}
