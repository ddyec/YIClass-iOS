import Foundation
import Testing
@testable import YIClassCore

private func course(_ name: String = "数学", day: Int = 1, periods: [Int] = [1, 2], weeks: [Int] = [1, 2]) -> Course {
    Course(name: name, schedules: [CourseSchedule(weekday: day, periods: periods, weekPattern: weeks)])
}

@Test func timeProfileRejectsOverlapAndMidnightOverflow() {
    #expect(throws: AppFailure.self) {
        try TimeProfile(periods: [PeriodTime(period: 1, start: 480, end: 540), PeriodTime(period: 2, start: 530, end: 580)]).validate()
    }
    #expect(throws: AppFailure.self) {
        try TimeProfile(periods: [PeriodTime(period: 1, start: 1400, end: 1450)]).validate()
    }
}

@Test func timeProfileRequiresContiguousPeriodNumbers() {
    #expect(throws: AppFailure.self) {
        try TimeProfile(periods: [PeriodTime(period: 2, start: 480, end: 525)]).validate()
    }
}

@Test func importingLegacyFileKeepsCustomTimes() throws {
    let json = #"{"name":"旧课表","settings":{"startDate":"2026-09-01T00:00:00.000","totalWeeks":20,"maxPeriods":12},"courses":[{"name":"数学","color":4284718826,"schedules":[{"weekday":1,"periods":[1,2],"weekPattern":[1,2]}]}]}"#
    let custom = TimeProfile(periods: [PeriodTime(period: 1, start: 550, end: 590), PeriodTime(period: 2, start: 610, end: 650)])
    let table = Timetable()
    let data = AppData(timeProfile: custom, timetables: [table], selectedID: table.id)
    let preview = try TimetableTransfer.decode(Data(json.utf8))
    let imported = try TimetableTransfer.applying(preview, to: data)
    #expect(imported.timeProfile == custom)
    #expect(imported.timetables.count == 2)
    #expect(imported.timetables.last?.courses.first?.name == "数学")
    #expect(preview.warning != nil)
    #expect(Calendar.current.component(.year, from: preview.table.startDate) == 2026)
}

@Test func exportRoundTripIncludesCustomTimeProfileAndCourseIDs() throws {
    let custom = TimeProfile(periods: [PeriodTime(period: 1, start: 550, end: 590)])
    let table = Timetable(courses: [course(periods: [1])])
    let exported = try TimetableTransfer.encode(table: table, profile: custom)
    let preview = try TimetableTransfer.decode(exported)
    #expect(preview.suggestedProfile == custom)
    #expect(preview.table.courses == table.courses)
    #expect(preview.table.totalWeeks == table.totalWeeks)
}

@Test func nativeImportNeverAdoptsTimesImplicitly() throws {
    let existing = Timetable(courses: [course()])
    let original = AppData(timetables: [existing], selectedID: existing.id)
    let custom = TimeProfile(periods: [PeriodTime(period: 1, start: 600, end: 645)])
    let preview = ImportPreview(table: Timetable(courses: [course(periods: [1])]), suggestedProfile: custom)
    let next = try TimetableTransfer.applying(preview, to: original)
    #expect(next.timeProfile == .standard)
    #expect(throws: AppFailure.self) {
        // The shorter profile would hide period 2 in an existing timetable.
        _ = try TimetableTransfer.applying(preview, to: original, adoptTimes: true)
    }
    #expect(original.timeProfile == .standard)
}

@Test func newTableAndSelectionDoNotHaveTimeOverrides() throws {
    let table = Timetable(startDate: Date(timeIntervalSince1970: 1_788_220_800), totalWeeks: 16, showWeekend: false)
    var data = AppData(timeProfile: TimeProfile(periods: [PeriodTime(period: 1, start: 600, end: 645)]),
                       timetables: [table], selectedID: table.id)
    let custom = data.timeProfile
    let another = table.emptyCopy(name: "新课表")
    data.timetables.append(another); data.selectedID = another.id
    let reloaded = try JSONCoding.decoder().decode(AppData.self, from: JSONCoding.encoder().encode(data))
    try reloaded.validate()
    #expect(reloaded.timeProfile == custom)
    #expect(reloaded.selectedID == another.id)
    #expect(another.startDate == table.startDate)
    #expect(another.totalWeeks == 16)
    #expect(another.showWeekend == false)
    #expect(another.courses.isEmpty)
    #expect(another.id != table.id)
}

@Test func disjointPeriodsRenderAsSeparateBlocksAndOverlapsAreVisible() {
    let a = course("数学", periods: [1, 2, 4])
    let b = course("物理", periods: [2, 3])
    let table = Timetable(courses: [a, b])
    let blocks = ScheduleEngine.blocks(table: table, week: 1)
    #expect(blocks.count == 3)
    let groups = ScheduleEngine.overlapGroups(blocks)
    #expect(groups.count == 2)
    #expect(groups[0].count == 2)
    #expect(groups.flatMap { $0 }.count == blocks.count)
    #expect(ScheduleEngine.conflictCount(courses: [a, b]) == 1)
}

@Test func oddAndEvenWeeksDoNotConflict() {
    let a = course(weeks: [1, 3, 5])
    let b = course("物理", weeks: [2, 4, 6])
    #expect(ScheduleEngine.conflictCount(courses: [a, b]) == 0)
    #expect(ScheduleEngine.blocks(table: Timetable(courses: [a, b]), week: 2).first?.course.name == "物理")
}

@Test func conflictCountHandlesBoundaryPeriodsAndWeeks() {
    let minA = course("早一", day: 1, periods: [1], weeks: [1])
    let minB = course("早二", day: 1, periods: [1], weeks: [1])
    let maxA = course("晚一", day: 7, periods: [20], weeks: [60])
    let maxB = course("晚二", day: 7, periods: [20], weeks: [60])
    let disjointPeriod = course("不冲突节", day: 1, periods: [20], weeks: [1])
    let disjointWeek = course("不冲突周", day: 1, periods: [1], weeks: [60])
    let otherDay = course("不同天", day: 6, periods: [20], weeks: [60])
    let bit64A = course("边界64A", day: 2, periods: [64], weeks: [64])
    let bit64B = course("边界64B", day: 2, periods: [64], weeks: [64])
    let bit63 = course("边界63", day: 2, periods: [63], weeks: [63])

    #expect(ScheduleEngine.conflictCount(courses: []) == 0)
    #expect(ScheduleEngine.conflictCount(courses: [minA]) == 0)
    #expect(ScheduleEngine.conflictCount(courses: [minA, minB]) == 1)
    #expect(ScheduleEngine.conflictCount(courses: [maxA, maxB]) == 1)
    #expect(ScheduleEngine.conflictCount(courses: [minA, disjointPeriod, disjointWeek]) == 0)
    #expect(ScheduleEngine.conflictCount(courses: [maxA, otherDay]) == 0)
    #expect(ScheduleEngine.conflictCount(courses: [bit64A, bit64B]) == 1)
    #expect(ScheduleEngine.conflictCount(courses: [bit64A, bit63]) == 0)
}

@Test func conflictCountHandlesMultiScheduleCoursesAndCountsPairsOnce() {
    let a = Course(name: "高等数学", schedules: [
        CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1, 2]),
        CourseSchedule(weekday: 3, periods: [5, 6], weekPattern: [3, 4])
    ])
    let b = Course(name: "线性代数", schedules: [
        CourseSchedule(weekday: 1, periods: [2, 3], weekPattern: [2, 3]),
        CourseSchedule(weekday: 3, periods: [6, 7], weekPattern: [4, 5])
    ])
    let c = Course(name: "大学英语", schedules: [
        CourseSchedule(weekday: 3, periods: [5], weekPattern: [3])
    ])
    let unscheduled = Course(name: "军事理论", schedules: [], unscheduledWeeks: [1, 2])

    #expect(ScheduleEngine.conflictCount(courses: [a, b]) == 1)
    #expect(ScheduleEngine.conflictCount(courses: [a, b, c]) == 2)
    #expect(ScheduleEngine.conflictCount(courses: [a, b, c, unscheduled]) == 2)
}

@Test func conflictCountFallsBackForOutOfRangePeriodsAndWeeks() {
    let zeroPeriodA = course("零节A", day: 1, periods: [0], weeks: [1])
    let zeroPeriodB = course("零节B", day: 1, periods: [0], weeks: [1])
    let negativePeriod = course("负节", day: 1, periods: [-1], weeks: [1])
    let highPeriodA = course("高节A", day: 1, periods: [65], weeks: [1])
    let highPeriodB = course("高节B", day: 1, periods: [65], weeks: [1])
    let mixedPeriodA = course("混合节A", day: 1, periods: [1, 65], weeks: [1])
    let mixedPeriodB = course("混合节B", day: 1, periods: [2, 65], weeks: [1])
    let mixedPeriodC = course("混合节C", day: 1, periods: [1, 66], weeks: [1])
    let highWeekA = course("高周A", day: 2, periods: [1], weeks: [0, 65])
    let highWeekB = course("高周B", day: 2, periods: [1], weeks: [65])
    let highWeekC = course("高周C", day: 2, periods: [1], weeks: [66])
    let emptySchedule = course("空节", day: 1, periods: [], weeks: [1])

    #expect(ScheduleEngine.conflictCount(courses: [zeroPeriodA, zeroPeriodB]) == 1)
    #expect(ScheduleEngine.conflictCount(courses: [zeroPeriodA, negativePeriod]) == 0)
    #expect(ScheduleEngine.conflictCount(courses: [highPeriodA, highPeriodB]) == 1)
    #expect(ScheduleEngine.conflictCount(courses: [highPeriodA, course("一节", day: 1, periods: [1], weeks: [1])]) == 0)
    #expect(ScheduleEngine.conflictCount(courses: [mixedPeriodA, mixedPeriodB]) == 1)
    #expect(ScheduleEngine.conflictCount(courses: [mixedPeriodA, mixedPeriodC]) == 1)
    #expect(ScheduleEngine.conflictCount(courses: [highWeekA, highWeekB]) == 1)
    #expect(ScheduleEngine.conflictCount(courses: [highWeekB, highWeekC]) == 0)
    #expect(ScheduleEngine.conflictCount(courses: [zeroPeriodA, emptySchedule]) == 0)
}

@Test func conflictCountScalesForLargeTimetable() {
    let courses: [Course] = (0..<500).map { i in
        let uniqueMain = CourseSchedule(weekday: (i % 5) + 1, periods: [((i / 5) % 10) + 1], weekPattern: [(i / 50) + 1])
        let secondary: CourseSchedule
        if i < 20 {
            secondary = CourseSchedule(weekday: 6, periods: [1, 2], weekPattern: Array(1...20))
        } else {
            secondary = CourseSchedule(weekday: 7, periods: [(i % 20) + 1], weekPattern: [(i / 20) + 1])
        }
        return Course(name: "课程\(i)", schedules: [uniqueMain, secondary])
    }
    var conflicts = 0
    let elapsed = ContinuousClock().measure {
        conflicts = ScheduleEngine.conflictCount(courses: courses)
    }
    #expect(conflicts == 190)
    #expect(elapsed < .seconds(5))
}

@Test func conflictCountScalesFor500CoursesWith100SchedulesAndRejectsOverLimitImport() throws {
    // 500 non-conflicting courses with 100 schedules each (50,000 total schedules).
    // Each course claims 50 unique (weekday, period, week) slots within 1...7 x 1...64 x 1...64
    // (25,000 distinct slots total), each represented twice to exercise both per-course merging
    // and large slot-bucket indexing.
    let courses: [Course] = (0..<500).map { i in
        let schedules: [CourseSchedule] = (0..<100).map { j in
            let slotIndex = i * 50 + (j % 50)
            let weekday = (slotIndex % 7) + 1
            let period = ((slotIndex / 7) % 64) + 1
            let week = (slotIndex / (7 * 64)) + 1
            return CourseSchedule(weekday: weekday, periods: [period], weekPattern: [week])
        }
        return Course(name: "课程\(i)", schedules: schedules)
    }
    var conflicts = -1
    let elapsed = ContinuousClock().measure {
        conflicts = ScheduleEngine.conflictCount(courses: courses)
    }
    #expect(conflicts == 0)
    #expect(elapsed < .seconds(1))

    // Dense conflict bucket (>16 courses on the same slot) plus mixed in-range/out-of-range overlap
    // must count each conflicting pair exactly once.
    let denseCourses: [Course] = (0..<40).map { i in
        Course(name: "并发\(i)", schedules: [
            CourseSchedule(weekday: 1, periods: [1, 2, 65], weekPattern: [1, 2, 65]),
            CourseSchedule(weekday: 1, periods: [1, 65], weekPattern: [1, 65])
        ])
    }
    #expect(ScheduleEngine.conflictCount(courses: denseCourses) == 40 * 39 / 2)

    // Out-of-range weekday fallback also deduplicates and counts pairs once.
    let weirdDayA = Course(name: "异常天A", schedules: [
        CourseSchedule(weekday: 8, periods: [1], weekPattern: [1]),
        CourseSchedule(weekday: 8, periods: [1], weekPattern: [1])
    ])
    let weirdDayB = Course(name: "异常天B", schedules: [
        CourseSchedule(weekday: 8, periods: [1], weekPattern: [1])
    ])
    #expect(ScheduleEngine.conflictCount(courses: [weirdDayA, weirdDayB]) == 1)

    // Over-limit timetable (>5,000 total schedules) is rejected by Timetable.validate and TimetableTransfer.decode.
    let overLimitCourses: [Course] = (0..<51).map { i in
        let schedules: [CourseSchedule] = (0..<100).map { j in
            CourseSchedule(weekday: (j % 5) + 1, periods: [((j / 5) % 10) + 1], weekPattern: [(j / 50) + 1])
        }
        return Course(name: "超限\(i)", schedules: schedules)
    }
    let overLimitTable = Timetable(name: "超限课表", totalWeeks: 20, courses: overLimitCourses)
    #expect(throws: AppFailure.self) {
        try overLimitTable.validate(profile: .standard)
    }
    // Legacy local data paths pass enforceScheduleLimit: false so existing libraries can still load,
    // export, update time profiles, and import new valid timetables without locking out users.
    try overLimitTable.validate(profile: .standard, enforceScheduleLimit: false)
    let legacyData = AppData(timetables: [overLimitTable], selectedID: overLimitTable.id)
    #expect(throws: AppFailure.self) {
        try legacyData.validate()
    }
    try legacyData.validate(enforceScheduleLimit: false)
    _ = try TimetableTransfer.encode(table: overLimitTable, profile: .standard)
    _ = try legacyData.replacingTimeProfile(.standard)
    let validImport = ImportPreview(table: Timetable(name: "新课表", courses: [course()]))
    let afterImport = try TimetableTransfer.applying(validImport, to: legacyData)
    #expect(afterImport.timetables.count == 2)
    let overLimitImport = ImportPreview(table: overLimitTable)
    #expect(throws: AppFailure.self) {
        _ = try TimetableTransfer.applying(overLimitImport, to: legacyData)
    }

    let payloadCourses = overLimitCourses.map { course -> [String: Any] in
        [
            "name": course.name,
            "schedules": course.schedules.map {
                ["weekday": $0.weekday, "periods": $0.periods, "weekPattern": $0.weekPattern]
            }
        ]
    }
    let payload: [String: Any] = [
        "name": "超限导入",
        "settings": ["totalWeeks": 20],
        "courses": payloadCourses
    ]
    let jsonData = try JSONSerialization.data(withJSONObject: payload)
    #expect(jsonData.count < 10_000_000)
    #expect(throws: AppFailure.self) {
        _ = try TimetableTransfer.decode(jsonData)
    }
}

@Test func duplicateSchedulesRemainValidForLegacyAndDateEditsWhileImportDeduplicates() throws {
    let exactDuplicate = Course(name: "高数", schedules: [
        CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1, 2]),
        CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1, 2])
    ])
    try exactDuplicate.validate(profile: .standard, totalWeeks: 20)

    let reorderedDuplicate = Course(name: "线代", schedules: [
        CourseSchedule(weekday: 2, periods: [1, 2], weekPattern: [1, 3]),
        CourseSchedule(weekday: 2, periods: [2, 1], weekPattern: [3, 1])
    ])
    try reorderedDuplicate.validate(profile: .standard, totalWeeks: 20)

    // ScheduleEngine.conflictCount naturally deduplicates repeated schedules within a course.
    let overlappingOther = Course(name: "物理", schedules: [
        CourseSchedule(weekday: 1, periods: [1], weekPattern: [1])
    ])
    #expect(ScheduleEngine.conflictCount(courses: [exactDuplicate, overlappingOther]) == 1)

    // AI date move with targetOriginal == "keep" can append a matching single-week schedule; it must validate cleanly.
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let start = calendar.date(from: DateComponents(year: 2026, month: 9, day: 7))! // Monday
    let courseWithBothDays = Course(name: "高数", schedules: [
        CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1]),
        CourseSchedule(weekday: 2, periods: [1, 2], weekPattern: [1])
    ])
    let table = Timetable(name: "调课测试", startDate: start, totalWeeks: 20, courses: [courseWithBothDays])
    let move = try JSONDecoder().decode(
        AssistantDateMove.self,
        from: Data(#"{"from":"2026-09-07","to":"2026-09-08","targetOriginal":"keep"}"#.utf8)
    )
    let moved = try AssistantDateEdits.applying([move], to: table, calendar: calendar)
    try moved.validate(profile: .standard)

    // External JSON import still performs lossless deduplication.
    let json = #"{"name":"去重课表","settings":{"totalWeeks":20},"courses":[{"name":"高数","schedules":[{"weekday":1,"periods":[1,2],"weekPattern":[1,2]},{"weekday":1,"periods":[2,1],"weekPattern":[2,1]},{"weekday":3,"periods":[3,4],"weekPattern":[1,2]}]}]}"#
    let preview = try TimetableTransfer.decode(Data(json.utf8))
    #expect(preview.table.courses.count == 1)
    #expect(preview.table.courses[0].schedules.count == 2)
    #expect(preview.table.courses[0].schedules[0] == CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1, 2]))
    #expect(preview.table.courses[0].schedules[1] == CourseSchedule(weekday: 3, periods: [3, 4], weekPattern: [1, 2]))
}

@Test func holidaySuppressesOnlyThatDate() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let start = calendar.date(from: DateComponents(year: 2026, month: 9, day: 1))!
    var table = Timetable(startDate: start, courses: [course()])
    let monday = ScheduleEngine.date(week: 1, weekday: 1, table: table, calendar: calendar)
    table.holidays = [monday]
    #expect(ScheduleEngine.blocks(table: table, week: 1, calendar: calendar).isEmpty)
    #expect(ScheduleEngine.blocks(table: table, week: 2, calendar: calendar).count == 1)
}

@Test func weekCalculationsSurviveDSTAndPreSemesterDates() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    let start = calendar.date(from: DateComponents(year: 2026, month: 3, day: 2))!
    let table = Timetable(startDate: start)
    let nextMonday = calendar.date(from: DateComponents(year: 2026, month: 3, day: 9))!
    #expect(ScheduleEngine.week(on: nextMonday, table: table, calendar: calendar) == 2)
    #expect(ScheduleEngine.week(on: calendar.date(byAdding: .day, value: -1, to: start)!, table: table, calendar: calendar) == 0)
}

@Test func badAISchedulesAndDuplicateUUIDsAreRejected() {
    let table = Timetable()
    let json = #"{"message":"方案","questions":[],"plans":[{"title":"错误","explanation":"错误节次","courses":[{"name":"数学","schedules":[{"weekday":8,"periods":[1],"weekPattern":[1]}]}]}]}"#
    #expect(throws: AppFailure.self) { _ = try AssistantReply.parse(json, table: table, profile: .standard) }
    let duplicate = course()
    #expect(throws: AppFailure.self) { try Timetable(courses: [duplicate, duplicate]).validate(profile: .standard) }
}

@Test func assistantClarificationHasSelectableOptions() throws {
    let json = #"{"message":"想选哪些天？","questions":[{"title":"星期偏好","options":["工作日","周末"]}],"plans":[]}"#
    let result = try AssistantReply.parse(json, table: Timetable(), profile: .standard)
    #expect(result.questions[0].options.count == 2)
    #expect(result.plans.isEmpty)
}

@Test func assistantCannotApplyStalePlanAfterTimeOrCourseChange() throws {
    let table = Timetable(courses: [course()])
    let snapshot = PlanSnapshot(table: table, profile: .standard)
    var profile = TimeProfile.standard; profile.periods[0].start += 5
    #expect(throws: AppFailure.self) { try snapshot.check(current: table, profile: profile) }
    var changed = table; changed.courses[0].name = "新课程名"
    #expect(throws: AppFailure.self) { try snapshot.check(current: changed, profile: .standard) }
    try snapshot.check(current: table, profile: .standard)
}

@Test func whitespaceNamesEmptyWeeksAndOutOfRangePeriodsAreRejected() {
    for bad in [course("  "), course(periods: [21]), course(weeks: []), course(periods: [1, 1])] {
        #expect(throws: AppFailure.self) { try bad.validate(profile: .standard, totalWeeks: 20) }
    }
}

@Test func malformedAndOversizedImportsFailWithoutMutatingData() {
    #expect(throws: (any Error).self) { _ = try TimetableTransfer.decode(Data("not JSON".utf8)) }
    #expect(throws: AppFailure.self) { _ = try TimetableTransfer.decode(Data(repeating: 32, count: 10_000_001)) }
}

@Test func metadataStringLengthBoundsAcceptBoundaryValuesAndRejectOverLimit() throws {
    let maxTableName = String(repeating: "课", count: Timetable.maxNameLength)
    let maxCourseName = String(repeating: "数", count: Course.maxNameLength)
    let maxLocation = String(repeating: "教", count: Course.maxLocationLength)
    let maxTeacher = String(repeating: "师", count: Course.maxTeacherLength)
    let schedule = [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1, 2])]

    // Boundary lengths (both 3-byte CJK and 4-byte Unicode) and empty optional metadata are valid.
    let boundaryCourse = Course(name: maxCourseName, location: maxLocation, teacher: maxTeacher, schedules: schedule)
    let emptyOptionalCourse = Course(name: "线性代数", location: "", teacher: "", schedules: schedule)
    let maxUTF8Course = Course(
        name: String(repeating: "🎓", count: Course.maxNameLength),
        location: String(repeating: "🏫", count: Course.maxLocationLength),
        teacher: String(repeating: "🧑", count: Course.maxTeacherLength),
        schedules: schedule
    )
    #expect(maxUTF8Course.name.utf8.count == Course.maxNameUTF8Bytes)
    #expect(maxUTF8Course.location.utf8.count == Course.maxLocationUTF8Bytes)
    #expect(maxUTF8Course.teacher.utf8.count == Course.maxTeacherUTF8Bytes)
    let boundaryTable = Timetable(name: maxTableName, courses: [boundaryCourse, emptyOptionalCourse, maxUTF8Course])
    try boundaryTable.validate(profile: .standard)

    // Round-trip through TimetableTransfer encode/decode succeeds for valid boundary lengths.
    let encoded = try TimetableTransfer.encode(table: boundaryTable, profile: .standard)
    let decoded = try TimetableTransfer.decode(encoded)
    #expect(decoded.table.name == maxTableName)
    #expect(decoded.table.courses.count == 3)
    #expect(decoded.table.courses[0].location == maxLocation)
    #expect(decoded.table.courses[0].teacher == maxTeacher)
    #expect(decoded.table.courses[1].location.isEmpty)
    #expect(decoded.table.courses[1].teacher.isEmpty)

    // Over-limit character counts fail direct validation.
    let overTableName = String(repeating: "课", count: Timetable.maxNameLength + 1)
    let overCourseName = String(repeating: "数", count: Course.maxNameLength + 1)
    let overLocation = String(repeating: "教", count: Course.maxLocationLength + 1)
    let overTeacher = String(repeating: "师", count: Course.maxTeacherLength + 1)

    // Single extended grapheme cluster (count == 1) padded with combining marks exceeding UTF-8 byte bounds.
    let overByteName = "a" + String(repeating: "\u{0301}", count: Course.maxNameUTF8Bytes / 2)
    let overByteLocation = "a" + String(repeating: "\u{0301}", count: Course.maxLocationUTF8Bytes / 2)
    let overByteTeacher = "a" + String(repeating: "\u{0301}", count: Course.maxTeacherUTF8Bytes / 2)
    #expect(overByteName.count == 1 && overByteName.utf8.count == Course.maxNameUTF8Bytes + 1)
    #expect(overByteLocation.count == 1 && overByteLocation.utf8.count == Course.maxLocationUTF8Bytes + 1)
    #expect(overByteTeacher.count == 1 && overByteTeacher.utf8.count == Course.maxTeacherUTF8Bytes + 1)

    for badTableName in [overTableName, overByteName] {
        #expect(throws: AppFailure.self) {
            try Timetable(name: badTableName, courses: [emptyOptionalCourse]).validate(profile: .standard)
        }
    }
    for badCourseName in [overCourseName, overByteName] {
        #expect(throws: AppFailure.self) {
            try Course(name: badCourseName, schedules: schedule).validate(profile: .standard, totalWeeks: 20)
        }
    }
    for badLocation in [overLocation, overByteLocation] {
        #expect(throws: AppFailure.self) {
            try Course(name: "数学", location: badLocation, schedules: schedule).validate(profile: .standard, totalWeeks: 20)
        }
    }
    for badTeacher in [overTeacher, overByteTeacher] {
        #expect(throws: AppFailure.self) {
            try Course(name: "数学", teacher: badTeacher, schedules: schedule).validate(profile: .standard, totalWeeks: 20)
        }
    }

    // Over-limit values (both character count and UTF-8 bytes) fail TimetableTransfer.decode.
    let scheduleDict: [String: Any] = ["weekday": 1, "periods": [1, 2], "weekPattern": [1, 2]]
    let transferCases: [(String, String, String, String)] = [
        (overTableName, "数学", "", ""),
        (overByteName, "数学", "", ""),
        ("秋季学期", overCourseName, "", ""),
        ("秋季学期", overByteName, "", ""),
        ("秋季学期", "数学", overLocation, ""),
        ("秋季学期", "数学", overByteLocation, ""),
        ("秋季学期", "数学", "", overTeacher),
        ("秋季学期", "数学", "", overByteTeacher)
    ]
    for (tableName, courseName, location, teacher) in transferCases {
        let courseDict: [String: Any] = [
            "name": courseName,
            "location": location,
            "teacher": teacher,
            "schedules": [scheduleDict]
        ]
        let payload: [String: Any] = ["name": tableName, "courses": [courseDict]]
        let data = try JSONSerialization.data(withJSONObject: payload)
        #expect(throws: AppFailure.self) { _ = try TimetableTransfer.decode(data) }
    }

    // Over-limit course metadata (both character count and UTF-8 bytes) also fails AssistantReply.parse.
    let baseTable = Timetable()
    let aiCases: [(String, String, String)] = [
        (overCourseName, "", ""),
        (overByteName, "", ""),
        ("数学", overLocation, ""),
        ("数学", overByteLocation, ""),
        ("数学", "", overTeacher),
        ("数学", "", overByteTeacher)
    ]
    for (courseName, location, teacher) in aiCases {
        let courseDict: [String: Any] = [
            "name": courseName,
            "location": location,
            "teacher": teacher,
            "schedules": [scheduleDict]
        ]
        let planDict: [String: Any] = [
            "title": "方案",
            "explanation": "测试超长字段",
            "courses": [courseDict]
        ]
        let replyJSON: [String: Any] = [
            "message": "已调整",
            "applyDirectly": true,
            "questions": [String](),
            "plans": [planDict]
        ]
        let data = try JSONSerialization.data(withJSONObject: replyJSON)
        let text = String(decoding: data, as: UTF8.self)
        #expect(throws: AppFailure.self) { _ = try AssistantReply.parse(text, table: baseTable, profile: .standard) }
    }

    // Legacy local libraries with pre-existing long metadata still pass structural validation,
    // encode for export/AI context, support time profile updates, and allow importing valid tables.
    let legacyCourse = Course(name: "联合授课", location: overLocation, teacher: overTeacher, schedules: schedule)
    let legacyTable = Timetable(name: overTableName, courses: [legacyCourse])
    let legacyData = AppData(timetables: [legacyTable], selectedID: legacyTable.id)
    try legacyData.validate(enforceMetadataBounds: false)
    _ = try TimetableTransfer.encode(table: legacyTable, profile: .standard)
    _ = try legacyData.replacingTimeProfile(.standard)

    // Structural errors are still rejected even when enforceMetadataBounds is false.
    #expect(throws: AppFailure.self) {
        try Timetable(name: "   ", courses: [legacyCourse]).validate(profile: .standard, enforceMetadataBounds: false)
    }

    // Importing a valid new table into a legacy library succeeds, while importing an over-limit table fails.
    let validPreview = ImportPreview(table: Timetable(name: "新学期", courses: [emptyOptionalCourse]))
    let merged = try TimetableTransfer.applying(validPreview, to: legacyData)
    #expect(merged.timetables.count == 2)
    let invalidPreview = ImportPreview(table: Timetable(name: overByteName, courses: [emptyOptionalCourse]))
    #expect(throws: AppFailure.self) {
        _ = try TimetableTransfer.applying(invalidPreview, to: legacyData)
    }

    // Assistant plans on a legacy table preserve untouched legacy courses while rejecting new over-limit courses.
    let unchangedLegacyCourseDict: [String: Any] = [
        "id": legacyCourse.id.uuidString,
        "name": legacyCourse.name,
        "location": legacyCourse.location,
        "teacher": legacyCourse.teacher,
        "schedules": [scheduleDict]
    ]
    let validNewCourseDict: [String: Any] = [
        "name": "新增自习",
        "location": "图书馆",
        "teacher": "",
        "schedules": [["weekday": 2, "periods": [3, 4], "weekPattern": [1, 2]]]
    ]
    let compatibleReply: [String: Any] = [
        "message": "已新增自习",
        "applyDirectly": true,
        "questions": [String](),
        "plans": [[
            "title": "新增自习",
            "explanation": "保留既有课程",
            "courses": [unchangedLegacyCourseDict, validNewCourseDict]
        ]]
    ]
    let compatibleData = try JSONSerialization.data(withJSONObject: compatibleReply)
    let compatibleParsed = try AssistantReply.parse(String(decoding: compatibleData, as: UTF8.self), table: legacyTable, profile: .standard)
    #expect(compatibleParsed.plans.count == 1)
}

@Test func tenDefaultPeriodsAndLinkedTimeEdits() throws {
    var profile = TimeProfile.standard
    #expect(profile.counts == [4,4,2])
    let original = profile
    try profile.moveStart(0, to: 510)
    for i in profile.periods.indices {
        #expect(profile.periods[i].start == original.periods[i].start + 30)
        #expect(profile.periods[i].end == original.periods[i].end + 30)
    }
    try profile.moveEnd(0, to: 560)
    #expect(profile.periods[0].start == 510)
    #expect(profile.periods[1].start == original.periods[1].start + 35)
    let valid = profile
    #expect(throws: AppFailure.self) { try profile.moveStart(0, to: 1430) }
    #expect(profile == valid)
}

@Test func durationAndGapReflowPreserveLunchAndEveningBreaks() throws {
    var profile = TimeProfile.standard
    let lunch = profile.periods[4].start - profile.periods[3].end
    try profile.setDuration(40, gap: 5)
    #expect(profile.periods.allSatisfy { $0.end - $0.start == 40 })
    #expect(profile.periods[1].start - profile.periods[0].end == 5)
    #expect(profile.periods[4].start - profile.periods[3].end == lunch)
    try profile.resizeSessions([4,4,3], duration: 40, gap: 5)
    #expect(profile.periods.count == 11)
    #expect(profile.counts == [4,4,3])
    try profile.resizeSessions([3,3,1], duration: 40, gap: 5)
    #expect(profile.periods.map(\.period) == Array(1...7))
    #expect(profile.counts == [3,3,1])
    #expect(throws: AppFailure.self) { try profile.resizeSessions([0,0,0], duration: 45, gap: 10) }
}

@Test func widgetUsesSelectedTableAndGlobalTimeIncludingHolidayAndOddWeeks() throws {
    var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let start = calendar.date(from: DateComponents(year: 2026, month: 10, day: 19))!
    var table = Timetable(startDate: start, courses: [course(weeks: [1,3])])
    let other = Timetable(courses: [course("错误的课表")])
    var profile = TimeProfile.standard; try profile.moveStart(0, to: 540)
    var data = AppData(timeProfile: profile, timetables: [other,table], selectedID: table.id)
    let lessons = WidgetSchedule.lessons(data: data, from: start, calendar: calendar)
    #expect(lessons.count == 1)
    #expect(lessons.first?.course.name == "数学")
    #expect(calendar.component(.hour, from: lessons.first!.start) == 9)
    #expect(WidgetSchedule.lessons(data: data, from: lessons.first!.end, days: 1, calendar: calendar).isEmpty)
    table.holidays = [start]; data.timetables[1] = table
    #expect(WidgetSchedule.lessons(data: data, from: start, calendar: calendar).isEmpty)
}

@Test func suppliedPDFColumnFixturePreservesAllCoursesAndWeeks() throws {
    let url = Bundle.module.url(forResource: "timetable-grid-columns", withExtension: "json", subdirectory: "Fixtures")!
    let grid = try JSONDecoder().decode(PDFGridDocument.self, from: Data(contentsOf: url))
    let table = try PDFTimetableImporter.parse(grid, template: Timetable(showWeekend: false), profile: .standard)
    #expect(table.showWeekend)
    let expectedURL = Bundle.module.url(forResource: "timetable-grid-expected", withExtension: "json", subdirectory: "Fixtures")!
    let expected = try JSONDecoder().decode([PDFExpectedRow].self, from: Data(contentsOf: expectedURL)).sorted { $0.key < $1.key }
    #expect(PDFExpectedRow.rows(table) == expected)
    #expect(Set(table.courses.filter { !$0.schedules.isEmpty }.map(\.name)).count == 12)
    #expect(table.courses.flatMap(\.schedules).count == 21)
    #expect(table.courses.filter { $0.unscheduledWeeks != nil }.count == 5)
    let chemistry = table.courses.first { $0.name == "普通化学II" && $0.location == "致明楼_501" }
    #expect(chemistry?.schedules.first?.weekday == 5)
    #expect(chemistry?.schedules.first?.weekPattern == [4,6,8,10,12])
    let evening = table.courses.first { $0.name == "习近平新时代中国特色社会主义思想概论" && $0.location == "未排地点" }
    #expect(evening?.schedules.first?.weekday == 3)
    #expect(evening?.schedules.first?.periods == [9,10])
    #expect(evening?.schedules.first?.weekPattern == [5,7,9,11])
    let crossPage = table.courses.first { $0.name == "新时代实践教育" && $0.location == "致明楼_2号多媒体教室" }
    #expect(crossPage?.teacher == "陈海兵")
    #expect(crossPage?.schedules.first?.weekPattern == [9])
    let exported = try TimetableTransfer.encode(table: table, profile: .standard)
    #expect(try TimetableTransfer.decode(exported).table.courses == table.courses)
}

@Test func pdfTimetableImporterScalesAcross20PageSyntheticGridAndPreservesDeduplicationOrder() throws {
    // 70 distinct scheduled course keys appearing 3 times each across 7 columns (210 anchors, ~22k+ chars)
    // plus 10 unscheduled courses, matching the 20-page PDF import limit scale.
    var columns = Array(repeating: "", count: 7)
    var expectedOrder: [String] = []
    var seenKeys: Set<String> = []
    for occurrence in 0..<3 {
        for index in 0..<70 {
            let day = (index + occurrence * 2) % 7
            let startPeriod = ((index + occurrence) % 5) * 2 + 1
            let endPeriod = startPeriod + 1
            let name = "合成课程\(index / 2)"
            let location = index % 2 == 0 ? "致明楼_\(100 + index)" : "启真楼_\(200 + index)"
            let teacher = occurrence == 1 ? "教师B\(index),教师A\(index)" : "教师A\(index),教师B\(index)"
            let weekSpec = occurrence == 0 ? "1-16周" : (occurrence == 1 ? "1-15周(单)" : "2-16周(双)")
            columns[day] += "\(name)(\(startPeriod)-\(endPeriod)节)\(weekSpec)/校区:宁张路校区/场地:\(location)/教师:\(teacher)/教学班:\(name)-\(String(format: "%04d", index))/考试方式:笔试/周学时:2/总学时:32/学分:2.0/课程总学时:32\n"
        }
    }
    // Compute expected insertion order in column-major order (day 0..<7, then occurrence 0..<3, index 0..<70).
    for day in 0..<7 {
        for occurrence in 0..<3 {
            for index in 0..<70 where (index + occurrence * 2) % 7 == day {
                let name = "合成课程\(index / 2)"
                let location = index % 2 == 0 ? "致明楼_\(100 + index)" : "启真楼_\(200 + index)"
                let normalizedTeacher = "教师A\(index),教师B\(index)"
                let key = "\(name)|\(location)|\(normalizedTeacher)"
                if seenKeys.insert(key).inserted {
                    expectedOrder.append(key)
                }
            }
        }
    }
    let otherCourses = (0..<10).map { i in
        "未排课程\(i)\n教师\(i)(共8周)/1 - 8周/智慧树课程;"
    }.joined(separator: "   ")
    let grid = PDFGridDocument(columns: columns, otherCourses: otherCourses)
    #expect(grid.columns.reduce(0) { $0 + $1.count } > 20_000)

    var parsed: Timetable?
    let elapsed = try ContinuousClock().measure {
        parsed = try PDFTimetableImporter.parse(grid, template: Timetable(showWeekend: false), profile: .standard)
    }
    let table = try #require(parsed)
    let scheduled = table.courses.filter { !$0.schedules.isEmpty }
    let unscheduled = table.courses.filter { $0.unscheduledWeeks != nil }
    #expect(table.showWeekend)
    #expect(scheduled.count == 70)
    #expect(scheduled.map { "\($0.name)|\($0.location)|\($0.teacher)" } == expectedOrder)
    #expect(scheduled.allSatisfy { $0.schedules.count == 3 })
    #expect(scheduled.flatMap(\.schedules).count == 210)
    #expect(unscheduled.count == 10)
    #expect(unscheduled.map(\.name) == (0..<10).map { "未排课程\($0)" })
    #expect(unscheduled.allSatisfy { $0.unscheduledWeeks == Array(1...8) })
    #expect(elapsed < .seconds(5))
}

@Test func AIUnscheduledCoursesAndNewIDsSurvivePreview() throws {
    let json = #"{"message":"导入预览","questions":[],"plans":[{"title":"课表","explanation":"未排时间的课程单独保留","courses":[{"name":"军事理论","teacher":"测试教师","schedules":[],"unscheduledWeeks":[1,2,3]}]}]}"#
    let reply = try AssistantReply.parse(json, table: Timetable(), profile: .standard)
    #expect(reply.plans[0].courses[0].id != nil)
    let first = try reply.plans[0].proposedTable(from: Timetable(), profile: .standard)
    let second = try reply.plans[0].proposedTable(from: Timetable(), profile: .standard)
    #expect(first.courses == second.courses)
    #expect(first.courses[0].unscheduledWeeks == [1,2,3])
    #expect(ScheduleEngine.blocks(table: first, week: 1).isEmpty)
}

@Test func resizingSessionsRemapsCoursePeriodsAndRejectsDeletingUsedPeriod() throws {
    let table = Timetable(courses: [course("下午课", periods: [5,6]), course("晚课", periods: [9,10])])
    let data = AppData(timetables: [table], selectedID: table.id)
    var profile = data.timeProfile
    try profile.resizeSessions([3,4,2], duration: 45, gap: 10)
    let next = try data.replacingTimeProfile(profile)
    #expect(next.timetables[0].courses[0].schedules[0].periods == [4,5])
    #expect(next.timetables[0].courses[1].schedules[0].periods == [8,9])
    try profile.resizeSessions([3,4,1], duration: 45, gap: 10)
    #expect(throws: AppFailure.self) { _ = try data.replacingTimeProfile(profile) }
    #expect(data.timeProfile == .standard)
}

@Test func assistantReceivesDeviceLocalTodayTomorrowAndSemesterWeek() throws {
    var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let start = calendar.date(from: DateComponents(year: 2026, month: 8, day: 31))!
    let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 22, hour: 8, minute: 15))!
    let context = try AssistantPrompt.context(table: Timetable(startDate: start), profile: .standard, now: now, calendar: calendar)
    #expect(context.contains("2026-10-22 08:15（周四）"))
    #expect(context.contains("Asia/Shanghai"))
    #expect(context.contains("今天为第 8 周"))
    #expect(context.contains("2026-10-23=第8周/星期5"))
    #expect(context.contains("2026-10-26=第9周/星期1"))
}

@Test func directAIChangeAllowsEmptyLocationAndPersistsWithoutPreview() throws {
    let json = #"{"message":"今天的英语课已取消，其他周保留。","applyDirectly":true,"questions":[],"plans":[{"title":"取消今天","explanation":"只移除第8周","courses":[{"name":"英语","location":"","teacher":"","schedules":[{"weekday":4,"periods":[1,2],"weekPattern":[7,9]}]}]}]}"#
    let table = Timetable(startDate: Date(timeIntervalSince1970: 1_788_134_400), courses: [course("英语", day: 4, weeks: [7,8,9])])
    let reply = try AssistantReply.parse(json, table: table, profile: .standard)
    #expect(reply.applyDirectly == true)
    let changed = try reply.plans[0].proposedTable(from: table, profile: .standard)
    #expect(changed.courses[0].location.isEmpty)
    #expect(changed.courses[0].schedules[0].weekPattern == [7,9])
    let data = AppData(timetables: [changed], selectedID: changed.id)
    let restored = try JSONCoding.decoder().decode(AppData.self, from: JSONCoding.encoder().encode(data))
    #expect(restored == data)
    let invalid = #"{"message":"含糊","applyDirectly":true,"questions":[{"title":"哪门课","options":["A","B"]}],"plans":[]}"#
    #expect(throws: AppFailure.self) { _ = try AssistantReply.parse(invalid, table: table, profile: .standard) }
}

@Test func assistantAcceptsConversationWithoutPlanButRejectsIncompleteEdits() throws {
    let table = Timetable()
    let greeting = try AssistantReply.parse("你好，请告诉我想调整的课程。", table: table, profile: .standard)
    #expect(greeting.plans.isEmpty && greeting.applyDirectly == false)
    let shortJSON = try AssistantReply.parse(#"{"message":"你好"}"#, table: table, profile: .standard)
    #expect(shortJSON.questions.isEmpty && shortJSON.plans.isEmpty)
    #expect(throws: AppFailure.self) {
        _ = try AssistantReply.parse(#"{"message":"已调整","applyDirectly":true,"plans":[{"title":"调课"}]}"#, table: table, profile: .standard)
    }
    #expect(throws: AppFailure.self) { _ = try AssistantReply.parse("{\"message\":", table: table, profile: .standard) }
}

@Test func originalImageIsEncodedAsMultimodalUserContentWithoutChangingBytes() throws {
    let original = Data([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4])
    let message = ChatMessage(role: "user", content: "请按原图调课", images: [ChatImage(data: original, mimeType: "image/png")])
    let encoded = try JSONEncoder().encode(message)
    let root = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    let parts = try #require(root["content"] as? [[String: Any]])
    #expect(parts.count == 2 && parts[0]["type"] as? String == "text")
    let image = try #require(parts[1]["image_url"] as? [String: String])
    #expect(image["url"] == "data:image/png;base64," + original.base64EncodedString())
    #expect(image["detail"] == "high")
    let restored = try JSONDecoder().decode(ChatMessage.self, from: encoded)
    #expect(restored.images.first?.data == original)
    let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(ChatMessage(role: "user", content: "你好"))) as! [String: Any]
    #expect(plain["content"] as? String == "你好")
}

@Test func chatMessageKeepsUniqueStableIDsAndPreservesWireJSON() throws {
    var first = ChatMessage(role: "user", content: "请按这份资料调整当前课表。")
    let second = ChatMessage(role: "user", content: "请按这份资料调整当前课表。")
    let originalID = first.id
    #expect(first.id != second.id)
    first.content = "修改后的内容"
    #expect(first.id == originalID)

    let encodedFirst = try JSONEncoder().encode(second)
    let jsonObject = try #require(JSONSerialization.jsonObject(with: encodedFirst) as? [String: Any])
    #expect(jsonObject["id"] == nil)
    #expect(Set(jsonObject.keys) == ["role", "content"])
    #expect(jsonObject["role"] as? String == "user")
    #expect(jsonObject["content"] as? String == "请按这份资料调整当前课表。")

    let decodedA = try JSONDecoder().decode(ChatMessage.self, from: encodedFirst)
    let decodedB = try JSONDecoder().decode(ChatMessage.self, from: encodedFirst)
    #expect(decodedA.id != decodedB.id)
    #expect(decodedA.id != second.id)
    #expect(decodedA.role == second.role && decodedA.content == second.content)
}

@Test func deepSeekRequestUsesVisionModelAndDisablesUnboundedThinking() throws {
    let messages = [ChatMessage(role: "user", content: "你好")]
    let request = AIChatRequest(model: "deepseek-chat", messages: messages, maxTokens: 16384, endpoint: URL(string: "https://api.deepseek.com/chat/completions")!)
    let body = try JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as! [String: Any]
    #expect(body["model"] as? String == "deepseek-flash")
    #expect((body["thinking"] as? [String: String])?["type"] == "disabled")
    #expect((body["response_format"] as? [String: String])?["type"] == "json_object")
    let custom = AIChatRequest(model: "my-vision", messages: messages, maxTokens: 16384, endpoint: URL(string: "https://example.com/v1/chat/completions")!)
    let customBody = try JSONSerialization.jsonObject(with: JSONEncoder().encode(custom)) as! [String: Any]
    #expect(customBody["model"] as? String == "my-vision")
    #expect(customBody["thinking"] == nil && customBody["response_format"] == nil)
}

@Test func remoteResponseHandlesTruncationAndMissingContentWithoutRawDecodingErrors() throws {
    let plain = Data(#"{"choices":[{"message":{"content":"你好"},"finish_reason":"stop"}]}"#.utf8)
    #expect(try AIChatResponse.text(from: plain) == "你好")
    let truncated = Data(#"{"choices":[{"message":{"content":null},"finish_reason":"length"}]}"#.utf8)
    #expect(throws: AITransportFailure.self) { _ = try AIChatResponse.text(from: truncated) }
    let empty = Data(#"{"choices":[{"message":{"reasoning_content":"thinking"},"finish_reason":"stop"}]}"#.utf8)
    #expect(throws: AppFailure.self) { _ = try AIChatResponse.text(from: empty) }
    #expect(throws: AppFailure.self) { _ = try AIChatResponse.text(from: Data("{}".utf8)) }
}

@Test func lessonRemindersUseSelectedTableGlobalTimeHolidaysAndFutureTriggers() throws {
    var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let monday = calendar.date(from: DateComponents(year: 2026, month: 10, day: 19))!
    let now = calendar.date(byAdding: .hour, value: 8, to: monday)!
    let english = Course(name: "英语", location: "教学楼203", schedules: [CourseSchedule(weekday: 1, periods: [1,2], weekPattern: [1,2,3])])
    var table = Timetable(startDate: monday, holidays: [calendar.date(byAdding: .day, value: 7, to: monday)!], courses: [english])
    let other = Timetable(startDate: monday, courses: [course("其他课表", day: 1, weeks: [1,2,3])])
    var data = AppData(timetables: [other, table], selectedID: table.id)
    try data.timeProfile.moveStart(0, to: 510)
    let reminders = LessonReminderPlanner.reminders(data: data, now: now, calendar: calendar)
    #expect(reminders.count == 2)
    #expect(reminders[0].tableID == table.id && reminders[0].courseID == english.id)
    #expect(reminders[0].date == calendar.date(bySettingHour: 8, minute: 20, second: 0, of: monday))
    #expect(reminders[0].body.contains("教学楼203"))
    let fiveMinutes = LessonReminderPlanner.reminders(data: data, now: now, leadMinutes: 5, calendar: calendar)
    #expect(fiveMinutes[0].id == reminders[0].id && fiveMinutes[0].date.timeIntervalSince(reminders[0].date) == 300)
    let late = LessonReminderPlanner.reminders(data: data, now: calendar.date(bySettingHour: 8, minute: 25, second: 0, of: monday)!, calendar: calendar)
    #expect(late.count == 1)
    table.courses = []
    data.timetables[1] = table
    #expect(LessonReminderPlanner.reminders(data: data, now: now, calendar: calendar).isEmpty)
}

@Test func lessonReminderQueueIsBoundedAndFollowsChangedCourseTimes() throws {
    var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let monday = calendar.date(from: DateComponents(year: 2026, month: 10, day: 19))!
    let lessons = (1...7).map { day in Course(name: "课程\(day)", schedules: [CourseSchedule(weekday: day, periods: [1,2], weekPattern: Array(1...60))]) }
    let table = Timetable(startDate: monday, totalWeeks: 60, courses: lessons)
    var data = AppData(timetables: [table], selectedID: table.id)
    let old = LessonReminderPlanner.reminders(data: data, now: monday, limit: 1000, calendar: calendar)
    #expect(old.count == 60 && Set(old.map(\.id)).count == 60)
    try data.timeProfile.moveStart(0, to: 540)
    let changed = LessonReminderPlanner.reminders(data: data, now: monday, calendar: calendar)
    #expect(changed[0].date.timeIntervalSince(old[0].date) == 3600)
    #expect(changed[0].id != old[0].id)
}

@Test func compactEncoderRoundTripsAndReducesSizeWhileExportStaysPrettyPrinted() throws {
    let start = Date(timeIntervalSince1970: 1_788_220_800)
    let courses = (1...8).map { index in
        Course(name: "课程 \(index)", location: "教学楼 \(index)01", teacher: "教师 \(index)",
               schedules: [CourseSchedule(weekday: ((index - 1) % 5) + 1, periods: [1, 2], weekPattern: Array(1...16))])
    }
    let table = Timetable(name: "秋季学期", startDate: start, totalWeeks: 20, showWeekend: true, courses: courses)
    let data = AppData(timetables: [table], selectedID: table.id)
    let pretty = try JSONCoding.encoder().encode(data)
    let compact = try JSONCoding.compactEncoder().encode(data)
    #expect(compact.count < pretty.count)
    #expect(!compact.contains(UInt8(ascii: "\n")))
    #expect(pretty.contains(UInt8(ascii: "\n")))
    let decoded = try JSONCoding.decoder().decode(AppData.self, from: compact)
    try decoded.validate()
    #expect(decoded == data)
    let exported = try TimetableTransfer.encode(table: table, profile: data.timeProfile)
    #expect(exported.contains(UInt8(ascii: "\n")))
    let preview = try TimetableTransfer.decode(exported)
    #expect(preview.table.courses == table.courses)
}

@Test func singlePassWeekGridDerivationMatchesPerReadBaseline() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let start = calendar.date(from: DateComponents(year: 2026, month: 9, day: 7))!
    let holiday = ScheduleEngine.date(week: 1, weekday: 4, table: Timetable(startDate: start), calendar: calendar)
    let profile = TimeProfile.standard
    let daytimePeriodCount = profile.counts[0] + profile.counts[1]

    let courses = [
        course("高等数学", day: 1, periods: [1, 2], weeks: [1, 2]),
        course("线性代数", day: 1, periods: [2, 3], weeks: [1, 2]),
        course("大学英语", day: 1, periods: [3, 4], weeks: [1, 2]),
        course("数据结构", day: 2, periods: [5, 6], weeks: [1, 2]),
        course("计算机网络", day: 3, periods: [1, 2], weeks: [1, 2]),
        course("假期课程", day: 4, periods: [1, 2], weeks: [1, 2]),
        course("操作系统", day: 5, periods: [3, 4], weeks: [1, 2]),
        course("周末晚课", day: 7, periods: [9, 10], weeks: [1, 2])
    ]

    for showWeekend in [true, false] {
        let table = Timetable(startDate: start, showWeekend: showWeekend, holidays: [holiday], courses: courses)
        let days = table.showWeekend ? 7 : 5

        // Single-pass derivation (1x blocks + days x overlapGroups)
        let blocks = ScheduleEngine.blocks(table: table, week: 1, calendar: calendar)
        let blocksByDay = Dictionary(grouping: blocks, by: \.weekday)
        let dayGroups = Dictionary(uniqueKeysWithValues: (1...days).map { day in
            (day, ScheduleEngine.overlapGroups(blocksByDay[day] ?? []))
        })
        let hasEveningCourses = blocks.contains { $0.last > daytimePeriodCount }
        let canCollapseEvening = profile.counts[2] > 0 && !hasEveningCourses
        let visibleCount = hasEveningCourses ? profile.periods.count : max(1, daytimePeriodCount)
        let visiblePeriods = Array(profile.periods.prefix(visibleCount))
        let maxLanes = (1...days).flatMap { (dayGroups[$0] ?? []).map(\.count) }.max() ?? 1

        // Baseline per-read derivation
        let baselineDayGroups = Dictionary(uniqueKeysWithValues: (1...days).map { day in
            (day, ScheduleEngine.overlapGroups(ScheduleEngine.blocks(table: table, week: 1, calendar: calendar).filter { $0.weekday == day }))
        })
        let baselineHasEvening = ScheduleEngine.blocks(table: table, week: 1, calendar: calendar).contains { $0.last > daytimePeriodCount }
        let baselineCanCollapse = profile.counts[2] > 0 && !baselineHasEvening
        let baselineVisible = Array(profile.periods.prefix(baselineHasEvening ? profile.periods.count : max(1, daytimePeriodCount)))
        let baselineMaxLanes = (1...days).flatMap { day in
            ScheduleEngine.overlapGroups(ScheduleEngine.blocks(table: table, week: 1, calendar: calendar).filter { $0.weekday == day }).map(\.count)
        }.max() ?? 1

        #expect(dayGroups == baselineDayGroups)
        #expect(dayGroups[4] == [])
        #expect(hasEveningCourses == baselineHasEvening)
        #expect(hasEveningCourses == true)
        #expect(canCollapseEvening == baselineCanCollapse)
        #expect(visiblePeriods == baselineVisible)
        #expect(maxLanes == baselineMaxLanes)
        #expect(maxLanes == 3)
    }

    // Empty timetable defaults to 1 lane and collapsible evening.
    let emptyTable = Timetable(startDate: start, showWeekend: true, courses: [])
    let emptyBlocks = ScheduleEngine.blocks(table: emptyTable, week: 1, calendar: calendar)
    let emptyByDay = Dictionary(grouping: emptyBlocks, by: \.weekday)
    let emptyGroups = Dictionary(uniqueKeysWithValues: (1...7).map { ($0, ScheduleEngine.overlapGroups(emptyByDay[$0] ?? [])) })
    let emptyHasEvening = emptyBlocks.contains { $0.last > daytimePeriodCount }
    let emptyCanCollapse = profile.counts[2] > 0 && !emptyHasEvening
    let emptyMaxLanes = (1...7).flatMap { (emptyGroups[$0] ?? []).map(\.count) }.max() ?? 1
    #expect(emptyHasEvening == false)
    #expect(emptyCanCollapse == true)
    #expect(emptyMaxLanes == 1)
}

@Test func singlePassWeekGridDerivationOutperformsRepeatedBaseline() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let start = calendar.date(from: DateComponents(year: 2026, month: 9, day: 7))!
    let profile = TimeProfile.standard
    let daytimePeriodCount = profile.counts[0] + profile.counts[1]
    let days = 7
    let holidays = [
        calendar.date(byAdding: .day, value: 14, to: start)!,
        calendar.date(byAdding: .day, value: 21, to: start)!
    ]
    let courses: [Course] = (1...7).flatMap { day in
        [
            course("课程A-\(day)", day: day, periods: [1, 2], weeks: Array(1...16)),
            course("课程B-\(day)", day: day, periods: [2, 3], weeks: Array(1...16)),
            course("课程C-\(day)", day: day, periods: [5, 6], weeks: Array(1...16)),
            course("课程D-\(day)", day: day, periods: [9, 10], weeks: [1, 3, 5, 7])
        ]
    }
    let table = Timetable(startDate: start, showWeekend: true, holidays: holidays, courses: courses)
    let iterations = 40
    let clock = ContinuousClock()

    var baselineChecksum = 0
    var baselineVisibleChecks = 0
    let baselineDuration = clock.measure {
        for _ in 0..<iterations {
            // 7x blocks + 7x overlapGroups in minimumLaneWidth
            let maxLanes = (1...days).flatMap { day in
                ScheduleEngine.overlapGroups(ScheduleEngine.blocks(table: table, week: 1, calendar: calendar).filter { $0.weekday == day }).map(\.count)
            }.max() ?? 1
            // 6x blocks from visiblePeriods and canCollapseEvening reads in body
            var visibleCount = 0
            for _ in 0..<6 {
                let hasEvening = ScheduleEngine.blocks(table: table, week: 1, calendar: calendar).contains { $0.last > daytimePeriodCount }
                visibleCount = hasEvening ? profile.periods.count : max(1, daytimePeriodCount)
            }
            // 21x blocks (3 per day) + 7x overlapGroups across 7 dayColumn calls
            var groupCount = 0
            for day in 1...days {
                let dayBlocks = ScheduleEngine.blocks(table: table, week: 1, calendar: calendar).filter { $0.weekday == day }
                let groups = ScheduleEngine.overlapGroups(dayBlocks)
                if ScheduleEngine.blocks(table: table, week: 1, calendar: calendar).contains(where: { $0.last > daytimePeriodCount }) {
                    baselineVisibleChecks += 1
                }
                if ScheduleEngine.blocks(table: table, week: 1, calendar: calendar).contains(where: { $0.last > daytimePeriodCount }) {
                    baselineVisibleChecks += 1
                }
                groupCount += groups.count
            }
            baselineChecksum &+= maxLanes &+ visibleCount &+ groupCount
        }
    }

    var singlePassChecksum = 0
    let singlePassDuration = clock.measure {
        for _ in 0..<iterations {
            // 1x blocks + 1x Dictionary(grouping:) + 7x overlapGroups
            let blocks = ScheduleEngine.blocks(table: table, week: 1, calendar: calendar)
            let blocksByDay = Dictionary(grouping: blocks, by: \.weekday)
            let dayGroups = Dictionary(uniqueKeysWithValues: (1...days).map { day in
                (day, ScheduleEngine.overlapGroups(blocksByDay[day] ?? []))
            })
            let hasEvening = blocks.contains { $0.last > daytimePeriodCount }
            let visibleCount = hasEvening ? profile.periods.count : max(1, daytimePeriodCount)
            let maxLanes = (1...days).flatMap { (dayGroups[$0] ?? []).map(\.count) }.max() ?? 1
            var groupCount = 0
            for day in 1...days {
                groupCount += (dayGroups[day] ?? []).count
            }
            singlePassChecksum &+= maxLanes &+ visibleCount &+ groupCount
        }
    }

    #expect(baselineVisibleChecks == days * 2 * iterations)
    #expect(singlePassChecksum == baselineChecksum)
    #expect(singlePassDuration < baselineDuration)
}

@Test func widgetLessonsAndRemindersCacheWeeklyBlocksAndStopAtLimit() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let monday = ScheduleEngine.monday(of: calendar.date(from: DateComponents(year: 2026, month: 9, day: 1))!, calendar: calendar)
    let courses = (0..<20).map { index in
        let day = (index % 7) + 1
        let first = ((index % 5) * 2) + 1
        return Course(name: "课程\(index)", location: "教室\(100 + index)",
                      schedules: [CourseSchedule(weekday: day, periods: [first, first + 1], weekPattern: Array(1...60))])
    }
    let holidays = [calendar.date(byAdding: .day, value: 3, to: monday)!]
    let table = Timetable(startDate: monday, totalWeeks: 60, holidays: holidays, courses: courses)
    let data = AppData(timetables: [table], selectedID: table.id)

    // Starting on Wednesday of week 1 for 14 days spans weeks 1, 2, and 3 (3 unique weeks).
    let wednesday = calendar.date(byAdding: .day, value: 2, to: monday)!
    var widgetWeeks: [Int] = []
    let widgetLessons = WidgetSchedule.lessons(data: data, from: wednesday, days: 14, calendar: calendar) { t, w, c in
        widgetWeeks.append(w)
        return ScheduleEngine.blocks(table: t, week: w, calendar: c)
    }
    #expect(widgetWeeks == [1, 2, 3])
    #expect(widgetLessons == WidgetSchedule.lessons(data: data, from: wednesday, days: 14, calendar: calendar))

    // 20 courses/week reaches 60 reminders within the first 4 weeks and never scans weeks 5...60.
    var reminderWeeks: [Int] = []
    let reminders = LessonReminderPlanner.reminders(data: data, now: monday, leadMinutes: 10, limit: 100, calendar: calendar) { t, w, c in
        reminderWeeks.append(w)
        return ScheduleEngine.blocks(table: t, week: w, calendar: c)
    }
    #expect(reminders.count == 60)
    #expect(Set(reminders.map(\.id)).count == 60)
    #expect(reminderWeeks == [1, 2, 3, 4])

    // Smaller limit stops even earlier.
    var smallLimitWeeks: [Int] = []
    let five = LessonReminderPlanner.reminders(data: data, now: monday, leadMinutes: 10, limit: 5, calendar: calendar) { t, w, c in
        smallLimitWeeks.append(w)
        return ScheduleEngine.blocks(table: t, week: w, calendar: c)
    }
    #expect(five.count == 5)
    #expect(smallLimitWeeks == [1])
    #expect(five.map(\.id) == Array(reminders.prefix(5)).map(\.id))
}

@Test func scheduleAndRemindersHandleDenseSparseHolidaysLeadMinutesAndDST() {
    // 1. Dense timetable with same-start-time sorting, disjoint period runs, and non-midnight holiday.
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(secondsFromGMT: 0)!
    let monday = utc.date(from: DateComponents(year: 2026, month: 10, day: 19))!
    let tuesdayNoonHoliday = utc.date(byAdding: .hour, value: 36, to: monday)!
    let beta = Course(name: "物理", location: "B201", schedules: [CourseSchedule(weekday: 1, periods: [1, 2, 5], weekPattern: [1]), CourseSchedule(weekday: 2, periods: [1, 2], weekPattern: [1])])
    let alpha = Course(name: "代数", location: "", schedules: [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1])])
    let denseTable = Timetable(startDate: monday, totalWeeks: 2, holidays: [tuesdayNoonHoliday], courses: [beta, alpha])
    let denseData = AppData(timetables: [denseTable], selectedID: denseTable.id)

    let blocks = ScheduleEngine.blocks(table: denseTable, week: 1, calendar: utc)
    #expect(blocks.map { "\($0.weekday):\($0.first)-\($0.last):\($0.course.name)" } == [
        "1:1-2:代数",
        "1:1-2:物理",
        "1:5-5:物理",
    ])
    let denseLessons = WidgetSchedule.lessons(data: denseData, from: monday, days: 7, calendar: utc)
    #expect(denseLessons.map(\.course.name) == ["代数", "物理", "物理"])

    // Lead-minute edge cases: 0, 60, and out-of-range / zero-limit.
    let zeroLead = LessonReminderPlanner.reminders(data: denseData, now: monday, leadMinutes: 0, calendar: utc)
    #expect(zeroLead.count == 3)
    #expect(zeroLead[0].title == "代数开始上课")
    #expect(zeroLead[0].body == "08:00–09:40")
    #expect(zeroLead[1].title == "物理开始上课")
    #expect(zeroLead[1].body == "08:00–09:40 · B201")
    #expect(zeroLead[0].date == denseLessons[0].start)

    let hourLead = LessonReminderPlanner.reminders(data: denseData, now: monday, leadMinutes: 60, calendar: utc)
    #expect(hourLead.count == 3)
    #expect(hourLead[0].title == "代数快上课了")
    #expect(hourLead[0].date == denseLessons[0].start.addingTimeInterval(-3600))
    #expect(LessonReminderPlanner.reminders(data: denseData, now: monday, leadMinutes: -1, calendar: utc).isEmpty)
    #expect(LessonReminderPlanner.reminders(data: denseData, now: monday, leadMinutes: 61, calendar: utc).isEmpty)
    #expect(LessonReminderPlanner.reminders(data: denseData, now: monday, limit: 0, calendar: utc).isEmpty)

    // 2. Sparse semester with late-term holidays scans full horizon and returns all valid reminders.
    let sparseCourse = Course(name: "研讨课", location: "研101", schedules: [
        CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1, 58]),
        CourseSchedule(weekday: 5, periods: [3, 4], weekPattern: [58]),
    ])
    let week58Monday = ScheduleEngine.date(week: 58, weekday: 1, table: Timetable(startDate: monday, totalWeeks: 60), calendar: utc)
    let sparseTable = Timetable(startDate: monday, totalWeeks: 60, holidays: [week58Monday], courses: [sparseCourse])
    let sparseData = AppData(timetables: [sparseTable], selectedID: sparseTable.id)
    let sparseReminders = LessonReminderPlanner.reminders(data: sparseData, now: monday, calendar: utc)
    #expect(sparseReminders.count == 2)
    #expect(sparseReminders[0].body == "08:00–09:40 · 研101")
    #expect(sparseReminders[1].body == "10:00–11:40 · 研101")

    // 3. DST spring-forward week (America/Los_Angeles: Sun 2026-03-08) and fall-back week (Sun 2026-11-01).
    var la = Calendar(identifier: .gregorian)
    la.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    let springStart = la.date(from: DateComponents(year: 2026, month: 3, day: 2))!
    let springHoliday = la.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 12))!
    let dstCourse = Course(name: "跨夏令时", schedules: [
        CourseSchedule(weekday: 7, periods: [1, 2], weekPattern: [1, 2]),
        CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [2]),
    ])
    let dstTable = Timetable(startDate: springStart, totalWeeks: 4, holidays: [springHoliday], courses: [dstCourse])
    let dstData = AppData(timetables: [dstTable], selectedID: dstTable.id)
    let dstReminders = LessonReminderPlanner.reminders(data: dstData, now: springStart, leadMinutes: 10, calendar: la)
    #expect(dstReminders.count == 2)
    let postDstMonday = la.date(from: DateComponents(year: 2026, month: 3, day: 9, hour: 7, minute: 50))!
    #expect(dstReminders[0].date == postDstMonday)
    #expect(dstReminders[0].body == "08:00–09:40")

    let fallStart = la.date(from: DateComponents(year: 2026, month: 10, day: 26))!
    let fallCourse = Course(name: "跨冬令时", schedules: [
        CourseSchedule(weekday: 7, periods: [1, 2], weekPattern: [1]),
        CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [2]),
    ])
    let fallTable = Timetable(startDate: fallStart, totalWeeks: 2, courses: [fallCourse])
    let fallData = AppData(timetables: [fallTable], selectedID: fallTable.id)
    let fallReminders = LessonReminderPlanner.reminders(data: fallData, now: fallStart, leadMinutes: 10, calendar: la)
    #expect(fallReminders.count == 2)
    #expect(fallReminders[0].date == la.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 7, minute: 50))!)
    #expect(fallReminders[1].date == la.date(from: DateComponents(year: 2026, month: 11, day: 2, hour: 7, minute: 50))!)
    #expect(fallReminders.allSatisfy { $0.body == "08:00–09:40" })
}

@Test func wideLessonWindowCoversMatchesExactLessonFieldsAndTimeBounds() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let monday = calendar.date(from: DateComponents(year: 2026, month: 9, day: 7))!
    let start = calendar.date(bySettingHour: 8, minute: 0, second: 0, of: monday)!
    let end = calendar.date(bySettingHour: 9, minute: 40, second: 0, of: monday)!
    let visibleFrom = calendar.date(bySettingHour: 7, minute: 0, second: 0, of: monday)!
    let tableID = UUID()
    let lessonCourse = Course(name: "高等数学", location: "理教101", teacher: "张老师",
                              schedules: [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1])])
    let lesson = ScheduledLesson(course: lessonCourse, start: start, end: end)
    let window = WideLessonWindow(tableID: tableID, courseID: lessonCourse.id, name: lessonCourse.name,
                                  location: lessonCourse.location, visibleFrom: visibleFrom, start: start, end: end)

    #expect(window.covers(lesson, tableID: tableID, at: visibleFrom))
    #expect(window.covers(lesson, tableID: tableID, at: start))
    #expect(window.covers(lesson, tableID: tableID, at: end.addingTimeInterval(-1)))
    #expect(!window.covers(lesson, tableID: tableID, at: visibleFrom.addingTimeInterval(-1)))
    #expect(!window.covers(lesson, tableID: tableID, at: end))
    #expect(!window.covers(lesson, tableID: UUID(), at: start))

    var renamed = lessonCourse
    renamed.name = "线性代数"
    #expect(!window.covers(ScheduledLesson(course: renamed, start: start, end: end), tableID: tableID, at: start))

    var relocated = lessonCourse
    relocated.location = "理教202"
    #expect(!window.covers(ScheduledLesson(course: relocated, start: start, end: end), tableID: tableID, at: start))

    let differentCourse = Course(name: lessonCourse.name, location: lessonCourse.location,
                                 schedules: lessonCourse.schedules)
    #expect(!window.covers(ScheduledLesson(course: differentCourse, start: start, end: end), tableID: tableID, at: start))
    #expect(!window.covers(ScheduledLesson(course: lessonCourse, start: start.addingTimeInterval(60), end: end), tableID: tableID, at: start))
    #expect(!window.covers(ScheduledLesson(course: lessonCourse, start: start, end: end.addingTimeInterval(60)), tableID: tableID, at: start))
}

@Test func singleLessonTimelineEvaluatesFiveMinuteProgressTicksInMemory() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let monday = calendar.date(from: DateComponents(year: 2026, month: 9, day: 7))!
    let now = calendar.date(bySettingHour: 7, minute: 30, second: 0, of: monday)!
    let horizon = calendar.date(byAdding: .day, value: 1, to: now)!
    let lessonCourse = Course(name: "大学物理", location: "三教301",
                              schedules: [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1])])
    let table = Timetable(startDate: monday, courses: [lessonCourse])
    let data = AppData(timetables: [table], selectedID: table.id)
    let windows = WideLessonPlanner.windows(data: data, at: now, calendar: calendar)
    #expect(windows.count == 1)

    var dates = WidgetSchedule.displayTimelineDates(data: data, from: now, until: horizon, calendar: calendar)
    dates += windows.flatMap { [$0.visibleFrom, $0.end] }.filter { $0 > now && $0 < horizon }
    dates = Array(Set(dates)).sorted()
    #expect(dates.count >= 20)

    var coveredCount = 0
    for date in dates {
        let schedule = WidgetSchedule.daySchedule(data: data, at: date, calendar: calendar)
        if schedule.lessons.count == 1, windows.contains(where: { $0.covers(schedule.lessons[0], tableID: data.selectedID, at: date) }) {
            coveredCount += 1
        }
    }
    #expect(coveredCount >= 20)
}

@Test func pdfTimetableAcceptsLargeMultiPageGridExceedingAIPromptLimit() throws {
    var columns = Array(repeating: "", count: 7)
    for day in 0..<7 {
        var entries: [String] = []
        for idx in 1...55 {
            let courseName = "多页结构化测试课程\(day + 1)_\(idx)"
            entries.append("\(courseName)(1-2节)1-16周/场地:致明楼_第\(idx)阶梯教室/教师:张老师/教学班:\(courseName)-00\(idx)")
        }
        columns[day] = entries.joined(separator: "\n")
    }
    let document = PDFGridDocument(columns: columns, otherCourses: "")
    #expect(document.source.count > 18_000)
    #expect(document.source.count <= PDFTimetableImporter.maxSourceCharacters)

    let table = try PDFTimetableImporter.parse(document, template: Timetable(), profile: .standard)
    #expect(table.courses.count == 7 * 55)
}

@Test func pdfTimetableRejectsOversizedGridDocumentsBeforeParsing() {
    let validColumn = "高等数学(1-2节)1-16周/场地:致明楼_501/教师:张老师/教学班:高等数学-0001"
    var oversizedColumns = Array(repeating: "", count: 7)
    oversizedColumns[0] = validColumn + String(repeating: "课", count: PDFTimetableImporter.maxSourceCharacters)
    let bigColumnDoc = PDFGridDocument(columns: oversizedColumns, otherCourses: "")
    #expect(throws: AppFailure.self) {
        _ = try PDFTimetableImporter.parse(bigColumnDoc, template: Timetable(), profile: .standard)
    }

    var normalColumns = Array(repeating: "", count: 7)
    normalColumns[0] = validColumn
    let bigOtherDoc = PDFGridDocument(columns: normalColumns, otherCourses: String(repeating: "a", count: PDFTimetableImporter.maxSourceCharacters))
    #expect(throws: AppFailure.self) {
        _ = try PDFTimetableImporter.parse(bigOtherDoc, template: Timetable(), profile: .standard)
    }

    // Combined source length (including headers) exceeding maxSourceCharacters is also rejected.
    let headerOverhead = PDFGridDocument(columns: Array(repeating: "", count: 7), otherCourses: "").source.count
    let exactRawPadding = PDFTimetableImporter.maxSourceCharacters - validColumn.count - (headerOverhead / 2)
    let combinedDoc = PDFGridDocument(columns: normalColumns, otherCourses: String(repeating: "x", count: exactRawPadding))
    #expect(combinedDoc.source.count > PDFTimetableImporter.maxSourceCharacters)
    #expect(throws: AppFailure.self) {
        _ = try PDFTimetableImporter.parse(combinedDoc, template: Timetable(), profile: .standard)
    }
}

@Test func pdfTimetableHandlesMalformedOtherCoursesWithManySpacesInLinearTime() {
    var columns = Array(repeating: "", count: 7)
    columns[0] = "高等数学(1-2节)1-16周/场地:致明楼_501/教师:张老师/教学班:高等数学-0001"
    let malformedOther = "课程名" + String(repeating: " ", count: 15_000) + "尾"
    let document = PDFGridDocument(columns: columns, otherCourses: malformedOther)
    #expect(document.source.count <= PDFTimetableImporter.maxSourceCharacters)

    let elapsed = ContinuousClock().measure {
        #expect(throws: AppFailure.self) {
            _ = try PDFTimetableImporter.parse(document, template: Timetable(), profile: .standard)
        }
    }
    #expect(elapsed < .seconds(1))
}

@Test func draftConflictCountDependsOnlyOnSchedulesAndTimetableCourses() {
    let existingA = course("高等数学", day: 1, periods: [1, 2], weeks: [1, 2, 3, 4])
    let existingB = course("大学物理", day: 1, periods: [2, 3], weeks: [2, 3])
    let unscheduled = Course(name: "军事理论", schedules: [], unscheduledWeeks: [1, 2, 3])
    var tableCourses = [existingA, existingB, unscheduled]

    func computeConflictCount(courses: [Course], draft: Course) -> Int {
        ScheduleEngine.conflictCount(courses: courses.filter { $0.id != draft.id } + [draft])
    }

    // Opening an existing unscheduled course (schedules == []) must still count conflicts among other courses.
    var draft = unscheduled
    let initialUnscheduledConflicts = computeConflictCount(courses: tableCourses, draft: draft)
    #expect(initialUnscheduledConflicts == 1)

    // Non-schedule metadata edits must not change conflict count.
    draft.name = "军事理论（更新）"
    draft.location = "操场"
    draft.teacher = "王老师"
    draft.color = 0xFF298F84
    draft.unscheduledWeeks = [1, 2, 3, 4]
    #expect(computeConflictCount(courses: tableCourses, draft: draft) == initialUnscheduledConflicts)

    // Adding a conflicting schedule updates the conflict count.
    draft.unscheduledWeeks = nil
    draft.schedules = [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1, 2])]
    let afterScheduleAdd = computeConflictCount(courses: tableCourses, draft: draft)
    #expect(afterScheduleAdd == 3)

    // Editing non-schedule fields on a scheduled course preserves the conflict count.
    draft.name = "线性代数"
    draft.location = "二教201"
    draft.teacher = "李老师"
    draft.color = 0xFFD36D71
    #expect(computeConflictCount(courses: tableCourses, draft: draft) == afterScheduleAdd)

    // Switching week pattern to odd-only or non-overlapping weeks updates conflicts accurately.
    draft.schedules[0].weekPattern = [5, 7, 9]
    #expect(computeConflictCount(courses: tableCourses, draft: draft) == 1)

    // External timetable course mutations also update the conflict count.
    tableCourses.append(course("新增冲突课", day: 1, periods: [1], weeks: [5]))
    #expect(computeConflictCount(courses: tableCourses, draft: draft) == 2)
}

@Test func cachedConflictCountOutperformsUncachedPerKeystrokeReadsOnLargeTimetable() {
    let courses: [Course] = (0..<500).map { i in
        let uniqueMain = CourseSchedule(weekday: (i % 5) + 1, periods: [((i / 5) % 10) + 1], weekPattern: [(i / 50) + 1])
        let secondary: CourseSchedule
        if i < 20 {
            secondary = CourseSchedule(weekday: 6, periods: [1, 2], weekPattern: Array(1...20))
        } else {
            secondary = CourseSchedule(weekday: 7, periods: [(i % 20) + 1], weekPattern: [(i / 20) + 1])
        }
        return Course(name: "课程\(i)", schedules: [uniqueMain, secondary])
    }
    var draft = courses[0]
    let keystrokes = 10
    let clock = ContinuousClock()

    var uncachedTotal = 0
    let uncachedDuration = clock.measure {
        for step in 0..<keystrokes {
            draft.name = "课程0-\(step)"
            // CourseEditor.body previously read conflictCount twice when conflicts > 0.
            let firstRead = ScheduleEngine.conflictCount(courses: courses.filter { $0.id != draft.id } + [draft])
            if firstRead > 0 {
                let secondRead = ScheduleEngine.conflictCount(courses: courses.filter { $0.id != draft.id } + [draft])
                uncachedTotal &+= secondRead
            }
        }
    }

    var cachedTotal = 0
    let cachedDuration = clock.measure {
        let cachedConflictCount = ScheduleEngine.conflictCount(courses: courses.filter { $0.id != draft.id } + [draft])
        for step in 0..<keystrokes {
            draft.name = "课程0-\(step)"
            if cachedConflictCount > 0 {
                cachedTotal &+= cachedConflictCount
            }
        }
    }

    #expect(uncachedTotal == 190 * keystrokes)
    #expect(cachedTotal == uncachedTotal)
    #expect(cachedDuration < uncachedDuration)
}

@Test func timetableValidationRejectsMoreThanMaxHolidays() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let start = calendar.date(from: DateComponents(year: 2026, month: 9, day: 1))!
    let maxHolidays = (0..<Timetable.maxHolidays).map { offset in
        calendar.date(byAdding: .day, value: offset, to: start)!
    }
    let validTable = Timetable(startDate: start, totalWeeks: 60, holidays: maxHolidays, courses: [course()])
    try validTable.validate(profile: .standard)

    var oversized = validTable
    oversized.holidays.append(calendar.date(byAdding: .day, value: Timetable.maxHolidays, to: start)!)
    #expect(throws: AppFailure.self) {
        try oversized.validate(profile: .standard)
    }
    let appData = AppData(timetables: [oversized], selectedID: oversized.id)
    #expect(throws: AppFailure.self) {
        try appData.validate()
    }
}

@Test func transferDecodeRejectsOversizedHolidaysBeforeParsing() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let repeatedDates = Array(repeating: "\"2026-10-01T00:00:00Z\"", count: Timetable.maxHolidays + 1).joined(separator: ",")
    let repeatedJSON = #"{"name":"重复假期","settings":{"startDate":"2026-09-01T00:00:00Z","totalWeeks":20,"holidays":["# + repeatedDates + #"]},"courses":[]}"#
    #expect(throws: AppFailure.self) {
        _ = try TimetableTransfer.decode(Data(repeatedJSON.utf8), calendar: calendar)
    }

    // Oversized array with invalid date strings must fail on the count limit before parsing dates.
    let invalidStrings = Array(repeating: "\"not-a-date\"", count: Timetable.maxHolidays + 1).joined(separator: ",")
    let invalidJSON = #"{"name":"超限非法假期","settings":{"startDate":"2026-09-01T00:00:00Z","totalWeeks":20,"holidays":["# + invalidStrings + #"]},"courses":[]}"#
    do {
        _ = try TimetableTransfer.decode(Data(invalidJSON.utf8), calendar: calendar)
        Issue.record("Expected TimetableTransfer.decode to throw AppFailure for > 420 holidays")
    } catch let error as AppFailure {
        #expect(error.message.contains("\(Timetable.maxHolidays)"))
    }

    // Invalid holiday string within the limit still fails with date format error.
    let badDateJSON = #"{"name":"非法假期","settings":{"startDate":"2026-09-01T00:00:00Z","totalWeeks":20,"holidays":["2026-10-01T00:00:00Z","invalid-date"]},"courses":[]}"#
    #expect(throws: AppFailure.self) {
        _ = try TimetableTransfer.decode(Data(badDateJSON.utf8), calendar: calendar)
    }
}

@Test func transferDecodeDeduplicatesHolidaysAndPreservesSuppression() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let json = """
    {
      "name": "去重课表",
      "settings": {
        "startDate": "2026-09-07T00:00:00Z",
        "totalWeeks": 20,
        "holidays": [
          "2026-09-07T08:00:00Z",
          "2026-09-07T18:30:00.000Z",
          "2026-09-07",
          "2026-09-15T12:00:00.000",
          "2026-09-15T23:59:59Z"
        ]
      },
      "courses": [
        {
          "name": "数学",
          "schedules": [
            {"weekday": 1, "periods": [1, 2], "weekPattern": [1, 2]},
            {"weekday": 2, "periods": [1, 2], "weekPattern": [1, 2]}
          ]
        }
      ]
    }
    """
    let preview = try TimetableTransfer.decode(Data(json.utf8), calendar: calendar)
    #expect(preview.table.holidays.count == 2)
    let firstDay = calendar.date(from: DateComponents(year: 2026, month: 9, day: 7))!
    let secondDay = calendar.date(from: DateComponents(year: 2026, month: 9, day: 15))!
    #expect(calendar.isDate(preview.table.holidays[0], inSameDayAs: firstDay))
    #expect(calendar.isDate(preview.table.holidays[1], inSameDayAs: secondDay))

    // Week 1 Monday (2026-09-07) is suppressed; Week 1 Tuesday (2026-09-08) remains.
    let week1Blocks = ScheduleEngine.blocks(table: preview.table, week: 1, calendar: calendar)
    #expect(week1Blocks.count == 1)
    #expect(week1Blocks[0].weekday == 2)

    // Week 2 Tuesday (2026-09-15) is suppressed; Week 2 Monday (2026-09-14) remains.
    let week2Blocks = ScheduleEngine.blocks(table: preview.table, week: 2, calendar: calendar)
    #expect(week2Blocks.count == 1)
    #expect(week2Blocks[0].weekday == 1)

    // Multi-week widget & reminder planners match holiday suppression with precomputed holidayDays.
    let data = AppData(timetables: [preview.table], selectedID: preview.table.id)
    let lessons = WidgetSchedule.lessons(data: data, from: firstDay, days: 14, calendar: calendar)
    #expect(lessons.count == 2)
    let reminders = LessonReminderPlanner.reminders(data: data, now: firstDay, calendar: calendar)
    #expect(reminders.count == 2)

    // Boundary check: exactly 420 repeated holidays decode and deduplicate to 1 day.
    let exactMax = Array(repeating: "\"2026-09-07T00:00:00Z\"", count: Timetable.maxHolidays).joined(separator: ",")
    let exactMaxJSON = #"{"name":"边界假期","settings":{"startDate":"2026-09-07T00:00:00Z","totalWeeks":60,"holidays":["# + exactMax + #"]},"courses":[]}"#
    let exactPreview = try TimetableTransfer.decode(Data(exactMaxJSON.utf8), calendar: calendar)
    #expect(exactPreview.table.holidays.count == 1)
}

@Test func widgetDaySchedulesMatchesSingleDateCallsAcrossTimelineAndEdgeCases() {
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = TimeZone(secondsFromGMT: 0)!
    let monday = utc.date(from: DateComponents(year: 2026, month: 9, day: 7))!
    let tuesday = utc.date(byAdding: .day, value: 1, to: monday)!
    let courses = [
        Course(name: "高等数学", location: "理教101", schedules: [
            CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1]),
            CourseSchedule(weekday: 2, periods: [1, 2], weekPattern: [1]),
        ]),
        Course(name: "大学物理", location: "三教301", schedules: [
            CourseSchedule(weekday: 1, periods: [3, 4], weekPattern: [1]),
        ]),
        Course(name: "程序设计", location: "机房202", schedules: [
            CourseSchedule(weekday: 1, periods: [5, 6], weekPattern: [1]),
            CourseSchedule(weekday: 2, periods: [5, 6], weekPattern: [1]),
        ]),
        Course(name: "线性代数", location: "二教105", schedules: [
            CourseSchedule(weekday: 1, periods: [7, 8], weekPattern: [1]),
        ]),
        Course(name: "晚间研讨", location: "研101", schedules: [
            CourseSchedule(weekday: 1, periods: [9, 10], weekPattern: [1]),
        ]),
    ]
    let table = Timetable(startDate: monday, totalWeeks: 16, courses: courses)
    let data = AppData(timetables: [table], selectedID: table.id)

    let now = utc.date(bySettingHour: 7, minute: 30, second: 0, of: monday)!
    let horizon = utc.date(byAdding: .day, value: 1, to: now)!
    var dates = WidgetSchedule.displayTimelineDates(data: data, from: now, until: horizon, calendar: utc)
    // Explicitly include timestamps right before cutoff, at cutoff (isTomorrow == true), and at midnight (isTomorrow == false).
    let lastEnd = data.timeProfile.periods.last?.end ?? 1439
    let cutoff = utc.date(bySettingHour: lastEnd / 60, minute: lastEnd % 60, second: 0, of: monday)!
    dates.append(contentsOf: [cutoff.addingTimeInterval(-1), cutoff, cutoff.addingTimeInterval(60), tuesday])
    dates = Array(Set(dates)).sorted()

    let batched = WidgetSchedule.daySchedules(data: data, for: dates, calendar: utc)
    let expected = dates.map { WidgetSchedule.daySchedule(data: data, at: $0, calendar: utc) }
    #expect(batched == expected)

    // Verify midnight rollover flips isTomorrow while displayDay stays Tuesday.
    let cutoffIndex = dates.firstIndex(of: cutoff)!
    let midnightIndex = dates.firstIndex(of: tuesday)!
    #expect(batched[cutoffIndex].day == tuesday)
    #expect(batched[cutoffIndex].isTomorrow)
    #expect(batched[midnightIndex].day == tuesday)
    #expect(!batched[midnightIndex].isTomorrow)

    // Empty dates and empty timetable.
    #expect(WidgetSchedule.daySchedules(data: data, for: [], calendar: utc).isEmpty)
    let emptyTable = Timetable(startDate: monday, totalWeeks: 16, courses: [])
    let emptyData = AppData(timetables: [emptyTable], selectedID: emptyTable.id)
    #expect(WidgetSchedule.daySchedules(data: emptyData, for: [now, cutoff, tuesday], calendar: utc) ==
            [now, cutoff, tuesday].map { WidgetSchedule.daySchedule(data: emptyData, at: $0, calendar: utc) })

    // Holiday parity.
    let holidayTable = Timetable(startDate: monday, totalWeeks: 16, holidays: [tuesday], courses: courses)
    let holidayData = AppData(timetables: [holidayTable], selectedID: holidayTable.id)
    #expect(WidgetSchedule.daySchedules(data: holidayData, for: dates, calendar: utc) ==
            dates.map { WidgetSchedule.daySchedule(data: holidayData, at: $0, calendar: utc) })

    // DST spring-forward (2026-03-08) and fall-back (2026-11-01) in America/Los_Angeles.
    var la = Calendar(identifier: .gregorian)
    la.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    let springMonday = la.date(from: DateComponents(year: 2026, month: 3, day: 2))!
    let dstCourses = [
        Course(name: "跨夏令时", schedules: [
            CourseSchedule(weekday: 7, periods: [1, 2, 5, 6], weekPattern: [1]),
            CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [2]),
        ])
    ]
    let springTable = Timetable(startDate: springMonday, totalWeeks: 4, courses: dstCourses)
    let springData = AppData(timetables: [springTable], selectedID: springTable.id)
    let springNow = la.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 0, minute: 30))!
    let springHorizon = la.date(byAdding: .day, value: 1, to: springNow)!
    let springDates = WidgetSchedule.displayTimelineDates(data: springData, from: springNow, until: springHorizon, calendar: la)
    #expect(WidgetSchedule.daySchedules(data: springData, for: springDates, calendar: la) ==
            springDates.map { WidgetSchedule.daySchedule(data: springData, at: $0, calendar: la) })

    let fallMonday = la.date(from: DateComponents(year: 2026, month: 10, day: 26))!
    let fallTable = Timetable(startDate: fallMonday, totalWeeks: 4, courses: dstCourses)
    let fallData = AppData(timetables: [fallTable], selectedID: fallTable.id)
    let fallNow = la.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 0, minute: 30))!
    let fallHorizon = la.date(byAdding: .day, value: 1, to: fallNow)!
    let fallDates = WidgetSchedule.displayTimelineDates(data: fallData, from: fallNow, until: fallHorizon, calendar: la)
    #expect(WidgetSchedule.daySchedules(data: fallData, for: fallDates, calendar: la) ==
            fallDates.map { WidgetSchedule.daySchedule(data: fallData, at: $0, calendar: la) })
}

@Test func widgetDaySchedulesLimitsScheduleEngineBlocksCallsToAtMostTwoPerTimeline() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let monday = calendar.date(from: DateComponents(year: 2026, month: 9, day: 7))!
    let courses = [
        Course(name: "高等数学", location: "理教101", schedules: [
            CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: Array(1...16)),
            CourseSchedule(weekday: 2, periods: [1, 2], weekPattern: Array(1...16)),
        ]),
        Course(name: "大学物理", location: "三教301", schedules: [
            CourseSchedule(weekday: 1, periods: [3, 4], weekPattern: Array(1...16)),
        ]),
        Course(name: "程序设计", location: "机房202", schedules: [
            CourseSchedule(weekday: 1, periods: [5, 6], weekPattern: Array(1...16)),
        ]),
        Course(name: "线性代数", location: "二教105", schedules: [
            CourseSchedule(weekday: 1, periods: [7, 8], weekPattern: Array(1...16)),
        ]),
        Course(name: "晚间研讨", location: "研101", schedules: [
            CourseSchedule(weekday: 1, periods: [9, 10], weekPattern: Array(1...16)),
        ]),
    ]
    let table = Timetable(startDate: monday, totalWeeks: 16, courses: courses)
    let data = AppData(timetables: [table], selectedID: table.id)

    let now = calendar.date(bySettingHour: 7, minute: 30, second: 0, of: monday)!
    let horizon = calendar.date(byAdding: .day, value: 1, to: now)!
    let dates = WidgetSchedule.displayTimelineDates(data: data, from: now, until: horizon, calendar: calendar)
    #expect(dates.count >= 80)

    var blockCalls = 0
    let batched = WidgetSchedule.daySchedules(data: data, for: dates, calendar: calendar) { t, w, c in
        blockCalls += 1
        return ScheduleEngine.blocks(table: t, week: w, calendar: c)
    }
    #expect(blockCalls <= 2)
    #expect(batched == dates.map { WidgetSchedule.daySchedule(data: data, at: $0, calendar: calendar) })
}

@Test func widgetDaySchedulesBenchmarksFasterThanRepeatedDayScheduleCalls() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let monday = calendar.date(from: DateComponents(year: 2026, month: 9, day: 7))!
    let courses = [
        Course(name: "高等数学", location: "理教101", schedules: [
            CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: Array(1...16)),
            CourseSchedule(weekday: 2, periods: [1, 2], weekPattern: Array(1...16)),
            CourseSchedule(weekday: 3, periods: [1, 2], weekPattern: Array(1...16)),
        ]),
        Course(name: "大学物理", location: "三教301", schedules: [
            CourseSchedule(weekday: 1, periods: [3, 4], weekPattern: Array(1...16)),
            CourseSchedule(weekday: 4, periods: [3, 4], weekPattern: Array(1...16)),
        ]),
        Course(name: "程序设计", location: "机房202", schedules: [
            CourseSchedule(weekday: 1, periods: [5, 6], weekPattern: Array(1...16)),
            CourseSchedule(weekday: 5, periods: [5, 6], weekPattern: Array(1...16)),
        ]),
        Course(name: "线性代数", location: "二教105", schedules: [
            CourseSchedule(weekday: 1, periods: [7, 8], weekPattern: Array(1...16)),
        ]),
        Course(name: "晚间研讨", location: "研101", schedules: [
            CourseSchedule(weekday: 1, periods: [9, 10], weekPattern: Array(1...16)),
        ]),
    ]
    let table = Timetable(startDate: monday, totalWeeks: 16, courses: courses)
    let data = AppData(timetables: [table], selectedID: table.id)

    let now = calendar.date(bySettingHour: 7, minute: 30, second: 0, of: monday)!
    let horizon = calendar.date(byAdding: .day, value: 1, to: now)!
    let dates = WidgetSchedule.displayTimelineDates(data: data, from: now, until: horizon, calendar: calendar)
    #expect(dates.count >= 80)

    let iterations = 25
    let clock = ContinuousClock()

    var repeatedLessonCount = 0
    let repeatedDuration = clock.measure {
        for _ in 0..<iterations {
            for date in dates {
                repeatedLessonCount &+= WidgetSchedule.daySchedule(data: data, at: date, calendar: calendar).lessons.count
            }
        }
    }

    var batchedLessonCount = 0
    let batchedDuration = clock.measure {
        for _ in 0..<iterations {
            for schedule in WidgetSchedule.daySchedules(data: data, for: dates, calendar: calendar) {
                batchedLessonCount &+= schedule.lessons.count
            }
        }
    }

    #expect(batchedLessonCount == repeatedLessonCount)
    #expect(batchedDuration < repeatedDuration)
}

