import Foundation
import Testing
@testable import YIClassCore

@MainActor
private final class CompletionFlag {
    var isFinished = false
}

private func makeSyntheticTimetable(
    holidayCount: Int = Timetable.maxHolidays,
    courseCount: Int = 500,
    schedulesPerCourse: Int = 10,
    calendar: Calendar
) -> Timetable {
    let startDate = DateFormatting.date(year: 2026, month: 9, day: 1, calendar: calendar)!
    let holidays = (0..<holidayCount).map { offset in
        calendar.date(byAdding: .day, value: offset, to: startDate)!
    }
    let courses = (0..<courseCount).map { index in
        let schedules = (0..<schedulesPerCourse).map { slot in
            CourseSchedule(
                weekday: (slot % 7) + 1,
                periods: [(slot % 10) + 1],
                weekPattern: Array(1...20)
            )
        }
        return Course(
            name: "课程\(index)",
            location: "教学楼\(index % 10)",
            teacher: "教师\(index % 20)",
            schedules: schedules
        )
    }
    return Timetable(
        name: "大型测试课表",
        startDate: startDate,
        totalWeeks: 20,
        showWeekend: true,
        holidays: holidays,
        courses: courses
    )
}

@Test func transferAsyncPreservesRoundTripParity() async throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let table = makeSyntheticTimetable(holidayCount: 12, courseCount: 20, schedulesPerCourse: 5, calendar: calendar)
    let profile = TimeProfile.standard

    let syncEncoded = try TimetableTransfer.encode(table: table, profile: profile)
    let asyncEncoded = try await TimetableTransfer.encodeAsync(table: table, profile: profile)
    #expect(asyncEncoded == syncEncoded)

    let syncDecoded = try TimetableTransfer.decode(syncEncoded, calendar: calendar)
    let asyncDecoded = try await TimetableTransfer.decodeAsync(asyncEncoded, calendar: calendar)
    #expect(asyncDecoded.table.name == syncDecoded.table.name)
    #expect(asyncDecoded.table.startDate == syncDecoded.table.startDate)
    #expect(asyncDecoded.table.totalWeeks == syncDecoded.table.totalWeeks)
    #expect(asyncDecoded.table.showWeekend == syncDecoded.table.showWeekend)
    #expect(asyncDecoded.table.holidays == syncDecoded.table.holidays)
    #expect(asyncDecoded.table.courses == syncDecoded.table.courses)
    #expect(asyncDecoded.suggestedProfile == syncDecoded.suggestedProfile)
    #expect(asyncDecoded.warning == syncDecoded.warning)
}

@Test func transferAsyncPropagatesAppFailure() async {
    let oversized = Data(repeating: 32, count: 10_000_001)
    do {
        _ = try await TimetableTransfer.decodeAsync(oversized)
        Issue.record("Expected AppFailure for oversized JSON data")
    } catch let failure as AppFailure {
        #expect(failure.message.contains("10 MB"))
    } catch {
        Issue.record("Expected AppFailure, got \(error)")
    }

    let invalidDateJSON = Data("""
    {"version":"3.0","name":"无效日期","settings":{"startDate":"not-a-date","totalWeeks":20},"courses":[]}
    """.utf8)
    do {
        _ = try await TimetableTransfer.decodeAsync(invalidDateJSON)
        Issue.record("Expected AppFailure for invalid startDate")
    } catch let failure as AppFailure {
        #expect(failure.message.contains("开学日期"))
    } catch {
        Issue.record("Expected AppFailure, got \(error)")
    }

    let invalidTable = Timetable(name: "   ", totalWeeks: 20, courses: [])
    do {
        _ = try await TimetableTransfer.encodeAsync(table: invalidTable, profile: .standard)
        Issue.record("Expected AppFailure for blank timetable name")
    } catch is AppFailure {
        // Expected
    } catch {
        Issue.record("Expected AppFailure, got \(error)")
    }
}

@MainActor
@Test func transferAsyncThrowsCancellationErrorWhenCancelled() async throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let table = makeSyntheticTimetable(holidayCount: 420, courseCount: 500, schedulesPerCourse: 10, calendar: calendar)
    let data = try TimetableTransfer.encode(table: table, profile: .standard)

    let preCancelledDecode = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await TimetableTransfer.decodeAsync(data, calendar: calendar)
    }
    do {
        _ = try await preCancelledDecode.value
        Issue.record("Expected CancellationError for pre-cancelled decodeAsync")
    } catch is CancellationError {
        // Expected
    } catch {
        Issue.record("Expected CancellationError, got \(error)")
    }

    let preCancelledEncode = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await TimetableTransfer.encodeAsync(table: table, profile: .standard)
    }
    do {
        _ = try await preCancelledEncode.value
        Issue.record("Expected CancellationError for pre-cancelled encodeAsync")
    } catch is CancellationError {
        // Expected
    } catch {
        Issue.record("Expected CancellationError, got \(error)")
    }

    let cancelledDecode = Task { @MainActor in
        try await TimetableTransfer.decodeAsync(data, calendar: calendar)
    }
    cancelledDecode.cancel()
    do {
        _ = try await cancelledDecode.value
        Issue.record("Expected CancellationError for cancelled decodeAsync")
    } catch is CancellationError {
        // Expected
    } catch {
        Issue.record("Expected CancellationError, got \(error)")
    }

    let cancelledEncode = Task { @MainActor in
        try await TimetableTransfer.encodeAsync(table: table, profile: .standard)
    }
    cancelledEncode.cancel()
    do {
        _ = try await cancelledEncode.value
        Issue.record("Expected CancellationError for cancelled encodeAsync")
    } catch is CancellationError {
        // Expected
    } catch {
        Issue.record("Expected CancellationError, got \(error)")
    }
}

@MainActor
@Test func transferAsyncDoesNotBlockMainActorOnLargeTimetable() async throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let table = makeSyntheticTimetable(
        holidayCount: Timetable.maxHolidays,
        courseCount: 500,
        schedulesPerCourse: 10,
        calendar: calendar
    )
    let profile = TimeProfile.standard
    let clock = ContinuousClock()

    // Baseline: synchronous encode and decode block @MainActor for their entire duration.
    var syncEncoded = Data()
    let syncEncodeMainActorBlock = try clock.measure {
        syncEncoded = try TimetableTransfer.encode(table: table, profile: profile)
    }
    var syncDecodedCount = 0
    let syncDecodeMainActorBlock = try clock.measure {
        let preview = try TimetableTransfer.decode(syncEncoded, calendar: calendar)
        syncDecodedCount = preview.table.courses.reduce(0) { $0 + $1.schedules.count }
    }

    // Async encode: @MainActor stays responsive while encoding runs on the cooperative thread pool.
    let encodeFlag = CompletionFlag()
    let encodeTask = Task { @MainActor in
        defer { encodeFlag.isFinished = true }
        return try await TimetableTransfer.encodeAsync(table: table, profile: profile)
    }
    var encodeMainActorTicks = 0
    var maxEncodeMainActorGap: Duration = .zero
    var lastTick = clock.now
    while !encodeFlag.isFinished {
        await Task.yield()
        let now = clock.now
        let gap = lastTick.duration(to: now)
        if gap > maxEncodeMainActorGap { maxEncodeMainActorGap = gap }
        lastTick = now
        encodeMainActorTicks += 1
    }
    let asyncEncoded = try await encodeTask.value

    // Async decode: @MainActor stays responsive while decoding runs on the cooperative thread pool.
    let decodeFlag = CompletionFlag()
    let decodeTask = Task { @MainActor in
        defer { decodeFlag.isFinished = true }
        return try await TimetableTransfer.decodeAsync(asyncEncoded, calendar: calendar)
    }
    var decodeMainActorTicks = 0
    var maxDecodeMainActorGap: Duration = .zero
    lastTick = clock.now
    while !decodeFlag.isFinished {
        await Task.yield()
        let now = clock.now
        let gap = lastTick.duration(to: now)
        if gap > maxDecodeMainActorGap { maxDecodeMainActorGap = gap }
        lastTick = now
        decodeMainActorTicks += 1
    }
    let asyncDecoded = try await decodeTask.value
    let asyncDecodedCount = asyncDecoded.table.courses.reduce(0) { $0 + $1.schedules.count }

    #expect(syncDecodedCount == Timetable.maxTotalSchedules)
    #expect(asyncDecodedCount == Timetable.maxTotalSchedules)
    #expect(asyncDecoded.table.holidays.count == Timetable.maxHolidays)
    #expect(asyncDecoded.table.courses.count == 500)
    #expect(asyncEncoded == syncEncoded)
    #expect(encodeMainActorTicks > 0)
    #expect(decodeMainActorTicks > 0)
    #expect(syncEncodeMainActorBlock >= .zero)
    #expect(syncDecodeMainActorBlock >= .zero)
    #expect(maxEncodeMainActorGap >= .zero)
    #expect(maxDecodeMainActorGap >= .zero)
}
