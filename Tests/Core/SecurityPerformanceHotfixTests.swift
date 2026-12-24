import Foundation
import Testing
@testable import YIClassCore

@Test func assistantPlanPreviewCachesConflictsAndExcludesFromJSON() throws {
    let table = Timetable(courses: [
        Course(name: "高等数学", schedules: [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1, 2])])
    ])
    let existingID = table.courses[0].id
    let raw = """
    {"message":"方案","applyDirectly":false,"questions":[],"plans":[{"title":"加入冲突课","explanation":"测试","courses":[
        {"id":"\(existingID.uuidString)","name":"高等数学","location":"","teacher":"","schedules":[{"weekday":1,"periods":[1,2],"weekPattern":[1,2]}]},
        {"name":"大学物理","location":"致明楼","teacher":"","schedules":[{"weekday":1,"periods":[2,3],"weekPattern":[2,3]}]}
    ]}]}
    """
    let reply = try AssistantReply.parse(raw, table: table, profile: .standard)
    #expect(reply.planPreviews.count == 1)
    let preview = reply.planPreviews[0]
    #expect(preview.uniqueCourseCount == 2)
    #expect(preview.conflictCount == 1)
    #expect(preview.conflicts.first?.title == "高等数学 × 大学物理")

    let encoded = try JSONEncoder().encode(reply)
    let json = String(decoding: encoded, as: UTF8.self)
    #expect(!json.contains("planPreviews"))
}

@Test func assistantSafetyPolicyRequiresExplicitReviewForUntrustedAndDeletions() throws {
    #expect(AssistantSafetyPolicy.shouldModifyCurrentTimetable(importMode: true, sourceText: "调课通知：调整本周课表") == false)
    #expect(AssistantSafetyPolicy.shouldModifyCurrentTimetable(importMode: false, sourceText: "普通文本") == true)

    let keptID = UUID()
    let deletedID = UUID()
    let safePlan = AssistantPlan(title: "调整", explanation: "测试", courses: [
        CourseTransfer(course: Course(id: keptID, name: "数学", schedules: [CourseSchedule(weekday: 1, periods: [1], weekPattern: [1])]))
    ])
    let deletePlan = AssistantPlan(title: "删课", explanation: "测试", courses: [], deletedCourseIDs: [deletedID])
    let directReply = AssistantReply(message: "已删除课程", applyDirectly: true, plans: [deletePlan])

    #expect(AssistantSafetyPolicy.canAutoApply(reply: directReply, plan: safePlan, planningImport: false, fromUntrustedAttachment: false) == true)
    #expect(AssistantSafetyPolicy.canAutoApply(reply: directReply, plan: safePlan, planningImport: false, fromUntrustedAttachment: true) == false)
    #expect(AssistantSafetyPolicy.canAutoApply(reply: directReply, plan: safePlan, planningImport: true, fromUntrustedAttachment: false) == false)
    #expect(AssistantSafetyPolicy.canAutoApply(reply: directReply, plan: deletePlan, planningImport: false, fromUntrustedAttachment: false) == false)

    let notice = AssistantSafetyPolicy.interceptedReviewMessage(originalMessage: "已删除课程")
    #expect(notice.hasPrefix(AssistantSafetyPolicy.interceptedReviewNotice))
    #expect(AssistantSafetyPolicy.interceptedReviewMessage(originalMessage: notice) == notice)
}

@Test func holidayBoundsAndDeduplicationInTransferAndSchedule() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let start = DateFormatting.date(year: 2026, month: 9, day: 7, calendar: calendar)!

    // Duplicate same-day holidays deduplicate cleanly on import
    let dupJSON = """
    {"version":"3.0","name":"测试","settings":{"startDate":"2026-09-07","totalWeeks":16,"showWeekend":true,
    "holidays":["2026-09-07T08:00:00","2026-09-07T18:00:00","2026-09-08"]},
    "courses":[{"name":"高数","schedules":[{"weekday":1,"periods":[1,2],"weekPattern":[1]}]}]}
    """
    let preview = try TimetableTransfer.decode(Data(dupJSON.utf8), calendar: calendar)
    #expect(preview.table.holidays.count == 2)
    #expect(ScheduleEngine.blocks(table: preview.table, week: 1, calendar: calendar).isEmpty)

    // Oversized holiday array rejected
    let tooMany = Array(repeating: "\"2026-09-07\"", count: Timetable.maxHolidays + 1).joined(separator: ",")
    let overJSON = """
    {"version":"3.0","name":"超限","settings":{"startDate":"2026-09-07","totalWeeks":16,"holidays":[\(tooMany)]},"courses":[]}
    """
    #expect(throws: AppFailure.self) {
        _ = try TimetableTransfer.decode(Data(overJSON.utf8), calendar: calendar)
    }

    var table = Timetable(startDate: start, holidays: Array(repeating: start, count: Timetable.maxHolidays + 1))
    #expect(throws: AppFailure.self) {
        try table.validate(profile: .standard)
    }
    table.holidays = [start]
    try table.validate(profile: .standard)
}

@Test func metadataUTF8BoundsAndLegacyEscapeHatch() throws {
    let longLocation = String(repeating: "教", count: Course.maxLocationLength + 1)
    let badCourse = Course(name: "数学", location: longLocation, schedules: [CourseSchedule(weekday: 1, periods: [1], weekPattern: [1])])
    #expect(throws: AppFailure.self) {
        try badCourse.validate(profile: .standard, totalWeeks: 20)
    }
    try badCourse.validate(profile: .standard, totalWeeks: 20, enforceMetadataBounds: false)

    // Combining marks can exceed UTF-8 byte cap even with few Grapheme clusters
    let combining = "a" + String(repeating: "\u{0301}", count: 600)
    #expect(combining.count == 1)
    #expect(combining.utf8.count > Course.maxNameUTF8Bytes)
    let combiningCourse = Course(name: combining, schedules: [CourseSchedule(weekday: 1, periods: [1], weekPattern: [1])])
    #expect(throws: AppFailure.self) {
        try combiningCourse.validateMetadataBounds()
    }
}

@Test func scheduleLimitDeduplicationAndIndexedConflictsParity() throws {
    let dupSchedule = CourseSchedule(weekday: 1, periods: [2, 1], weekPattern: [3, 1])
    let sameSchedule = CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1, 3])
    let json = """
    {"version":"3.0","name":"去重","courses":[{"name":"测试课","schedules":[
        {"weekday":1,"periods":[2,1],"weekPattern":[3,1]},
        {"weekday":1,"periods":[1,2],"weekPattern":[1,3]}
    ]}]}
    """
    let decoded = try TimetableTransfer.decode(Data(json.utf8))
    #expect(dupSchedule.canonicalized() == sameSchedule.canonicalized())
    #expect(decoded.table.courses[0].schedules.count == 1)

    // Verify indexed conflicts(courses:) scales fast and matches exact details
    var courses: [Course] = []
    for i in 0..<200 {
        let day = (i % 7) + 1
        let period = (i / 7 % 10) + 1
        let week = (i / 70) + 1
        courses.append(Course(name: "课程\(i)", schedules: [CourseSchedule(weekday: day, periods: [period], weekPattern: [week])]))
    }
    #expect(ScheduleEngine.conflicts(courses: courses).isEmpty)
    #expect(ScheduleEngine.conflictCount(courses: courses) == 0)

    courses.append(Course(name: "冲突课程", schedules: [CourseSchedule(weekday: 1, periods: [1], weekPattern: [1])]))
    let conflicts = ScheduleEngine.conflicts(courses: courses)
    #expect(conflicts.count == 1)
    #expect(ScheduleEngine.conflictCount(courses: courses) == 1)
    #expect(conflicts[0].firstCourseName == "课程0")
    #expect(conflicts[0].secondCourseName == "冲突课程")
}

@Test func pdfImporterCapsSizeAndAvoidsReDoS() throws {
    let hugeColumns = Array(repeating: String(repeating: "a", count: 40_000), count: 7)
    let hugeDoc = PDFGridDocument(columns: hugeColumns, otherCourses: "")
    #expect(throws: AppFailure.self) {
        _ = try PDFTimetableImporter.parse(hugeDoc, template: Timetable(), profile: .standard)
    }

    let validCol = "(1-2节)1-2周/教学班:高等数学-0001/场地:A101/教师:张老师"
    let spaces = String(repeating: " ", count: 15_000)
    let redosDoc = PDFGridDocument(
        columns: [validCol, "", "", "", "", "", ""],
        otherCourses: "形势与政策\(spaces)李老师(共2周)/1-2周/线上;"
    )
    let parsed = try PDFTimetableImporter.parse(redosDoc, template: Timetable(), profile: .standard)
    #expect(parsed.courses.count == 2)
    #expect(parsed.courses[1].name == "形势与政策")
    #expect(parsed.courses[1].teacher == "李老师")
}

@Test func widgetBatchDaySchedulesMatchSingleDaySchedule() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let start = DateFormatting.date(year: 2026, month: 9, day: 7, calendar: calendar)!
    let table = Timetable(name: "测试", startDate: start, totalWeeks: 16, courses: [
        Course(name: "高数", location: "A101", schedules: [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: Array(1...16))]),
        Course(name: "英语", location: "B202", schedules: [CourseSchedule(weekday: 2, periods: [3, 4], weekPattern: Array(1...16))])
    ])
    let data = AppData(timeProfile: .standard, timetables: [table], selectedID: table.id)
    let dates = (0..<24).map { start.addingTimeInterval(Double($0) * 3600) }
    let batch = WidgetSchedule.daySchedules(data: data, for: dates, calendar: calendar)
    let single = dates.map { WidgetSchedule.daySchedule(data: data, at: $0, calendar: calendar) }
    #expect(batch == single)
}

@Test func chatMessageUniqueStableIDAndBoundedSessionPrivacyConfig() throws {
    let m1 = ChatMessage(role: "user", content: "你好")
    let m2 = ChatMessage(role: "user", content: "你好")
    #expect(m1.id != m2.id)
    let encoded = try JSONEncoder().encode(m1)
    let wire = String(decoding: encoded, as: UTF8.self)
    #expect(!wire.contains(m1.id.uuidString))

    let config = AIRemoteBoundedSession.makeSessionConfiguration()
    #expect(config.httpShouldSetCookies == false)
    #expect(config.httpCookieAcceptPolicy == .never)
    #expect(config.urlCache == nil)
    #expect(config.timeoutIntervalForResource == 190)
}
