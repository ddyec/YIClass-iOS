import Foundation
import Testing
@testable import YIClassCore

private func upcomingDate(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
private var upcomingCalendar: Calendar {
    var value = Calendar(identifier: .gregorian); value.timeZone = TimeZone(secondsFromGMT: 0)!
    return value
}

@Test func nextClassSearchesWholeSemesterSkipsHolidaysAndAlreadyStartedClasses() throws {
    let now = upcomingDate("2026-10-22T08:15:00Z")
    let lab = Course(name: "物理实验", schedules: [CourseSchedule(weekday: 4, periods: [1,2], weekPattern: [8,10,12])])
    var table = Timetable(startDate: upcomingDate("2026-08-31T00:00:00Z"), courses: [lab])
    table.holidays = [upcomingDate("2026-11-05T00:00:00Z")]
    let lessons = AssistantUpcomingCourses.nextLessons(table: table, profile: .standard, now: now, calendar: upcomingCalendar)
    #expect(lessons.count == 1)
    #expect(lessons.first?.start == upcomingDate("2026-11-19T08:00:00Z"))
    #expect(lessons.first?.end == upcomingDate("2026-11-19T09:40:00Z"))
    // The first session has begun, and the next scheduled week is a holiday.
    #expect(AssistantTools.needsLookup("下次实验课要交报告"))
    #expect(AssistantTools.needsLookup("下节课前要完成"))
}

@Test func courseRelativeDeadlineUsesLocalNextClassInsteadOfModelDate() throws {
    let now = upcomingDate("2026-10-22T06:00:00Z")
    let lab = Course(name: "化学实验", schedules: [CourseSchedule(weekday: 4, periods: [1,2], weekPattern: [8,9])])
    let table = Timetable(startDate: upcomingDate("2026-08-31T00:00:00Z"), courses: [lab])
    let payload = "{\"title\":\"交实验报告\",\"deadline\":\"2026-12-31T00:00:00Z\",\"nextCourseID\":\"\(lab.id)\"}"
    let proposal = try JSONDecoder().decode(AssistantTodo.self, from: Data(payload.utf8))
    let item = try proposal.materialize(now: now, table: table, profile: .standard, calendar: upcomingCalendar)
    #expect(item.deadline == upcomingDate("2026-10-22T08:00:00Z"))
    #expect(item.notes.contains("化学实验"))
    var changed = TimeProfile.standard; try changed.moveStart(0, to: 510)
    #expect(try proposal.materialize(now: now, table: table, profile: changed, calendar: upcomingCalendar).deadline == upcomingDate("2026-10-22T08:30:00Z"))
}

@Test func upcomingToolReturnsEveryCandidateAndUnscheduledHasNoInventedDate() throws {
    let now = upcomingDate("2026-10-22T06:00:00Z")
    let physics = Course(name: "物理实验", schedules: [CourseSchedule(weekday: 5, periods: [3,4], weekPattern: [8])])
    let chemistry = Course(name: "化学实验", schedules: [])
    let table = Timetable(startDate: upcomingDate("2026-08-31T00:00:00Z"), courses: [physics, chemistry])
    let args = try JSONEncoder().encode(["courseIDs": [physics.id.uuidString, chemistry.id.uuidString]])
    let data = try JSONSerialization.data(withJSONObject: ["id": "next", "type": "function", "function": ["name": "get_next_course_lessons", "arguments": String(decoding: args, as: UTF8.self)]])
    let call = try JSONDecoder().decode(ChatToolCall.self, from: data)
    let response = try AssistantTools.execute(call, table: table, profile: .standard, calendar: upcomingCalendar, now: now)
    struct Record: Decodable { var courseID: UUID; var next: UpcomingCourseLesson? }
    let decoder = JSONCoding.decoder()
    let records = try decoder.decode([Record].self, from: Data(response.utf8))
    #expect(records.count == 2)
    #expect(records.first(where: { $0.courseID == physics.id })?.next?.start == upcomingDate("2026-10-23T10:00:00Z"))
    #expect(records.first(where: { $0.courseID == chemistry.id })?.next == nil)
    let proposal = try JSONDecoder().decode(AssistantTodo.self, from: Data("{\"title\":\"报告\",\"nextCourseID\":\"\(chemistry.id)\"}".utf8))
    #expect(throws: (any Error).self) { try proposal.materialize(now: now, table: table, profile: .standard, calendar: upcomingCalendar) }
    #expect(AssistantUpcomingCourses.nextLessons(table: table, profile: .standard, now: upcomingDate("2027-01-30T00:00:00Z"), calendar: upcomingCalendar).isEmpty)
}

@Test func nextClassFollowsDateMovesInsteadOfOriginalWeekday() throws {
    let lab = Course(name: "实验课", schedules: [CourseSchedule(weekday: 4, periods: [5,6], weekPattern: [8,9])])
    let table = Timetable(startDate: upcomingDate("2026-08-31T00:00:00Z"), courses: [lab])
    let moves = try JSONDecoder().decode([AssistantDateMove].self, from: Data(#"[{"from":"2026-10-22","to":"2026-10-24","targetOriginal":"keep"}]"#.utf8))
    let moved = try AssistantDateEdits.applying(moves, to: table, calendar: upcomingCalendar)
    let now = upcomingDate("2026-10-22T06:00:00Z")
    let lessons = AssistantUpcomingCourses.nextLessons(table: moved, profile: .standard, now: now, calendar: upcomingCalendar)
    #expect(lessons.first?.start == upcomingDate("2026-10-24T14:00:00Z"))
    let ledger = AssistantUpcomingCourses.ledger(table: moved, profile: .standard, now: now, calendar: upcomingCalendar)
    #expect(ledger.contains("2026-10-24T14:00:00Z"))
}

@Test func nextLessonsByCourseIDAndMaterializeParityAcrossTiesHolidaysMovesAndProfiles() throws {
    let now = upcomingDate("2026-09-07T08:15:00Z") // Week 2 Monday, after period 1 starts at 08:00
    let tieIDLow = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    let tieIDHigh = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
    let multiDay = Course(
        name: "离散数学",
        location: "二教201",
        schedules: [
            CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1, 2, 3]), // Week 2 Mon already started
            CourseSchedule(weekday: 4, periods: [3, 4], weekPattern: [2, 3]),    // Week 2 Thu 10:00 (holiday below)
            CourseSchedule(weekday: 5, periods: [1, 2], weekPattern: [2, 3])     // Week 2 Fri 08:00 (expected)
        ]
    )
    let tieA = Course(id: tieIDLow, name: "算法A", location: "一教101", schedules: [CourseSchedule(weekday: 3, periods: [1, 2], weekPattern: [2, 3])])
    let tieB = Course(id: tieIDHigh, name: "算法B", location: "一教102", schedules: [CourseSchedule(weekday: 3, periods: [1, 2], weekPattern: [2, 3])])
    let unscheduled = Course(name: "线上选修", schedules: [])
    let ended = Course(name: "导论", schedules: [CourseSchedule(weekday: 2, periods: [1, 2], weekPattern: [1])])

    var table = Timetable(
        startDate: upcomingDate("2026-08-31T00:00:00Z"),
        totalWeeks: 20,
        holidays: [upcomingDate("2026-09-10T00:00:00Z")], // Week 2 Thursday
        courses: [multiDay, tieB, tieA, unscheduled, ended]
    )

    // Move Week 2 Friday's multiDay class to Week 2 Saturday
    let moves = try JSONDecoder().decode([AssistantDateMove].self, from: Data(#"[{"from":"2026-09-11","to":"2026-09-12","targetOriginal":"keep"}]"#.utf8))
    table = try AssistantDateEdits.applying(moves, to: table, calendar: upcomingCalendar)

    var customProfile = TimeProfile.standard
    try customProfile.moveStart(0, to: 510) // Period 1 starts at 08:30

    let byID = AssistantUpcomingCourses.nextLessonsByCourseID(table: table, profile: customProfile, now: now, calendar: upcomingCalendar)
    let ordered = AssistantUpcomingCourses.nextLessons(table: table, profile: customProfile, now: now, calendar: upcomingCalendar)

    // Parity between dictionary and sorted list, including tie-breaking by courseID.uuidString
    #expect(byID.count == 3)
    #expect(ordered.count == 3)
    #expect(byID[unscheduled.id] == nil)
    #expect(byID[ended.id] == nil)
    // Week 2 Mon 08:30 > 08:15 now! With customProfile period 1 moved to 08:30, multiDay on Mon 08:30 is still upcoming.
    #expect(byID[multiDay.id]?.start == upcomingDate("2026-09-07T08:30:00Z"))
    #expect(ordered.map(\.courseID) == [multiDay.id, tieIDLow, tieIDHigh])
    for lesson in ordered {
        #expect(byID[lesson.courseID] == lesson)
    }

    // With standard profile (period 1 at 08:00 <= 08:15), multiDay skips Mon (started) and Thu (holiday) and picks moved Sat
    let standardByID = AssistantUpcomingCourses.nextLessonsByCourseID(table: table, profile: .standard, now: now, calendar: upcomingCalendar)
    let standardOrdered = AssistantUpcomingCourses.nextLessons(table: table, profile: .standard, now: now, calendar: upcomingCalendar)
    #expect(standardByID[multiDay.id]?.start == upcomingDate("2026-09-12T08:00:00Z"))
    #expect(standardOrdered.map(\.courseID) == [tieIDLow, tieIDHigh, multiDay.id])

    // Parity between materialize(upcomingLessons:) and materialize() fallback
    for course in [multiDay, tieA, tieB] {
        let payload = "{\"title\":\"作业\",\"notes\":\"提前准备\",\"nextCourseID\":\"\(course.id)\"}"
        let proposal = try JSONDecoder().decode(AssistantTodo.self, from: Data(payload.utf8))
        let precomputed = try proposal.materialize(now: now, table: table, profile: .standard, calendar: upcomingCalendar, upcomingLessons: standardByID)
        let fallback = try proposal.materialize(now: now, table: table, profile: .standard, calendar: upcomingCalendar)
        #expect(precomputed.deadline == fallback.deadline)
        #expect(precomputed.notes == fallback.notes)
        #expect(precomputed.title == fallback.title)
    }

    // Precomputed map still throws exact failure for unscheduled/ended courses
    for missing in [unscheduled, ended] {
        let proposal = try JSONDecoder().decode(AssistantTodo.self, from: Data("{\"title\":\"报告\",\"nextCourseID\":\"\(missing.id)\"}".utf8))
        #expect(throws: AppFailure.self) {
            _ = try proposal.materialize(now: now, table: table, profile: .standard, calendar: upcomingCalendar, upcomingLessons: standardByID)
        }
    }
}

@Test func nextLessonsExitsEarlyAfterResolvingAllCandidateCourses() {
    let now = upcomingDate("2026-09-07T06:00:00Z") // Week 2 Monday 06:00
    let courseWeek2 = Course(name: "高等数学", schedules: [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: Array(1...20))])
    let courseWeek3 = Course(name: "大学物理", schedules: [CourseSchedule(weekday: 3, periods: [3, 4], weekPattern: [3, 5, 7, 9, 11, 13, 15, 17, 19])])
    let unscheduled = Course(name: "网课", schedules: [])
    let endedWeek1 = Course(name: "新生研讨", schedules: [CourseSchedule(weekday: 2, periods: [1, 2], weekPattern: [1])])
    let table = Timetable(
        startDate: upcomingDate("2026-08-31T00:00:00Z"),
        totalWeeks: 20,
        courses: [courseWeek2, courseWeek3, unscheduled, endedWeek1]
    )

    var scannedWeeks: [Int] = []
    let result = AssistantUpcomingCourses.nextLessonsByCourseID(
        table: table,
        profile: .standard,
        now: now,
        calendar: upcomingCalendar
    ) { table, week, semesterMonday, holidayDays in
        scannedWeeks.append(week)
        return ScheduleEngine.blocks(table: table, week: week, semesterMonday: semesterMonday, holidayDays: holidayDays, calendar: upcomingCalendar)
    }

    // Must stop after week 3 (not scan weeks 4...20); unscheduled & ended courses must not block early exit.
    #expect(scannedWeeks == [2, 3])
    #expect(result.count == 2)
    #expect(result[courseWeek2.id]?.start == upcomingDate("2026-09-07T08:00:00Z"))
    #expect(result[courseWeek3.id]?.start == upcomingDate("2026-09-16T10:00:00Z"))

    // When all candidate courses appear in the first remaining week, only that single week is scanned.
    let singleWeekTable = Timetable(
        startDate: upcomingDate("2026-08-31T00:00:00Z"),
        totalWeeks: 20,
        courses: [courseWeek2, unscheduled, endedWeek1]
    )
    var singleScan: [Int] = []
    let singleResult = AssistantUpcomingCourses.nextLessonsByCourseID(
        table: singleWeekTable,
        profile: .standard,
        now: now,
        calendar: upcomingCalendar
    ) { table, week, semesterMonday, holidayDays in
        singleScan.append(week)
        return ScheduleEngine.blocks(table: table, week: week, semesterMonday: semesterMonday, holidayDays: holidayDays, calendar: upcomingCalendar)
    }
    #expect(singleScan == [2])
    #expect(singleResult[courseWeek2.id]?.start == upcomingDate("2026-09-07T08:00:00Z"))
}

@Test func batchAssistantTodoFlowsPrecomputeUpcomingLessonsBenchmark() throws {
    let calendar = Calendar.current
    let now = Date()
    let semesterMonday = ScheduleEngine.monday(of: now, calendar: calendar)
    var courses: [Course] = []
    for i in 0..<20 {
        let weekday = (i % 5) + 1
        let startPeriod = ((i / 5) * 2) + 1
        courses.append(Course(
            name: "课程\(i + 1)",
            location: "教学楼\(i + 1)",
            schedules: [CourseSchedule(weekday: weekday, periods: [startPeriod, startPeriod + 1], weekPattern: Array(1...20))]
        ))
    }
    var holidays: [Date] = []
    for week in [2, 5, 10, 15] {
        if let day = calendar.date(byAdding: .day, value: (week - 1) * 7, to: semesterMonday) {
            holidays.append(day)
        }
    }
    let table = Timetable(startDate: semesterMonday, totalWeeks: 20, holidays: holidays, courses: courses)
    let profile = TimeProfile.standard

    var todoJSONItems: [String] = []
    var proposals: [AssistantTodo] = []
    let decoder = JSONDecoder()
    for i in 0..<100 {
        let courseID = courses[i % courses.count].id
        let itemJSON = #"{"title":"任务\#(i + 1)","nextCourseID":"\#(courseID.uuidString)"}"#
        todoJSONItems.append(itemJSON)
        proposals.append(try decoder.decode(AssistantTodo.self, from: Data(itemJSON.utf8)))
    }
    let replyJSON = #"{"message":"已整理 100 条待办","applyDirectly":false,"questions":[],"plans":[],"todos":["# + todoJSONItems.joined(separator: ",") + "]}"

    let clock = ContinuousClock()
    let parseStart = clock.now
    let reply = try AssistantReply.parse(replyJSON, table: table, profile: profile)
    let parseElapsed = clock.now - parseStart
    #expect(reply.todos.count == 100)

    let agendaStart = clock.now
    let doc = try AgendaOperations.applying(
        additions: proposals,
        todoChanges: [],
        agendaChanges: [],
        to: DayAgendaDocument(),
        table: table,
        profile: profile,
        now: now
    )
    let agendaElapsed = clock.now - agendaStart
    #expect(doc.todos.count == 100)
    let expectedByCourse = AssistantUpcomingCourses.nextLessonsByCourseID(table: table, profile: profile, now: now, calendar: calendar)
    for (index, item) in doc.todos.enumerated() {
        let course = courses[index % courses.count]
        #expect(item.deadline == expectedByCourse[course.id]?.start)
        #expect(item.notes.contains(course.name))
    }
    #expect(parseElapsed < .seconds(2))
    #expect(agendaElapsed < .seconds(2))
}
