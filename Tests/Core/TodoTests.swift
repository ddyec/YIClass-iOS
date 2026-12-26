import Foundation
import Testing
@testable import YIClassCore

private func todoDate(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
private var todoCalendar: Calendar {
    var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
}

@Test func oldLibraryLoadsWithoutTodosAndNewLibraryRoundTrips() throws {
    var library = AppData.fresh()
    library.timetables[0].startDate = todoDate("2026-08-31T00:00:00Z")
    let old = try JSONCoding.encoder().encode(library)
    var object = try #require(JSONSerialization.jsonObject(with: old) as? [String: Any])
    object.removeValue(forKey: "todos")
    let migrated = try JSONCoding.decoder().decode(AppData.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(migrated.todos.isEmpty)
    #expect(migrated.timetables == library.timetables)
    library.todos = [TodoItem(title: "报告", deadline: todoDate("2026-10-23T23:59:00+08:00"), importance: .high, createdAt: todoDate("2026-10-22T09:00:00Z"))]
    let restored = try JSONCoding.decoder().decode(AppData.self, from: JSONCoding.encoder().encode(library))
    #expect(restored == library)
    try restored.validate()
}

@Test func dailyRankingChangesWithDateAndExcludesCompletedAndFutureItems() {
    let now = todoDate("2026-10-22T09:00:00Z")
    let created = todoDate("2026-10-20T09:00:00Z")
    let due = TodoItem(title: "今天截止", deadline: todoDate("2026-10-22T23:59:00Z"), importance: .low, createdAt: created)
    let later = TodoItem(title: "重要报告", deadline: todoDate("2026-10-25T23:59:00Z"), importance: .high, createdAt: created)
    let undated = TodoItem(title: "无期限", importance: .high, createdAt: created)
    let done = TodoItem(title: "完成", createdAt: created, completedAt: now)
    let future = TodoItem(title: "未来创建", createdAt: now.addingTimeInterval(86400))
    #expect(TodoItem.ranked([later, undated, done, due, future], on: now, calendar: todoCalendar).map(\.id) == [due.id, later.id, undated.id])
    #expect(later.score(on: now.addingTimeInterval(2 * 86400), calendar: todoCalendar) > later.score(on: now, calendar: todoCalendar))
    #expect(due.urgency(on: now.addingTimeInterval(86400), calendar: todoCalendar) == "已逾期")
    #expect(due.importance == .low)
}

@Test func rankingUsesCalendarDaysAcrossDaylightSavingTransition() {
    var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    let start = todoDate("2026-03-08T00:30:00-08:00")
    let item = TodoItem(title: "明天交", deadline: todoDate("2026-03-09T00:15:00-07:00"), createdAt: start)
    #expect(item.score(on: start, calendar: calendar) == 80)
}

@Test func assistantAcceptsNaturalLanguageExtractionPayloadAndOptionalFields() throws {
    let library = AppData.fresh()
    let text = #"{"message":"已整理","applyDirectly":true,"todos":[{"title":"交实验报告","deadline":"2026-10-23T23:59:00+08:00","importance":"high"},{"title":"整理资料","deadline":null}]}"#
    let reply = try AssistantReply.parse(text, table: library.timetables[0], profile: library.timeProfile)
    let item = try reply.todos[0].materialize()
    #expect(item.deadline == todoDate("2026-10-23T15:59:00Z"))
    #expect(item.source == .assistant)
    #expect(item.importance == .high)
    #expect(try reply.todos[1].materialize().deadline == nil)
    #expect(try reply.todos[1].materialize().importance == .normal)
}

@Test func malformedAITodosAreRejectedBeforeAnyWrite() throws {
    let library = AppData.fresh()
    for fields in [#"{"title":"","deadline":null}"#, #"{"title":"报告","deadline":"下周五"}"#, #"{"title":"报告","importance":"urgent"}"#] {
        let payload = "{\"message\":\"添加\",\"applyDirectly\":true,\"todos\":[" + fields + "]}"
        #expect(throws: (any Error).self) { try AssistantReply.parse(payload, table: library.timetables[0], profile: library.timeProfile) }
    }
    let ambiguous = #"{"message":"哪一天？","applyDirectly":true,"questions":[{"title":"日期","options":["周五","周六"]}],"todos":[{"title":"报告"}]}"#
    #expect(throws: (any Error).self) { try AssistantReply.parse(ambiguous, table: library.timetables[0], profile: library.timeProfile) }
}

@Test func duplicateAndBlankStoredTodosFailValidation() {
    var library = AppData.fresh()
    let item = TodoItem(title: "报告")
    library.todos = [item, item]
    #expect(throws: (any Error).self) { try library.validate() }
    library.todos = [TodoItem(title: " \n ")]
    #expect(throws: (any Error).self) { try library.validate() }
}

@Test func taskCardUrgencyTracksExactDeadlineCompletionAndCalendarDays() {
    let now = todoDate("2026-10-22T09:00:00Z")
    var item = TodoItem(title: "报告", deadline: todoDate("2026-10-22T08:59:00Z"))
    #expect(item.urgencyLevel(on: now, calendar: todoCalendar) == .overdue)
    item.deadline = todoDate("2026-10-22T23:59:00Z")
    #expect(item.urgencyLevel(on: now, calendar: todoCalendar) == .today)
    item.deadline = todoDate("2026-10-25T23:59:00Z")
    #expect(item.urgencyLevel(on: now, calendar: todoCalendar) == .soon)
    item.deadline = todoDate("2026-10-26T00:00:00Z")
    #expect(item.urgencyLevel(on: now, calendar: todoCalendar) == .upcoming)
    item.deadline = nil
    #expect(item.urgencyLevel(on: now, calendar: todoCalendar) == .unscheduled)
    item.completedAt = now
    #expect(item.urgencyLevel(on: now, calendar: todoCalendar) == .completed)
}

@Test func rankedMatchesBaselineOrderingAndTieBreakers() {
    let now = todoDate("2026-10-22T14:30:00Z")
    let day = todoDate("2026-10-22T09:00:00Z")
    let createdEarlier = todoDate("2026-10-20T08:00:00Z")
    let createdLater = todoDate("2026-10-21T08:00:00Z")
    let idLow = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let idHigh = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!

    // Same score (normal 20 + today 80 = 100), different deadlines on same day -> earlier deadline first
    let todayMorning = TodoItem(id: UUID(uuidString: "00000000-0000-0000-0000-000000000010")!, title: "上午截止", deadline: todoDate("2026-10-22T10:00:00Z"), importance: .normal, createdAt: createdLater)
    let todayEvening = TodoItem(id: UUID(uuidString: "00000000-0000-0000-0000-000000000011")!, title: "晚上截止", deadline: todoDate("2026-10-22T22:00:00Z"), importance: .normal, createdAt: createdEarlier)
    // Same score (high 40 + 0 = 40): far deadline (non-nil) beats undated (nil -> .distantFuture)
    let farDeadline = TodoItem(id: UUID(uuidString: "00000000-0000-0000-0000-000000000012")!, title: "远期重要", deadline: todoDate("2026-11-15T12:00:00Z"), importance: .high, createdAt: createdLater)
    let undatedEarly = TodoItem(id: UUID(uuidString: "00000000-0000-0000-0000-000000000013")!, title: "无期限早建", deadline: nil, importance: .high, createdAt: createdEarlier)
    // Same score, same nil deadline, same createdAt -> id.uuidString ascending
    let tieIdLow = TodoItem(id: idLow, title: "同分同时间A", deadline: nil, importance: .high, createdAt: createdLater)
    let tieIdHigh = TodoItem(id: idHigh, title: "同分同时间B", deadline: nil, importance: .high, createdAt: createdLater)
    // Excluded items
    let completed = TodoItem(title: "已完成", deadline: todoDate("2026-10-21T10:00:00Z"), importance: .high, createdAt: createdEarlier, completedAt: now)
    let futureCreated = TodoItem(title: "明天创建", deadline: todoDate("2026-10-22T11:00:00Z"), importance: .high, createdAt: todoDate("2026-10-23T00:00:00Z"))

    let input = [tieIdHigh, futureCreated, undatedEarly, todayEvening, completed, tieIdLow, farDeadline, todayMorning]
    let ranked = TodoItem.ranked(input, on: day, calendar: todoCalendar)
    #expect(ranked.map(\.id) == [todayMorning.id, todayEvening.id, farDeadline.id, undatedEarly.id, tieIdLow.id, tieIdHigh.id])

    let baseline = input.filter { $0.completedAt == nil && todoCalendar.startOfDay(for: $0.createdAt) <= todoCalendar.startOfDay(for: day) }.sorted {
        let left = $0.score(on: day, calendar: todoCalendar), right = $1.score(on: day, calendar: todoCalendar)
        if left != right { return left > right }
        if $0.deadline != $1.deadline { return ($0.deadline ?? .distantFuture) < ($1.deadline ?? .distantFuture) }
        if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
        return $0.id.uuidString < $1.id.uuidString
    }
    #expect(ranked == baseline)
}

@Test func rankedHandlesDaylightSavingSpringForwardAndFallBack() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!

    // Spring-forward: 2026-03-08 (23-hour day)
    let springDay = todoDate("2026-03-08T00:30:00-08:00")
    let springTomorrow = TodoItem(title: "春令时次日", deadline: todoDate("2026-03-09T00:15:00-07:00"), importance: .normal, createdAt: springDay)
    let springSameDay = TodoItem(title: "春令时当天", deadline: todoDate("2026-03-08T23:30:00-07:00"), importance: .normal, createdAt: springDay)
    let springStart = calendar.startOfDay(for: springDay)
    #expect(springTomorrow.score(fromDayStart: springStart, calendar: calendar) == springTomorrow.score(on: springDay, calendar: calendar))
    #expect(springTomorrow.score(on: springDay, calendar: calendar) == 80)
    #expect(TodoItem.ranked([springTomorrow, springSameDay], on: springDay, calendar: calendar).map(\.id) == [springSameDay.id, springTomorrow.id])

    // Fall-back: 2026-11-01 (25-hour day)
    let fallDay = todoDate("2026-11-01T00:30:00-07:00")
    let fallTomorrow = TodoItem(title: "冬令时次日", deadline: todoDate("2026-11-02T00:15:00-08:00"), importance: .normal, createdAt: fallDay)
    let fallSameDay = TodoItem(title: "冬令时当天", deadline: todoDate("2026-11-01T23:30:00-08:00"), importance: .normal, createdAt: fallDay)
    let fallStart = calendar.startOfDay(for: fallDay)
    #expect(fallTomorrow.score(fromDayStart: fallStart, calendar: calendar) == fallTomorrow.score(on: fallDay, calendar: calendar))
    #expect(fallTomorrow.score(on: fallDay, calendar: calendar) == 80)
    #expect(TodoItem.ranked([fallTomorrow, fallSameDay], on: fallDay, calendar: calendar).map(\.id) == [fallSameDay.id, fallTomorrow.id])
}

@Test func rankedBenchmarkComparedToBaseline() {
    let day = todoDate("2026-10-22T09:00:00Z")
    let importances: [TodoImportance] = [.low, .normal, .high]
    let todos: [TodoItem] = (0..<1_000).map { index in
        let created = day.addingTimeInterval(Double(-((index % 15) * 86400) + (index % 20 == 0 ? 16 * 86400 : 0)))
        let deadline: Date? = index % 4 == 0 ? nil : day.addingTimeInterval(Double((index % 14 - 3) * 86400 + (index % 24) * 1800))
        let completed: Date? = index % 10 == 0 ? day : nil
        return TodoItem(title: "任务 \(index)", deadline: deadline, importance: importances[index % 3], createdAt: created, completedAt: completed)
    }

    let clock = ContinuousClock()
    var baselineResult: [TodoItem] = []
    let baselineElapsed = clock.measure {
        baselineResult = todos.filter { $0.completedAt == nil && todoCalendar.startOfDay(for: $0.createdAt) <= todoCalendar.startOfDay(for: day) }.sorted {
            let left = $0.score(on: day, calendar: todoCalendar), right = $1.score(on: day, calendar: todoCalendar)
            if left != right { return left > right }
            if $0.deadline != $1.deadline { return ($0.deadline ?? .distantFuture) < ($1.deadline ?? .distantFuture) }
            if $0.createdAt != $1.createdAt { return $0.createdAt < $1.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    var optimizedResult: [TodoItem] = []
    let optimizedElapsed = clock.measure {
        optimizedResult = TodoItem.ranked(todos, on: day, calendar: todoCalendar)
    }

    #expect(optimizedResult == baselineResult)
    #expect(baselineElapsed >= .zero && optimizedElapsed >= .zero)
    print("[Benchmark TodoItem.ranked (1,000 todos)] baseline=\(baselineElapsed) optimized=\(optimizedElapsed)")
}
