import Foundation

public enum TodoImportance: String, Codable, CaseIterable, Sendable, Identifiable {
    case low, normal, high
    public var id: String { rawValue }
    public var title: String { switch self { case .low: "低"; case .normal: "普通"; case .high: "高" } }
    public var weight: Int { switch self { case .low: 0; case .normal: 20; case .high: 40 } }
}

public enum TodoUrgency: Sendable { case overdue, today, soon, upcoming, unscheduled, completed }

public enum TodoSource: String, Codable, Sendable { case manual, assistant }

public struct TodoItem: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    public var notes: String
    public var deadline: Date?
    public var importance: TodoImportance
    public var source: TodoSource
    public var createdAt: Date
    public var completedAt: Date?
    public init(id: UUID = UUID(), title: String, notes: String = "", deadline: Date? = nil,
                importance: TodoImportance = .normal, source: TodoSource = .manual, createdAt: Date = Date(), completedAt: Date? = nil) {
        self.id = id; self.title = title; self.notes = notes; self.deadline = deadline
        self.importance = importance; self.source = source; self.createdAt = createdAt; self.completedAt = completedAt
    }
    public func validate() throws {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              title.count <= 200, notes.count <= 10_000 else { throw AppFailure("待办标题不能为空或超过 200 字，备注最多 10,000 字。") }
    }
    func score(fromDayStart dayStart: Date, calendar: Calendar = .current) -> Int {
        guard let deadline else { return importance.weight }
        let days = calendar.dateComponents([.day], from: dayStart, to: calendar.startOfDay(for: deadline)).day ?? 0
        let urgency = days < 0 ? 100 : days == 0 ? 80 : days == 1 ? 60 : days <= 3 ? 35 : days <= 7 ? 15 : 0
        return importance.weight + urgency
    }
    /// Date-aware urgency supplements, but never overwrites, the user's importance choice.
    public func score(on day: Date, calendar: Calendar = .current) -> Int {
        guard deadline != nil else { return importance.weight }
        return score(fromDayStart: calendar.startOfDay(for: day), calendar: calendar)
    }
    public func urgencyLevel(on day: Date, calendar: Calendar = .current) -> TodoUrgency {
        if completedAt != nil { return .completed }
        guard let deadline else { return .unscheduled }
        if deadline < day { return .overdue }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: day), to: calendar.startOfDay(for: deadline)).day ?? 0
        if days == 0 { return .today }
        return days <= 3 ? .soon : .upcoming
    }
    public func urgency(on day: Date, calendar: Calendar = .current) -> String {
        switch urgencyLevel(on: day, calendar: calendar) {
        case .overdue: "已逾期"
        case .today: "今日截止"
        case .soon: "三天内截止"
        case .upcoming: "稍后截止"
        case .unscheduled: "未设截止时间"
        case .completed: "已完成"
        }
    }
    public static func ranked(_ items: [Self], on day: Date, calendar: Calendar = .current) -> [Self] {
        let dayStart = calendar.startOfDay(for: day)
        let scored: [(item: Self, score: Int)] = items.compactMap { item in
            guard item.completedAt == nil, calendar.startOfDay(for: item.createdAt) <= dayStart else { return nil }
            return (item, item.score(fromDayStart: dayStart, calendar: calendar))
        }
        return scored.sorted { left, right in
            if left.score != right.score { return left.score > right.score }
            if left.item.deadline != right.item.deadline { return (left.item.deadline ?? .distantFuture) < (right.item.deadline ?? .distantFuture) }
            if left.item.createdAt != right.item.createdAt { return left.item.createdAt < right.item.createdAt }
            return left.item.id.uuidString < right.item.id.uuidString
        }.map(\.item)
    }
}

/// AI supplies local dates with explicit UTC offset. Unknown deadlines stay nil.
public struct AssistantTodo: Codable, Sendable {
    public var title: String
    public var notes: String?
    public var deadline: String?
    public var importance: TodoImportance?
    public var nextCourseID: UUID?
    public var scheduledStart: String?
    public var scheduledEnd: String?
    public func materialize(now: Date = Date(), table: Timetable? = nil, profile: TimeProfile? = nil,
                            calendar: Calendar = .current,
                            upcomingLessons: [UUID: UpcomingCourseLesson]? = nil) throws -> TodoItem {
        var date: Date?
        if let deadline {
            let formatter = ISO8601DateFormatter()
            date = formatter.date(from: deadline)
            if date == nil {
                formatter.formatOptions.insert(.withFractionalSeconds)
                date = formatter.date(from: deadline)
            }
            guard date != nil else { throw AppFailure("待办截止时间无效，请使用含时区的 ISO 8601 时间。") }
        }
        var resolvedNotes = notes ?? ""
        if let nextCourseID {
            let lesson: UpcomingCourseLesson?
            if let upcomingLessons {
                lesson = upcomingLessons[nextCourseID]
            } else if let table, let profile {
                lesson = AssistantUpcomingCourses.nextLessonsByCourseID(table: table, profile: profile, now: now, calendar: calendar)[nextCourseID]
            } else {
                lesson = nil
            }
            guard let lesson else {
                throw AppFailure("该课程没有可确定的下一次上课时间，请核对当前课表或补充截止日期。")
            }
            // The locally resolved class start is authoritative, even if AI supplied a different date.
            date = lesson.start
            resolvedNotes += (resolvedNotes.isEmpty ? "" : "\n") + "截止依据：添加时课表中“\(lesson.name)”的下一次开课时间。"
        }
        let item = TodoItem(title: title.trimmingCharacters(in: .whitespacesAndNewlines), notes: resolvedNotes,
                            deadline: date, importance: importance ?? .normal, source: .assistant, createdAt: now)
        try item.validate()
        return item
    }
}
