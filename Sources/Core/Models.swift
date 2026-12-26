import Foundation

public struct AppFailure: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public struct PeriodTime: Codable, Equatable, Identifiable, Sendable {
    public var period: Int
    public var start: Int // Minutes after midnight, in the device's local time zone.
    public var end: Int
    public var id: Int { period }
    public init(period: Int, start: Int, end: Int) {
        self.period = period; self.start = start; self.end = end
    }
    public static func clock(_ minutes: Int) -> String {
        String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }
    public var label: String { "\(Self.clock(start))–\(Self.clock(end))" }
}

/// The only period-time configuration. Timetables deliberately have no copy.
public struct TimeProfile: Codable, Equatable, Sendable {
    public var periods: [PeriodTime]
    public var sessionCounts: [Int]?
    public init(periods: [PeriodTime], sessionCounts: [Int]? = nil) {
        self.periods = periods; self.sessionCounts = sessionCounts
    }
    public var counts: [Int] {
        if let sessionCounts, sessionCounts.count == 3, sessionCounts.allSatisfy({ $0 >= 0 }), sessionCounts.reduce(0, +) == periods.count { return sessionCounts }
        return [periods.filter { $0.start < 720 }.count, periods.filter { $0.start >= 720 && $0.start < 1080 }.count,
                periods.filter { $0.start >= 1080 }.count]
    }
    public mutating func moveStart(_ index: Int, to minutes: Int) throws {
        var next = self
        let delta = minutes - periods[index].start
        for i in index..<periods.count { next.periods[i].start += delta; next.periods[i].end += delta }
        try next.validate(); self = next
    }
    public mutating func moveEnd(_ index: Int, to minutes: Int) throws {
        var next = self
        let delta = minutes - periods[index].end
        next.periods[index].end = minutes
        for i in (index + 1)..<periods.count { next.periods[i].start += delta; next.periods[i].end += delta }
        try next.validate(); self = next
    }
    public mutating func setDuration(_ duration: Int, gap: Int? = nil) throws {
        var next = self
        for i in periods.indices {
            if i > 0 {
                let oldGap = periods[i].start - periods[i - 1].end
                let isBoundary = counts[0] == i || counts[0] + counts[1] == i
                next.periods[i].start = next.periods[i - 1].end + (isBoundary ? oldGap : (gap ?? oldGap))
            }
            next.periods[i].end = next.periods[i].start + duration
        }
        try next.validate(); self = next
    }
    public mutating func resizeSessions(_ values: [Int], duration: Int, gap: Int) throws {
        guard values.count == 3, values.allSatisfy({ (0...12).contains($0) }), (1...20).contains(values.reduce(0, +)) else {
            throw AppFailure("每天应有 1–20 节课。")
        }
        let anchors = [480, 840, 1140]
        var result: [PeriodTime] = []
        var offset = 0
        for group in 0..<3 {
            let old = Array(periods.dropFirst(offset).prefix(counts[group])); offset += counts[group]
            for index in 0..<values[group] {
                let start = index < old.count ? old[index].start : (index == 0 ? anchors[group] : result.last!.end + gap)
                let end = index < old.count ? old[index].end : start + duration
                result.append(PeriodTime(period: result.count + 1, start: start, end: end))
            }
        }
        let next = TimeProfile(periods: result, sessionCounts: values)
        try next.validate(); self = next
    }
    public static let standard = TimeProfile(periods: [480, 535, 600, 655, 840, 895, 960, 1015, 1140, 1195]
        .enumerated().map { PeriodTime(period: $0.offset + 1, start: $0.element, end: $0.element + 45) })
    public func validate() throws {
        if let sessionCounts {
            guard sessionCounts.count == 3, sessionCounts.allSatisfy({ $0 >= 0 }), sessionCounts.reduce(0, +) == periods.count else { throw AppFailure("上午、下午、晚上的节数配置无效。") }
        }
        guard (1...20).contains(periods.count) else { throw AppFailure("每天应有 1–20 节课。") }
        for (index, time) in periods.enumerated() {
            guard time.period == index + 1, time.start >= 0, time.end < 1440, time.start < time.end else {
                throw AppFailure("第 \(index + 1) 节的时间无效。")
            }
            if index > 0, periods[index - 1].end > time.start {
                throw AppFailure("第 \(index + 1) 节与上一节时间重叠。")
            }
        }
    }
}

public struct CourseSchedule: Codable, Equatable, Hashable, Sendable {
    public var weekday: Int
    public var periods: [Int]
    public var weekPattern: [Int]
    public init(weekday: Int, periods: [Int], weekPattern: [Int]) {
        self.weekday = weekday; self.periods = periods; self.weekPattern = weekPattern
    }
    public func canonicalized() -> CourseSchedule {
        CourseSchedule(weekday: weekday, periods: periods.sorted(), weekPattern: weekPattern.sorted())
    }
    private enum CodingKeys: String, CodingKey { case weekday, day, periods, weekPattern }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        weekday = try values.decodeIfPresent(Int.self, forKey: .weekday) ?? values.decode(Int.self, forKey: .day)
        periods = try values.decode([Int].self, forKey: .periods)
        weekPattern = try values.decode([Int].self, forKey: .weekPattern)
    }
    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(weekday, forKey: .weekday)
        try values.encode(periods, forKey: .periods)
        try values.encode(weekPattern, forKey: .weekPattern)
    }
}

public struct Course: Codable, Equatable, Identifiable, Sendable {
    public static let maxNameLength = 120
    public static let maxNameUTF8Bytes = 480
    public static let maxLocationLength = 200
    public static let maxLocationUTF8Bytes = 800
    public static let maxTeacherLength = 200
    public static let maxTeacherUTF8Bytes = 800

    public var id: UUID
    public var name: String
    public var location: String
    public var teacher: String
    public var color: UInt32
    public var schedules: [CourseSchedule]
    public var unscheduledWeeks: [Int]?
    public init(id: UUID = UUID(), name: String, location: String = "", teacher: String = "",
                color: UInt32 = 0xFF637EEA, schedules: [CourseSchedule], unscheduledWeeks: [Int]? = nil) {
        self.id = id; self.name = name; self.location = location; self.teacher = teacher
        self.color = color; self.schedules = schedules; self.unscheduledWeeks = unscheduledWeeks
    }
    public static func suggestedColor(for name: String) -> UInt32 {
        let palette: [UInt32] = [0xFF637EEA, 0xFF298F84, 0xFFB77938, 0xFFAE65A3, 0xFFD36D71, 0xFF658AAB]
        let hash = name.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return palette[Int(hash % UInt64(palette.count))]
    }
    public func validateMetadataBounds() throws {
        guard name.count <= Self.maxNameLength, name.utf8.count <= Self.maxNameUTF8Bytes else {
            throw AppFailure("课程名称过长，请控制在 \(Self.maxNameLength) 字以内。")
        }
        guard location.count <= Self.maxLocationLength, location.utf8.count <= Self.maxLocationUTF8Bytes else {
            throw AppFailure("上课地点过长，请控制在 \(Self.maxLocationLength) 字以内。")
        }
        guard teacher.count <= Self.maxTeacherLength, teacher.utf8.count <= Self.maxTeacherUTF8Bytes else {
            throw AppFailure("任课教师过长，请控制在 \(Self.maxTeacherLength) 字以内。")
        }
    }
    public func validate(profile: TimeProfile, totalWeeks: Int, enforceMetadataBounds: Bool = true) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (!schedules.isEmpty || unscheduledWeeks != nil), schedules.count <= 100 else {
            throw AppFailure("课程名称或排课信息无效。")
        }
        if enforceMetadataBounds {
            try validateMetadataBounds()
        }
        if let weeks = unscheduledWeeks {
            guard !weeks.isEmpty, Set(weeks).count == weeks.count,
                  weeks.allSatisfy({ (1...totalWeeks).contains($0) }) else { throw AppFailure("未排课课程的周次无效。") }
        }
        for schedule in schedules {
            guard (1...7).contains(schedule.weekday), !schedule.periods.isEmpty, !schedule.weekPattern.isEmpty,
                  Set(schedule.periods).count == schedule.periods.count,
                  Set(schedule.weekPattern).count == schedule.weekPattern.count,
                  schedule.periods.allSatisfy({ (1...profile.periods.count).contains($0) }),
                  schedule.weekPattern.allSatisfy({ (1...totalWeeks).contains($0) }) else {
                throw AppFailure("“\(name)” 的星期、节次或周次超出设置范围，请先核对时间设置。")
            }
        }
    }
}

public struct Timetable: Codable, Equatable, Identifiable, Sendable {
    public static let maxNameLength = 120
    public static let maxNameUTF8Bytes = 480
    public static let maxHolidays = 420
    public static let maxTotalSchedules = 5_000

    public var id: UUID
    public var name: String
    public var startDate: Date
    public var totalWeeks: Int
    public var showWeekend: Bool
    public var holidays: [Date]
    public var courses: [Course]
    public init(id: UUID = UUID(), name: String = "我的课表", startDate: Date = Date(),
                totalWeeks: Int = 20, showWeekend: Bool = true, holidays: [Date] = [], courses: [Course] = []) {
        self.id = id; self.name = name; self.startDate = startDate; self.totalWeeks = totalWeeks
        self.showWeekend = showWeekend; self.holidays = holidays; self.courses = courses
    }
    public static func validateNameBounds(_ name: String) throws {
        guard name.count <= maxNameLength, name.utf8.count <= maxNameUTF8Bytes else {
            throw AppFailure("课表名称过长，请控制在 \(maxNameLength) 字以内。")
        }
    }
    public func validate(profile: TimeProfile, enforceMetadataBounds: Bool = true, enforceScheduleLimit: Bool = true) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (1...60).contains(totalWeeks), courses.count <= 500,
              Set(courses.map(\.id)).count == courses.count else { throw AppFailure("课表名称、周数或课程数量无效。") }
        guard holidays.count <= Self.maxHolidays else {
            throw AppFailure("停课日期过多，最多支持 \(Self.maxHolidays) 天。")
        }
        if enforceMetadataBounds {
            try Self.validateNameBounds(name)
        }
        try profile.validate()
        var totalSchedules = 0
        for course in courses {
            try course.validate(profile: profile, totalWeeks: totalWeeks, enforceMetadataBounds: enforceMetadataBounds)
            totalSchedules += course.schedules.count
            if enforceScheduleLimit && totalSchedules > Self.maxTotalSchedules {
                throw AppFailure("课表排课条目过多，最多支持 \(Self.maxTotalSchedules) 条排课。")
            }
        }
    }
    public func emptyCopy(name: String) -> Timetable {
        Timetable(name: name, startDate: startDate, totalWeeks: totalWeeks,
                  showWeekend: showWeekend, holidays: holidays)
    }
}

public struct AppData: Codable, Equatable, Sendable {
    public var schemaVersion = 1
    public var timeProfile: TimeProfile
    public var timetables: [Timetable]
    public var selectedID: UUID
    public var todos: [TodoItem]
    public var todoSyncIssue: String? = nil
    public init(timeProfile: TimeProfile = .standard, timetables: [Timetable], selectedID: UUID, todos: [TodoItem] = []) {
        self.timeProfile = timeProfile; self.timetables = timetables; self.selectedID = selectedID
        self.todos = todos
    }
    private enum CodingKeys: String, CodingKey { case schemaVersion, timeProfile, timetables, selectedID, todos, todoSyncIssue }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
        timeProfile = try values.decode(TimeProfile.self, forKey: .timeProfile)
        timetables = try values.decode([Timetable].self, forKey: .timetables)
        selectedID = try values.decode(UUID.self, forKey: .selectedID)
        todos = try values.decodeIfPresent([TodoItem].self, forKey: .todos) ?? []
        todoSyncIssue = try values.decodeIfPresent(String.self, forKey: .todoSyncIssue)
    }
    public static func fresh() -> AppData {
        let table = Timetable()
        return AppData(timetables: [table], selectedID: table.id)
    }
    public func widgetSnapshotData() -> AppData {
        let activeTimetables = timetables.first(where: { $0.id == selectedID }).map { [$0] } ?? []
        var projected = AppData(
            timeProfile: timeProfile,
            timetables: activeTimetables,
            selectedID: selectedID,
            todos: todos
        )
        projected.schemaVersion = schemaVersion
        projected.todoSyncIssue = todoSyncIssue
        return projected
    }
    public func replacingTimeProfile(_ profile: TimeProfile) throws -> AppData {
        var next = self
        let oldCounts = timeProfile.counts, newCounts = profile.counts
        if oldCounts != newCounts {
            var mapping: [Int: Int] = [:]
            var oldOffset = 0, newOffset = 0
            for group in 0..<3 {
                for i in 0..<min(oldCounts[group], newCounts[group]) { mapping[oldOffset + i + 1] = newOffset + i + 1 }
                oldOffset += oldCounts[group]; newOffset += newCounts[group]
            }
            for tableIndex in next.timetables.indices {
                for courseIndex in next.timetables[tableIndex].courses.indices {
                    for scheduleIndex in next.timetables[tableIndex].courses[courseIndex].schedules.indices {
                        let old = next.timetables[tableIndex].courses[courseIndex].schedules[scheduleIndex].periods
                        guard old.allSatisfy({ mapping[$0] != nil }) else { throw AppFailure("有课程使用了将删除的课节，请先调整这些课程。") }
                        next.timetables[tableIndex].courses[courseIndex].schedules[scheduleIndex].periods = old.compactMap { mapping[$0] }
                    }
                }
            }
        }
        next.timeProfile = profile
        try next.validate(enforceMetadataBounds: false, enforceScheduleLimit: false)
        return next
    }
    public func validate(enforceMetadataBounds: Bool = true, enforceScheduleLimit: Bool = true) throws {
        guard schemaVersion == 1 else { throw AppFailure("数据版本不受支持，请更新应用。") }
        guard !timetables.isEmpty, timetables.contains(where: { $0.id == selectedID }),
              Set(timetables.map(\.id)).count == timetables.count else { throw AppFailure("课表索引无效。") }
        try timeProfile.validate()
        if enforceScheduleLimit {
            guard todos.count <= DayAgendaDocument.maxTodos else {
                throw AppFailure("待办数量过多，最多支持 \(DayAgendaDocument.maxTodos) 条待办。")
            }
        }
        guard Set(todos.map(\.id)).count == todos.count else { throw AppFailure("待办标识重复。") }
        for todo in todos { try todo.validate() }
        for table in timetables {
            try table.validate(profile: timeProfile, enforceMetadataBounds: enforceMetadataBounds, enforceScheduleLimit: enforceScheduleLimit)
        }
    }
}

public enum JSONCoding {
    private static let utf8BOM = Data([0xEF, 0xBB, 0xBF])

    public static func encoder(prettyPrinted: Bool = true) -> JSONEncoder {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = prettyPrinted ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        return encoder
    }
    public static func compactEncoder() -> JSONEncoder {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            if let date = try? fractional.parse(raw) { return date }
            let standard = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
            if let date = try? standard.parse(raw) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 date: \(raw)")
        }
        return decoder
    }
    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let cleaned = data.starts(with: utf8BOM) ? Data(data.dropFirst(utf8BOM.count)) : data
        return try decoder().decode(type, from: cleaned)
    }
}
