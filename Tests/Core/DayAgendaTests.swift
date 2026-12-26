import Foundation
import Testing
@testable import YIClassCore

private func agendaDate(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
private var agendaCalendar: Calendar {
    var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!; return calendar
}
private func task(_ title: String = "实验报告") -> TodoItem {
    TodoItem(title: title, deadline: agendaDate("2026-10-23T23:59:00Z"), createdAt: agendaDate("2026-10-20T08:00:00Z"))
}

@Test func dayAgendaRoundTripPreservesIDsAndRejectsBrokenReferences() throws {
    let todo = task()
    var document = DayAgendaDocument(todos: [todo], placements: [TodoPlacement(todoID: todo.id, start: agendaDate("2026-10-23T14:00:00Z"), end: agendaDate("2026-10-23T15:00:00Z"))])
    try document.validate()
    #expect(try JSONCoding.decoder().decode(DayAgendaDocument.self, from: JSONCoding.encoder().encode(document)) == document)
    document.placements[0].todoID = UUID()
    #expect(throws: AppFailure.self) { try document.validate() }
    document.placements = [TodoPlacement(todoID: todo.id, start: Date(), end: .distantPast)]
    #expect(throws: AppFailure.self) { try document.validate() }
}

@Test func deadlineDoesNotInventWorkTimeAndCrossMidnightClipsToBothDays() throws {
    let todo = task()
    let data = AppData.fresh()
    var document = DayAgendaDocument(todos: [todo])
    let day = agendaDate("2026-10-23T00:00:00Z")
    #expect(DayAgendaEngine.items(data: data, agenda: document, on: day, calendar: agendaCalendar).isEmpty)
    #expect(DayAgendaEngine.deadlines(document.todos, on: day, calendar: agendaCalendar).map(\.id) == [todo.id])
    document.placements = [TodoPlacement(todoID: todo.id, start: agendaDate("2026-10-23T23:30:00Z"), end: agendaDate("2026-10-24T00:30:00Z"))]
    let first = try #require(DayAgendaEngine.items(data: data, agenda: document, on: day, calendar: agendaCalendar).first)
    let second = try #require(DayAgendaEngine.items(data: data, agenda: document, on: agendaDate("2026-10-24T00:00:00Z"), calendar: agendaCalendar).first)
    #expect(first.startMinute == 1410 && first.endMinute == 1440)
    #expect(second.startMinute == 0 && second.endMinute == 30)
}

@Test func timelineLanesKeepConflictsVisibleAndReleaseWidthAfterCluster() throws {
    let a = task("A"), b = task("B"), c = task("C")
    let day = agendaDate("2026-10-23T00:00:00Z")
    let document = DayAgendaDocument(todos: [a,b,c], placements: [
        TodoPlacement(todoID: a.id, start: day.addingTimeInterval(9*3600), end: day.addingTimeInterval(10*3600)),
        TodoPlacement(todoID: b.id, start: day.addingTimeInterval(9*3600+1800), end: day.addingTimeInterval(11*3600)),
        TodoPlacement(todoID: c.id, start: day.addingTimeInterval(12*3600), end: day.addingTimeInterval(13*3600))])
    let lanes = DayAgendaEngine.lanes(DayAgendaEngine.items(data: .fresh(), agenda: document, on: day, calendar: agendaCalendar))
    #expect(lanes.filter { $0.item.sourceID == a.id || $0.item.sourceID == b.id }.allSatisfy { $0.columns == 2 })
    #expect(lanes.first { $0.item.sourceID == c.id }?.columns == 1)
}

@Test func agendaAIChangesAreValidatedAsOneBatchAndRemovalKeepsTask() throws {
    let todo = task()
    let original = DayAgendaDocument(todos: [todo])
    let changes = try JSONDecoder().decode([AssistantAgendaChange].self, from: Data("[{\"todoID\":\"\(todo.id)\",\"action\":\"schedule\",\"start\":\"2026-10-23T14:00:00Z\",\"end\":\"2026-10-23T15:00:00Z\"}]".utf8))
    let scheduled = try AgendaOperations.applying(additions: [], todoChanges: [], agendaChanges: changes, to: original, table: Timetable(), profile: .standard)
    #expect(scheduled.todos == [todo] && scheduled.placements.count == 1)
    let removal = try JSONDecoder().decode([AssistantAgendaChange].self, from: Data("[{\"todoID\":\"\(todo.id)\",\"action\":\"remove\"}]".utf8))
    let removed = try AgendaOperations.applying(additions: [], todoChanges: [], agendaChanges: removal, to: scheduled, table: Timetable(), profile: .standard)
    #expect(removed.todos == [todo] && removed.placements.isEmpty)
    let invalid = try JSONDecoder().decode([AssistantTodo].self, from: Data(#"[{"title":"有效新增"},{"title":""}]"#.utf8))
    #expect(throws: AppFailure.self) { try AgendaOperations.applying(additions: invalid, todoChanges: [], agendaChanges: [], to: original, table: Timetable(), profile: .standard) }
    #expect(original.todos == [todo])
}

@Test func todoAndAgendaToolsReturnStableIDsAndRealPlacements() throws {
    let todo = task()
    let table = Timetable()
    let document = DayAgendaDocument(todos: [todo])
    let call = ChatToolCall(id: "tasks", type: "function", function: .init(name: "get_todos", arguments: #"{"todoIDs":[]}"#))
    let result = try AssistantTools.execute(call, table: table, profile: .standard, agenda: document)
    #expect(result.contains(todo.id.uuidString) && result.contains(todo.title))
    let dates = TodoWidgetSchedule.dates(todos: [todo], now: agendaDate("2026-10-23T10:00:00Z"), calendar: agendaCalendar)
    #expect(dates.contains(agendaDate("2026-10-23T23:59:01Z")))
    #expect(dates.last == agendaDate("2026-10-24T00:00:00Z"))
}

@Test func newAIWorkTimeDoesNotOverwriteDeadline() throws {
    let additions = try JSONDecoder().decode([AssistantTodo].self, from: Data(#"[{"title":"写报告","deadline":"2026-10-24T23:59:00Z","scheduledStart":"2026-10-23T14:00:00Z","scheduledEnd":"2026-10-23T15:00:00Z"}]"#.utf8))
    let document = try AgendaOperations.applying(additions: additions, todoChanges: [], agendaChanges: [], to: DayAgendaDocument(), table: Timetable(), profile: .standard)
    #expect(document.todos.first?.deadline == agendaDate("2026-10-24T23:59:00Z"))
    #expect(document.placements.first?.start == agendaDate("2026-10-23T14:00:00Z"))
}

@Test func placementsByTodoIDMatchesLinearLookupAndKeepsFirstOnDuplicates() {
    let firstTodo = task("第一项")
    let secondTodo = task("第二项")
    let unplacedTodo = task("未安排")
    let firstPlacement = TodoPlacement(todoID: firstTodo.id, start: agendaDate("2026-10-23T09:00:00Z"), end: agendaDate("2026-10-23T10:00:00Z"))
    let duplicatePlacement = TodoPlacement(todoID: firstTodo.id, start: agendaDate("2026-10-23T14:00:00Z"), end: agendaDate("2026-10-23T15:00:00Z"))
    let secondPlacement = TodoPlacement(todoID: secondTodo.id, start: agendaDate("2026-10-23T11:00:00Z"), end: agendaDate("2026-10-23T12:00:00Z"))

    let document = DayAgendaDocument(todos: [firstTodo, secondTodo, unplacedTodo], placements: [firstPlacement, duplicatePlacement, secondPlacement])
    let indexed = document.placementsByTodoID()

    #expect(indexed[firstTodo.id] == firstPlacement)
    #expect(indexed[firstTodo.id] == document.placement(for: firstTodo.id))
    #expect(indexed[secondTodo.id] == secondPlacement)
    #expect(indexed[secondTodo.id] == document.placement(for: secondTodo.id))
    #expect(indexed[unplacedTodo.id] == nil)
    #expect(indexed[unplacedTodo.id] == document.placement(for: unplacedTodo.id))
}

@Test func deadlinesFromRankedMatchesDeadlinesHelper() {
    let day = agendaDate("2026-10-23T09:00:00Z")
    let created = agendaDate("2026-10-20T08:00:00Z")
    let highToday = TodoItem(title: "高优当天", deadline: agendaDate("2026-10-23T18:00:00Z"), importance: .high, createdAt: created)
    let normalTodayEarly = TodoItem(title: "普通早截止", deadline: agendaDate("2026-10-23T10:00:00Z"), importance: .normal, createdAt: created)
    let otherDay = TodoItem(title: "次日截止", deadline: agendaDate("2026-10-24T10:00:00Z"), importance: .high, createdAt: created)
    let undated = TodoItem(title: "无期限", deadline: nil, importance: .high, createdAt: created)
    let completedToday = TodoItem(title: "已完成", deadline: agendaDate("2026-10-23T12:00:00Z"), importance: .high, createdAt: created, completedAt: day)
    let todos = [normalTodayEarly, otherDay, undated, completedToday, highToday]

    let ranked = TodoItem.ranked(todos, on: day, calendar: agendaCalendar)
    let fromRanked = DayAgendaEngine.deadlines(fromRanked: ranked, on: day, calendar: agendaCalendar)
    let direct = DayAgendaEngine.deadlines(todos, on: day, calendar: agendaCalendar)

    #expect(fromRanked == direct)
    #expect(fromRanked.map(\.id) == [highToday.id, normalTodayEarly.id])
}

@Test func indexedPlacementAndSingleRankingBenchmark() {
    let day = agendaDate("2026-10-23T09:00:00Z")
    let importances: [TodoImportance] = [.low, .normal, .high]
    let todos: [TodoItem] = (0..<1_000).map { index in
        let created = day.addingTimeInterval(Double(-((index % 10) * 86400)))
        let deadline: Date? = index % 3 == 0 ? nil : day.addingTimeInterval(Double((index % 7 - 2) * 86400 + (index % 12) * 1800))
        let completed: Date? = index % 15 == 0 ? day : nil
        return TodoItem(title: "待办 \(index)", deadline: deadline, importance: importances[index % 3], createdAt: created, completedAt: completed)
    }
    let placements: [TodoPlacement] = (0..<500).map { index in
        let start = day.addingTimeInterval(Double((index % 16) * 1800))
        return TodoPlacement(todoID: todos[index * 2].id, start: start, end: start.addingTimeInterval(3600))
    }
    let document = DayAgendaDocument(todos: todos, placements: placements)

    func baselineRanked(_ items: [TodoItem], on date: Date) -> [TodoItem] {
        items.filter { $0.completedAt == nil && agendaCalendar.startOfDay(for: $0.createdAt) <= agendaCalendar.startOfDay(for: date) }.sorted {
            let left = $0.score(on: date, calendar: agendaCalendar), right = $1.score(on: date, calendar: agendaCalendar)
            if left != right { return left > right }
            if $0.deadline != $1.deadline { return ($0.deadline ?? .distantFuture) < ($1.deadline ?? .distantFuture) }
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    let clock = ContinuousClock()
    var baselineDeadlines: [TodoItem] = []
    var baselineInbox: [TodoItem] = []
    var baselinePlacements: [TodoPlacement?] = []
    let baselineElapsed = clock.measure {
        baselineDeadlines = baselineRanked(document.todos, on: day).filter { $0.deadline.map { agendaCalendar.isDate($0, inSameDayAs: day) } ?? false }
        baselineInbox = baselineRanked(document.todos, on: day).filter { $0.deadline == nil && document.placement(for: $0.id) == nil }
        baselinePlacements = document.todos.map { document.placement(for: $0.id) }
    }

    var optimizedDeadlines: [TodoItem] = []
    var optimizedInbox: [TodoItem] = []
    var optimizedPlacements: [TodoPlacement?] = []
    let optimizedElapsed = clock.measure {
        let ranked = TodoItem.ranked(document.todos, on: day, calendar: agendaCalendar)
        let placementsByTodoID = document.placementsByTodoID()
        optimizedDeadlines = DayAgendaEngine.deadlines(fromRanked: ranked, on: day, calendar: agendaCalendar)
        optimizedInbox = ranked.filter { $0.deadline == nil && placementsByTodoID[$0.id] == nil }
        optimizedPlacements = document.todos.map { placementsByTodoID[$0.id] }
    }

    #expect(optimizedDeadlines == baselineDeadlines)
    #expect(optimizedInbox == baselineInbox)
    #expect(optimizedPlacements == baselinePlacements)
    #expect(baselineElapsed >= .zero && optimizedElapsed >= .zero)
    print("[Benchmark DayAgenda (1,000 todos, 500 placements)] baseline=\(baselineElapsed) optimized=\(optimizedElapsed)")
}
