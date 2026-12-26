import Foundation
import Testing
@testable import YIClassCore

private func makeTimetable(
    name: String,
    startDate: Date,
    courseCount: Int,
    schedulesPerCourse: Int = 1,
    totalWeeks: Int = 20
) -> Timetable {
    var courses: [Course] = []
    courses.reserveCapacity(courseCount)
    for courseIndex in 0..<courseCount {
        var schedules: [CourseSchedule] = []
        schedules.reserveCapacity(schedulesPerCourse)
        for scheduleIndex in 0..<schedulesPerCourse {
            let slot = courseIndex * schedulesPerCourse + scheduleIndex
            let weekday = (slot % 5) + 1
            let firstPeriod = ((slot / 5) % 4) * 2 + 1
            let periods = [firstPeriod, firstPeriod + 1]
            let weekPattern = Array(1...totalWeeks)
            schedules.append(CourseSchedule(weekday: weekday, periods: periods, weekPattern: weekPattern))
        }
        courses.append(
            Course(
                name: "\(name)-课程\(courseIndex + 1)",
                location: "教学楼 A\(100 + (courseIndex % 40))",
                teacher: "教师\(courseIndex + 1)",
                schedules: schedules
            )
        )
    }
    return Timetable(
        name: name,
        startDate: startDate,
        totalWeeks: totalWeeks,
        showWeekend: true,
        courses: courses
    )
}

@Test func widgetSnapshotProjectionRetainsOnlySelectedTimetableAndValidates() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let start = DateFormatting.date(year: 2026, month: 9, day: 7, calendar: calendar)!

    let archived1 = makeTimetable(name: "2024 秋季", startDate: start, courseCount: 12)
    let active = makeTimetable(name: "2026 秋季", startDate: start, courseCount: 8)
    let archived2 = makeTimetable(name: "2025 春季", startDate: start, courseCount: 15)
    let todo = TodoItem(
        title: "提交实验报告",
        deadline: start.addingTimeInterval(7200),
        importance: .high,
        createdAt: start
    )

    var full = AppData(
        timeProfile: .standard,
        timetables: [archived1, active, archived2],
        selectedID: active.id,
        todos: [todo]
    )
    full.todoSyncIssue = "待办同步提示"

    let projected = full.widgetSnapshotData()
    #expect(projected.schemaVersion == 1)
    #expect(projected.timeProfile == full.timeProfile)
    #expect(projected.selectedID == active.id)
    #expect(projected.timetables == [active])
    #expect(projected.todos == [todo])
    #expect(projected.todoSyncIssue == "待办同步提示")
    #expect(projected.widgetSnapshotData() == projected)
    try projected.validate(enforceMetadataBounds: false, enforceScheduleLimit: false)

    // Missing selectedID produces an empty timetables list that still fails validation.
    let invalid = AppData(timeProfile: .standard, timetables: [archived1], selectedID: UUID())
    let invalidProjected = invalid.widgetSnapshotData()
    #expect(invalidProjected.timetables.isEmpty)
    #expect(throws: AppFailure.self) {
        try invalidProjected.validate(enforceMetadataBounds: false, enforceScheduleLimit: false)
    }
}

@Test func widgetSnapshotSchedulingParityMatchesFullAppData() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let start = DateFormatting.date(year: 2026, month: 9, day: 7, calendar: calendar)!

    let active = makeTimetable(name: "当前学期", startDate: start, courseCount: 10, schedulesPerCourse: 2)
    let archived = (1...5).map { idx in
        makeTimetable(name: "归档学期\(idx)", startDate: start, courseCount: 20, schedulesPerCourse: 3)
    }
    let full = AppData(
        timeProfile: .standard,
        timetables: [archived[0], active] + archived.dropFirst(),
        selectedID: active.id
    )
    let projected = full.widgetSnapshotData()

    let now = calendar.date(bySettingHour: 8, minute: 30, second: 0, of: start)!
    let horizon = calendar.date(byAdding: .day, value: 1, to: now)!
    let sampleDates = (0..<24).map { now.addingTimeInterval(Double($0) * 3600) }

    #expect(
        WidgetSchedule.displayTimelineDates(data: projected, from: now, until: horizon, calendar: calendar)
            == WidgetSchedule.displayTimelineDates(data: full, from: now, until: horizon, calendar: calendar)
    )
    #expect(
        WidgetSchedule.daySchedules(data: projected, for: sampleDates, calendar: calendar)
            == WidgetSchedule.daySchedules(data: full, for: sampleDates, calendar: calendar)
    )
    for sample in sampleDates {
        #expect(
            WidgetSchedule.daySchedule(data: projected, at: sample, calendar: calendar)
                == WidgetSchedule.daySchedule(data: full, at: sample, calendar: calendar)
        )
        #expect(
            WideLessonPlanner.windows(data: projected, at: sample, leadMinutes: 10, calendar: calendar)
                == WideLessonPlanner.windows(data: full, at: sample, leadMinutes: 10, calendar: calendar)
        )
        #expect(
            WideLessonPlanner.remaining(data: projected, at: sample, calendar: calendar)
                == WideLessonPlanner.remaining(data: full, at: sample, calendar: calendar)
        )
    }
}

@Test func widgetSnapshotEqualityIgnoresUnselectedTimetableMutationsAndDetectsActiveChanges() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let start = DateFormatting.date(year: 2026, month: 9, day: 7, calendar: calendar)!

    let active = makeTimetable(name: "当前课表", startDate: start, courseCount: 4)
    let archived = makeTimetable(name: "历史课表", startDate: start, courseCount: 6)
    let base = AppData(timeProfile: .standard, timetables: [active, archived], selectedID: active.id)
    let baseProjected = base.widgetSnapshotData()

    // Mutating an unselected timetable does not change the projected snapshot.
    var mutatedUnselected = base
    mutatedUnselected.timetables[1].name = "已重命名的历史课表"
    mutatedUnselected.timetables[1].courses.removeLast()
    #expect(mutatedUnselected.widgetSnapshotData() == baseProjected)

    // Deleting an unselected timetable does not change the projected snapshot.
    var deletedUnselected = base
    deletedUnselected.timetables.remove(at: 1)
    #expect(deletedUnselected.widgetSnapshotData() == baseProjected)

    // Switching selectedID changes the projected snapshot.
    var switched = base
    switched.selectedID = archived.id
    #expect(switched.widgetSnapshotData() != baseProjected)
    #expect(switched.widgetSnapshotData().timetables == [archived])

    // Editing the active timetable changes the projected snapshot.
    var editedActive = base
    editedActive.timetables[0].courses[0].location = "实验楼 C305"
    #expect(editedActive.widgetSnapshotData() != baseProjected)

    // Updating timeProfile changes the projected snapshot.
    var updatedProfile = base.timeProfile
    try updatedProfile.moveStart(0, to: 500)
    let profileChanged = try base.replacingTimeProfile(updatedProfile)
    #expect(profileChanged.widgetSnapshotData() != baseProjected)
}

@Test func widgetSnapshotTenTimetablePayloadAndDecodeValidateBenchmark() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let start = DateFormatting.date(year: 2026, month: 9, day: 7, calendar: calendar)!

    let selected = makeTimetable(name: "当前学期", startDate: start, courseCount: 15, schedulesPerCourse: 4)
    let archived = (1...9).map { idx in
        makeTimetable(name: "历史学期\(idx)", startDate: start, courseCount: 40, schedulesPerCourse: 6)
    }

    let singleData = AppData(timeProfile: .standard, timetables: [selected], selectedID: selected.id)
    let tenTableData = AppData(timeProfile: .standard, timetables: [selected] + archived, selectedID: selected.id)
    let projectedData = tenTableData.widgetSnapshotData()

    let encoder = JSONCoding.compactEncoder()
    let singleBytes = try encoder.encode(singleData)
    let fullBytes = try encoder.encode(tenTableData)
    let projectedBytes = try encoder.encode(projectedData)

    // Projected payload size must be independent of archived timetable count.
    #expect(projectedBytes.count == singleBytes.count)
    #expect(projectedBytes.count < fullBytes.count / 5)

    let iterations = 20
    let clock = ContinuousClock()

    let fullElapsed = try clock.measure {
        for _ in 0..<iterations {
            let decoded = try JSONCoding.decode(AppData.self, from: fullBytes)
            try decoded.validate(enforceMetadataBounds: false, enforceScheduleLimit: false)
        }
    }

    let projectedElapsed = try clock.measure {
        for _ in 0..<iterations {
            let decoded = try JSONCoding.decode(AppData.self, from: projectedBytes)
            try decoded.validate(enforceMetadataBounds: false, enforceScheduleLimit: false)
        }
    }

    let fullMs = Double(fullElapsed.components.seconds) * 1000.0
        + Double(fullElapsed.components.attoseconds) / 1e15
    let projectedMs = Double(projectedElapsed.components.seconds) * 1000.0
        + Double(projectedElapsed.components.attoseconds) / 1e15

    print(
        String(
            format: "BENCHMARK(10 timetables, %d iters): full=%d bytes (%.2f ms) vs projected=%d bytes (%.2f ms), sizeReduction=%.1fx, speedup=%.1fx",
            iterations,
            fullBytes.count,
            fullMs,
            projectedBytes.count,
            projectedMs,
            Double(fullBytes.count) / Double(max(1, projectedBytes.count)),
            fullMs / max(0.001, projectedMs)
        )
    )

    #expect(projectedElapsed < fullElapsed)
}
