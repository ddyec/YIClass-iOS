import Foundation

public enum AssistantDateContext {
    public static func ledger(table: Timetable, profile: TimeProfile, text: String, now: Date,
                               calendar: Calendar = .current) -> String {
        var dates = Set<Date>()
        for offset in -1...7 { if let date = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now)) { dates.insert(date) } }
        let gregorian = DateFormatting.gregorianCalendar(from: calendar)
        let startYear = gregorian.component(.year, from: table.startDate)
        let nowYear = gregorian.component(.year, from: now)
        // Explicit dates may be earlier than today. Do not search only the next
        // two weeks when interpreting a historical make-up class notice.
        for match in text.matches(of: #/(?:(20\d{2})年)?(\d{1,2})月(\d{1,2})(?:日|号)?/#) {
            guard let month = Int(match.output.2), let day = Int(match.output.3) else { continue }
            let year: Int
            if let explicitText = match.output.1, let explicit = Int(explicitText) {
                year = explicit
            } else {
                // Prefer the year in which this month/day lies inside the
                // current semester, including semesters spanning New Year.
                year = [startYear, startYear + 1].first { value in
                    guard let date = DateFormatting.date(year: value, month: month, day: day, calendar: calendar) else { return false }
                    return (1...table.totalWeeks).contains(ScheduleEngine.week(on: date, table: table, calendar: calendar))
                } ?? nowYear
            }
            if let date = DateFormatting.date(year: year, month: month, day: day, calendar: calendar) { dates.insert(date) }
        }
        for match in text.matches(of: #/(20\d{2})-(\d{2})-(\d{2})/#) {
            guard let year = Int(match.output.1), let month = Int(match.output.2), let day = Int(match.output.3) else { continue }
            if let date = DateFormatting.date(year: year, month: month, day: day, calendar: calendar) { dates.insert(date) }
        }
        let weeks = (1...table.totalWeeks).map { week in
            "第\(week)周=\(DateFormatting.yearMonthDay(ScheduleEngine.date(week: week, weekday: 1, table: table, calendar: calendar), calendar: calendar))起"
        }.joined(separator: "；")
        let lines = dates.sorted().prefix(90).map { date -> String in
            let week = ScheduleEngine.week(on: date, table: table, calendar: calendar)
            let day = (calendar.component(.weekday, from: date) + 5) % 7 + 1
            var rows: [String] = []
            for course in table.courses {
                let periods = Set(course.schedules.filter { $0.weekday == day && $0.weekPattern.contains(week) }.flatMap(\.periods)).sorted()
                if !periods.isEmpty {
                    let clocks = periods.compactMap { period -> String? in
                        guard let value = profile.periods.first(where: { $0.period == period }) else { return nil }
                        return "\(PeriodTime.clock(value.start))–\(PeriodTime.clock(value.end))"
                    }.joined(separator: ",")
                    rows.append("\(course.name){id:\(course.id)}第\(periods.map(String.init).joined(separator: ","))节[\(clocks)] \(course.location)")
                }
            }
            let holiday = table.holidays.contains { calendar.isDate($0, inSameDayAs: date) }
            return "\(DateFormatting.yearMonthDay(date, calendar: calendar)) 第\(week)周/星期\(day)" + (holiday ? "【停课日，以下为原排课，当前不显示】" : "") + "：" + (rows.isEmpty ? "无固定排课" : rows.joined(separator: "；"))
        }
        return "学期周历（本地计算，周一为周起点）：\n\(weeks)\n相关日期全天原排课（包含下午和夜间；不含未排时间课程）：\n" + lines.joined(separator: "\n")
    }
}
