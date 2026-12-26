import Foundation

/// Wire format also accepts Flutter 2.x exports; their numeric IDs are never reused.
public struct CourseTransfer: Codable, Sendable {
    public var id: UUID?
    public var name: String
    public var location: String?
    public var teacher: String?
    public var color: UInt32?
    public var schedules: [CourseSchedule]
    public var unscheduledWeeks: [Int]?
    public init(course: Course) {
        id = course.id; name = course.name; location = course.location; teacher = course.teacher
        color = course.color; schedules = course.schedules; unscheduledWeeks = course.unscheduledWeeks
    }
    public func materialize() -> Course {
        Course(id: id ?? UUID(), name: name, location: location ?? "", teacher: teacher ?? "",
               color: color ?? Course.suggestedColor(for: name), schedules: schedules, unscheduledWeeks: unscheduledWeeks)
    }
}

public struct ImportPreview: Sendable {
    public var table: Timetable
    public var suggestedProfile: TimeProfile?
    public var warning: String?
    public init(table: Timetable, suggestedProfile: TimeProfile? = nil, warning: String? = nil) {
        self.table = table; self.suggestedProfile = suggestedProfile; self.warning = warning
    }
}

public enum TimetableTransfer {
    private struct Settings: Codable {
        var startDate: String?
        var totalWeeks: Int?
        var showWeekend: Bool?
        var holidays: [String]?
    }
    private struct Envelope: Codable {
        var version: String?
        var name: String
        var settings: Settings?
        var timeProfile: TimeProfile?
        var courses: [CourseTransfer]
    }
    public static func decode(_ data: Data, calendar: Calendar = .current) throws -> ImportPreview {
        guard data.count <= 10_000_000 else { throw AppFailure("文件过大，请选择 10 MB 以下的课表。") }
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        if let profile = envelope.timeProfile { try profile.validate() }
        let settings = envelope.settings
        let startDate: Date
        if let value = settings?.startDate {
            guard let parsed = parseDate(value, calendar: calendar) else { throw AppFailure("课表开学日期格式无效。") }
            startDate = parsed
        } else {
            startDate = Date()
        }
        var holidays: [Date] = []
        if let rawHolidays = settings?.holidays {
            guard rawHolidays.count <= Timetable.maxHolidays else {
                throw AppFailure("停课日期过多，最多支持 \(Timetable.maxHolidays) 天。")
            }
            holidays.reserveCapacity(rawHolidays.count)
            var seenHolidayDays = Set<Date>()
            seenHolidayDays.reserveCapacity(rawHolidays.count)
            for value in rawHolidays {
                guard let parsed = parseDate(value, calendar: calendar) else { throw AppFailure("停课日期格式无效。") }
                let day = calendar.startOfDay(for: parsed)
                if seenHolidayDays.insert(day).inserted {
                    holidays.append(parsed)
                }
            }
        }
        let rawScheduleCount = envelope.courses.reduce(0) { $0 + $1.schedules.count }
        guard rawScheduleCount <= Timetable.maxTotalSchedules else {
            throw AppFailure("课表排课条目过多，最多支持 \(Timetable.maxTotalSchedules) 条排课。")
        }
        let courses = envelope.courses.map { transfer -> Course in
            var course = transfer.materialize()
            course.schedules = deduplicatedSchedules(course.schedules)
            return course
        }
        let table = Timetable(name: envelope.name,
            startDate: startDate,
            totalWeeks: settings?.totalWeeks ?? 20, showWeekend: settings?.showWeekend ?? true,
            holidays: holidays,
            courses: courses)
        let structuralProfile = TimeProfile(periods: (1...20).map {
            PeriodTime(period: $0, start: ($0 - 1) * 60, end: ($0 - 1) * 60 + 45)
        })
        try table.validate(profile: envelope.timeProfile ?? structuralProfile)
        return ImportPreview(table: table, suggestedProfile: envelope.timeProfile,
            warning: envelope.timeProfile == nil
                ? "此文件未包含课节时间，将使用你在设置中保存的统一时间。旧版导出不包含自定义时间，无法从文件恢复。" : nil)
    }
    public static func decodeAsync(_ data: Data, calendar: Calendar = .current) async throws -> ImportPreview {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let preview = try Self.decode(data, calendar: calendar)
            try Task.checkCancellation()
            return preview
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
    private static func deduplicatedSchedules(_ schedules: [CourseSchedule]) -> [CourseSchedule] {
        guard schedules.count > 1 else { return schedules }
        var seen = Set<CourseSchedule>()
        seen.reserveCapacity(schedules.count)
        var result: [CourseSchedule] = []
        result.reserveCapacity(schedules.count)
        for schedule in schedules {
            if seen.insert(schedule.canonicalized()).inserted {
                result.append(schedule)
            }
        }
        return result
    }
    internal static func parseDate(_ value: String, calendar: Calendar = .current) -> Date? {
        let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if let date = try? fractional.parse(value) { return date }
        let standard = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        if let date = try? standard.parse(value) { return date }
        // Flutter DateTime.toIso8601String() can omit the time-zone suffix.
        return DateFormatting.parseLocalISO8601(value, calendar: calendar)
    }
    public static func encode(table: Timetable, profile: TimeProfile, prettyPrinted: Bool = true) throws -> Data {
        try table.validate(profile: profile, enforceMetadataBounds: false, enforceScheduleLimit: false)
        let isoStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
        let envelope = Envelope(version: "3.0", name: table.name,
            settings: Settings(startDate: isoStyle.format(table.startDate), totalWeeks: table.totalWeeks,
                showWeekend: table.showWeekend, holidays: table.holidays.map { isoStyle.format($0) }),
            timeProfile: profile, courses: table.courses.map(CourseTransfer.init))
        return try JSONCoding.encoder(prettyPrinted: prettyPrinted).encode(envelope)
    }
    public static func encodeAsync(table: Timetable, profile: TimeProfile, prettyPrinted: Bool = true) async throws -> Data {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let data = try Self.encode(table: table, profile: profile, prettyPrinted: prettyPrinted)
            try Task.checkCancellation()
            return data
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
    /// Normal import always keeps the user's shared time profile.
    public static func applying(_ preview: ImportPreview, to data: AppData, adoptTimes: Bool = false) throws -> AppData {
        var next = data
        if adoptTimes {
            guard let profile = preview.suggestedProfile else { throw AppFailure("文件没有可采用的时间配置。") }
            next.timeProfile = profile
        }
        var table = preview.table
        table.id = UUID()
        try table.validate(profile: next.timeProfile)
        next.timetables.append(table); next.selectedID = table.id
        // Also checks existing tables if an imported profile is adopted, without breaking legacy metadata/schedule counts.
        try next.validate(enforceMetadataBounds: false, enforceScheduleLimit: false)
        return next
    }
}
