import Foundation

public struct TodoPlacement: Codable, Equatable, Identifiable, Sendable {
    public var todoID: UUID
    public var start: Date
    public var end: Date
    public var id: UUID { todoID }
    public init(todoID: UUID, start: Date, end: Date) { self.todoID = todoID; self.start = start; self.end = end }
    public func validate() throws {
        guard start.timeIntervalSince1970.isFinite, end.timeIntervalSince1970.isFinite,
              end > start, end.timeIntervalSince(start) <= 7 * 86400 else {
            throw AppFailure("待办安排的结束时间必须晚于开始时间，且一次安排不超过七天。")
        }
    }
}

public struct DayAgendaPromptSnapshot: Encodable, Equatable, Sendable {
    public static let defaultLimit = 100

    public var schemaVersion: Int
    public var revision: Int
    public var totalTodos: Int
    public var totalPlacements: Int
    public var truncated: Bool
    public var notice: String?
    public var todos: [TodoItem]
    public var placements: [TodoPlacement]
}

/// Canonical task data lives here. library.json remains the timetable document.
/// Placements refer to stable todo IDs, never copies of task titles or courses.
public struct DayAgendaDocument: Codable, Equatable, Sendable {
    public static let maxTodos = 2_000
    public static let maxPlacements = 2_000

    public var schemaVersion = 1
    public var revision = 0
    public var todos: [TodoItem]
    public var placements: [TodoPlacement]
    public init(todos: [TodoItem] = [], placements: [TodoPlacement] = []) { self.todos = todos; self.placements = placements }
    public func placement(for id: UUID) -> TodoPlacement? { placements.first { $0.todoID == id } }
    public func placementsByTodoID() -> [UUID: TodoPlacement] {
        Dictionary(placements.map { ($0.todoID, $0) }, uniquingKeysWith: { first, _ in first })
    }
    public func validate(enforceCountLimit: Bool = true) throws {
        guard schemaVersion == 1, revision >= 0, revision < 1_000_000_000 else { throw AppFailure("日程文件版本不受支持。") }
        if enforceCountLimit {
            guard todos.count <= Self.maxTodos else {
                throw AppFailure("待办数量过多，最多支持 \(Self.maxTodos) 条待办。")
            }
            guard placements.count <= Self.maxPlacements else {
                throw AppFailure("日程安排数量过多，最多支持 \(Self.maxPlacements) 条安排。")
            }
        }
        guard Set(todos.map(\.id)).count == todos.count, Set(placements.map(\.todoID)).count == placements.count else { throw AppFailure("日程中存在重复的待办标识或时间安排。") }
        for todo in todos { try todo.validate() }
        let ids = Set(todos.map(\.id))
        for placement in placements {
            guard ids.contains(placement.todoID) else { throw AppFailure("时间安排引用的待办不存在。") }
            try placement.validate()
        }
    }
    public func promptSnapshot(
        now: Date = Date(),
        calendar: Calendar = .current,
        limit: Int = DayAgendaPromptSnapshot.defaultLimit
    ) -> DayAgendaPromptSnapshot {
        let maxItems = max(0, limit)
        let selectedTodos: [TodoItem]
        if todos.count <= maxItems {
            selectedTodos = todos
        } else {
            let ranked = TodoItem.ranked(todos, on: now, calendar: calendar)
            if ranked.count >= maxItems {
                selectedTodos = Array(ranked.prefix(maxItems))
            } else {
                let rankedIDs = Set(ranked.map(\.id))
                let remaining = todos
                    .filter { !rankedIDs.contains($0.id) }
                    .sorted { lhs, rhs in
                        let leftDate = lhs.completedAt ?? lhs.createdAt
                        let rightDate = rhs.completedAt ?? rhs.createdAt
                        if leftDate != rightDate { return leftDate > rightDate }
                        return lhs.id.uuidString < rhs.id.uuidString
                    }
                selectedTodos = ranked + Array(remaining.prefix(maxItems - ranked.count))
            }
        }
        let selectedIDs = Set(selectedTodos.map(\.id))
        let selectedPlacements = Array(placements.filter { selectedIDs.contains($0.todoID) }.prefix(maxItems))
        let truncated = selectedTodos.count < todos.count || selectedPlacements.count < placements.count
        let notice = truncated
            ? "快照仅包含前 \(selectedTodos.count) 条（共 \(todos.count) 条待办、\(placements.count) 条安排）。如需查看或修改其他待办，请先调用 get_todos 或 get_day_agenda 查询。"
            : nil
        return DayAgendaPromptSnapshot(
            schemaVersion: schemaVersion,
            revision: revision,
            totalTodos: todos.count,
            totalPlacements: placements.count,
            truncated: truncated,
            notice: notice,
            todos: selectedTodos,
            placements: selectedPlacements
        )
    }
}

public struct AgendaTimelineItem: Identifiable, Equatable, Sendable, Encodable {
    public enum Kind: String, Encodable, Sendable { case course, todo }
    public var id: String
    public var kind: Kind
    public var sourceID: UUID
    public var title: String
    public var subtitle: String
    public var start: Date
    public var end: Date
    public var startMinute: Int
    public var endMinute: Int
    public var color: UInt32
    public var completed: Bool
}

public struct AgendaLane: Identifiable, Sendable {
    public var item: AgendaTimelineItem
    public var column: Int
    public var columns: Int
    public var id: String { item.id }
}

public enum TodoPalette {
    public static func color(_ urgency: TodoUrgency) -> UInt32 {
        switch urgency {
        case .overdue: 0xFFD36D71
        case .today: 0xFFBD813B
        case .soon: 0xFFA78A32
        case .upcoming: 0xFF658AAB
        case .unscheduled: 0xFF7A8292
        case .completed: 0xFF298F84
        }
    }
}

public enum DayAgendaEngine {
    public static func items(data: AppData, agenda: DayAgendaDocument, on date: Date, calendar: Calendar = .current) -> [AgendaTimelineItem] {
        let day = calendar.startOfDay(for: date)
        guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: day) else { return [] }
        func minute(_ value: Date) -> Int {
            if value <= day { return 0 }
            if value >= tomorrow { return 1440 }
            return calendar.component(.hour, from: value) * 60 + calendar.component(.minute, from: value)
        }
        var result = WidgetSchedule.lessons(data: data, from: day, days: 1, calendar: calendar).map { lesson in
            AgendaTimelineItem(id: lesson.id, kind: .course, sourceID: lesson.course.id, title: lesson.course.name,
                subtitle: [lesson.course.location, lesson.course.teacher].filter { !$0.isEmpty }.joined(separator: " · "),
                start: lesson.start, end: lesson.end, startMinute: minute(lesson.start), endMinute: minute(lesson.end),
                color: lesson.course.color, completed: false)
        }
        let todos = Dictionary(uniqueKeysWithValues: agenda.todos.map { ($0.id, $0) })
        for placement in agenda.placements where placement.start < tomorrow && placement.end > day {
            guard let todo = todos[placement.todoID] else { continue }
            result.append(AgendaTimelineItem(id: "todo-\(todo.id)", kind: .todo, sourceID: todo.id, title: todo.title,
                subtitle: todo.completedAt == nil ? (todo.importance == .high ? "重要待办" : "待办") : "已完成",
                start: placement.start, end: placement.end, startMinute: minute(placement.start), endMinute: minute(placement.end),
                color: TodoPalette.color(todo.urgencyLevel(on: date)), completed: todo.completedAt != nil))
        }
        return result.sorted { $0.startMinute == $1.startMinute ? $0.id < $1.id : $0.startMinute < $1.startMinute }
    }
    public static func deadlines(fromRanked ranked: [TodoItem], on date: Date, calendar: Calendar = .current) -> [TodoItem] {
        ranked.filter { $0.deadline.map { calendar.isDate($0, inSameDayAs: date) } ?? false }
    }
    public static func deadlines(_ todos: [TodoItem], on date: Date, calendar: Calendar = .current) -> [TodoItem] {
        deadlines(fromRanked: TodoItem.ranked(todos, on: date, calendar: calendar), on: date, calendar: calendar)
    }
    /// Allocate lanes per overlap cluster. Minimum visible card height is included
    /// so a short task cannot cover the card that follows it.
    public static func lanes(_ items: [AgendaTimelineItem], minimumMinutes: Int = 35) -> [AgendaLane] {
        var result: [AgendaLane] = [], cluster: [AgendaTimelineItem] = []
        var clusterEnd = -1
        func flush() {
            var ends: [Int] = [], allocated: [(AgendaTimelineItem, Int)] = []
            for item in cluster {
                let index = ends.firstIndex { $0 <= item.startMinute } ?? ends.count
                let end = max(item.endMinute, item.startMinute + minimumMinutes)
                if index == ends.count { ends.append(end) } else { ends[index] = end }
                allocated.append((item, index))
            }
            result += allocated.map { AgendaLane(item: $0.0, column: $0.1, columns: ends.count) }
            cluster.removeAll()
        }
        for item in items.sorted(by: { $0.startMinute == $1.startMinute ? $0.id < $1.id : $0.startMinute < $1.startMinute }) {
            if !cluster.isEmpty && item.startMinute >= clusterEnd { flush(); clusterEnd = -1 }
            cluster.append(item); clusterEnd = max(clusterEnd, max(item.endMinute, item.startMinute + minimumMinutes))
        }
        if !cluster.isEmpty { flush() }
        return result
    }
}

public struct TodoWidgetSlice: Equatable, Sendable {
    public var topTodos: [TodoItem]
    public var pendingCount: Int
    public init(topTodos: [TodoItem], pendingCount: Int) {
        self.topTodos = topTodos
        self.pendingCount = pendingCount
    }
}

public enum TodoWidgetSchedule {
    public static let maxDates = 64
    public static let maxEntryTodos = 2

    public static func dates(todos: [TodoItem], now: Date, calendar: Calendar = .current, limit: Int = maxDates) -> [Date] {
        let horizon = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now.addingTimeInterval(86400)
        var dates: Set<Date> = [now, horizon]
        for todo in todos where todo.completedAt == nil {
            if let deadline = todo.deadline, deadline >= now && deadline < horizon { dates.insert(deadline.addingTimeInterval(1)) }
        }
        let sorted = dates.sorted()
        let cap = max(2, limit)
        guard sorted.count > cap else { return sorted }
        return Array(sorted.prefix(cap - 1)) + [sorted.last!]
    }

    public static func slice(todos: [TodoItem], on date: Date, calendar: Calendar = .current, limit: Int = maxEntryTodos) -> TodoWidgetSlice {
        let ranked = TodoItem.ranked(todos, on: date, calendar: calendar)
        return TodoWidgetSlice(topTodos: Array(ranked.prefix(max(0, limit))), pendingCount: ranked.count)
    }
}
