import Foundation
import Testing
@testable import YIClassCore

@Test func strictYearMonthDayValidationEdgeCases() throws {
    var shanghai = Calendar(identifier: .gregorian)
    shanghai.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    var losAngeles = Calendar(identifier: .gregorian)
    losAngeles.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    var havana = Calendar(identifier: .gregorian)
    havana.timeZone = TimeZone(identifier: "America/Havana")!

    // Valid dates across timezones, leap years, and DST transitions
    let validCases: [(String, Calendar, Int, Int, Int)] = [
        ("2024-02-29", shanghai, 2024, 2, 29),
        ("2000-02-29", shanghai, 2000, 2, 29),
        ("2026-01-01", shanghai, 2026, 1, 1),
        ("2026-12-31", shanghai, 2026, 12, 31),
        ("2026-03-08", losAngeles, 2026, 3, 8),   // US DST spring forward
        ("2026-11-01", losAngeles, 2026, 11, 1),  // US DST fall back
        ("2026-03-08", havana, 2026, 3, 8)        // Midnight DST spring forward
    ]
    for (text, cal, y, m, d) in validCases {
        let parsed = try AssistantDateEdits.date(text, calendar: cal)
        let comps = cal.dateComponents([.year, .month, .day], from: parsed)
        #expect(comps.year == y)
        #expect(comps.month == m)
        #expect(comps.day == d)
        #expect(DateFormatting.yearMonthDay(parsed, calendar: cal) == text)
    }

    // Invalid dates must throw AppFailure with exact message
    let invalidInputs = [
        "2026-02-30",
        "2026-02-29",
        "2026-04-31",
        "2026-9-1",
        "2026-09-1",
        "2026-13-01",
        "2026-00-10",
        "2026-01-00",
        "0000-01-01",
        " 2026-09-01",
        "2026-09-01 ",
        "2026/09/01",
        "２０２６-09-01",
        ""
    ]
    for bad in invalidInputs {
        do {
            _ = try AssistantDateEdits.date(bad, calendar: shanghai)
            Issue.record("Expected AppFailure for invalid date '\(bad)'")
        } catch let error as AppFailure {
            #expect(error.message == "调课日期必须为有效的 yyyy-MM-dd。")
        }
    }
}

@Test func timetableTransferSupportsAllSixFormatsAndSinglePassErrors() throws {
    var shanghai = Calendar(identifier: .gregorian)
    shanghai.timeZone = TimeZone(identifier: "Asia/Shanghai")! // UTC+8

    // 1. Internet ISO-8601 with fractional seconds (UTC 3-digit, Flutter UTC 6-digit, and offset)
    let utcFrac = try #require(TimetableTransfer.parseDate("2026-09-01T00:00:00.123Z", calendar: shanghai))
    let utcMicro = try #require(TimetableTransfer.parseDate("2026-09-01T00:00:00.123456Z", calendar: shanghai))
    let offsetFrac = try #require(TimetableTransfer.parseDate("2026-09-01T08:00:00.123+08:00", calendar: shanghai))
    #expect(abs(utcFrac.timeIntervalSince(offsetFrac)) < 0.0001)

    // 2. Internet ISO-8601 without fractional seconds (UTC & offset)
    let utcWhole = try #require(TimetableTransfer.parseDate("2026-09-01T00:00:00Z", calendar: shanghai))
    let offsetWhole = try #require(TimetableTransfer.parseDate("2026-09-01T08:00:00+08:00", calendar: shanghai))
    #expect(utcWhole == offsetWhole)
    #expect(abs(utcMicro.timeIntervalSince(utcWhole) - 0.123456) < 0.00001)

    // 3. Flutter timezone-less variable-length fractional seconds (1–9 digits, local timezone)
    let variableFractionalCases: [(String, Double)] = [
        ("2026-09-01T08:00:00.5", 0.5),
        ("2026-09-01T08:00:00.12", 0.12),
        ("2026-09-01T08:00:00.123", 0.123),
        ("2026-09-01T08:00:00.1234", 0.1234),
        ("2026-09-01T08:00:00.12345", 0.12345),
        ("2026-09-01T08:00:00.123456", 0.123456),
        ("2026-09-01T08:00:00.123456789", 0.123456789)
    ]
    for (text, expectedFraction) in variableFractionalCases {
        let parsed = try #require(TimetableTransfer.parseDate(text, calendar: shanghai))
        #expect(abs(parsed.timeIntervalSince(utcWhole) - expectedFraction) < 0.000001)
    }

    // 4. Flutter timezone-less seconds (local timezone)
    let localSec = try #require(TimetableTransfer.parseDate("2026-09-01T08:00:00", calendar: shanghai))
    #expect(localSec == utcWhole)

    // 5. Flutter date-only (local timezone midnight)
    let localDateOnly = try #require(TimetableTransfer.parseDate("2026-09-01", calendar: shanghai))
    let expectedMidnight = try #require(TimetableTransfer.parseDate("2026-08-31T16:00:00Z", calendar: shanghai))
    #expect(localDateOnly == expectedMidnight)

    // Invalid inputs
    for bad in [
        "2026-02-30",
        "2026-02-29",
        "2026-02-30T10:00:00",
        "2026-02-29T10:00:00",
        "2026-09-01T25:00:00",
        "2026-09-01T08:00:00.",
        "2026-09-01T08:00:00.1234567890",
        "2026-09-01T08:00:00.12a",
        "not-a-date"
    ] {
        #expect(TimetableTransfer.parseDate(bad, calendar: shanghai) == nil)
    }

    // Encode produces YYYY-MM-DDTHH:MM:SSZ UTC strings
    let table = Timetable(
        name: "导出测试",
        startDate: utcWhole,
        totalWeeks: 20,
        showWeekend: true,
        holidays: [expectedMidnight],
        courses: [Course(name: "数学", schedules: [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1])])]
    )
    let encoded = try TimetableTransfer.encode(table: table, profile: .standard)
    let encodedText = String(decoding: encoded, as: UTF8.self)
    #expect(encodedText.contains("\"startDate\" : \"2026-09-01T00:00:00Z\""))
    #expect(encodedText.contains("\"2026-08-31T16:00:00Z\""))

    // Single-pass decode error messages
    let badStartJSON = Data(#"{"name":"坏开学日","settings":{"startDate":"2026-02-30"},"courses":[]}"#.utf8)
    do {
        _ = try TimetableTransfer.decode(badStartJSON)
        Issue.record("Expected AppFailure for invalid startDate")
    } catch let error as AppFailure {
        #expect(error.message == "课表开学日期格式无效。")
    }

    let badHolidayJSON = Data(#"{"name":"坏假日","settings":{"startDate":"2026-09-01T00:00:00Z","holidays":["2026-10-01","2026-02-30"]},"courses":[]}"#.utf8)
    do {
        _ = try TimetableTransfer.decode(badHolidayJSON)
        Issue.record("Expected AppFailure for invalid holiday")
    } catch let error as AppFailure {
        #expect(error.message == "停课日期格式无效。")
    }
}

@Test func assistantDateContextExtractsChineseAndISODatesWithSwiftRegex() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let start = calendar.date(from: DateComponents(year: 2026, month: 9, day: 1))!
    let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 10, hour: 9, minute: 0))!
    let course = Course(
        name: "数据结构",
        location: "信科101",
        schedules: [CourseSchedule(weekday: 2, periods: [1, 2], weekPattern: Array(1...20))]
    )
    let table = Timetable(name: "秋季", startDate: start, totalWeeks: 20, showWeekend: true, courses: [course])

    // Cross-New-Year date (1月5日 -> 2027-01-05 is inside 20-week semester starting 2026-09-01),
    // explicit Chinese year, Chinese without year, ISO date, and invalid dates that must be ignored.
    let text = "通知：2026年9月29日、10月20号、2026-11-03、1月5日调课；忽略无效日期2026年2月30日和2026-02-30。"
    let ledger = AssistantDateContext.ledger(table: table, profile: .standard, text: text, now: now, calendar: calendar)

    #expect(ledger.contains("2026-09-29"))
    #expect(ledger.contains("2026-10-20"))
    #expect(ledger.contains("2026-11-03"))
    #expect(ledger.contains("2027-01-05"))
    #expect(ledger.contains("数据结构"))
    #expect(!ledger.contains("2026-02-30"))
}

@Test func nonGregorianCalendarsNormalizeToGregorianWhilePreservingTimeZone() throws {
    let cases: [(Calendar.Identifier, String)] = [
        (.japanese, "Asia/Tokyo"),
        (.buddhist, "Asia/Bangkok"),
        (.republicOfChina, "Asia/Taipei")
    ]
    for (identifier, tzID) in cases {
        var nonGregorian = Calendar(identifier: identifier)
        nonGregorian.timeZone = TimeZone(identifier: tzID)!
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = TimeZone(identifier: tzID)!

        let expectedDay = gregorian.date(from: DateComponents(year: 2026, month: 9, day: 29))!
        let expectedTime = gregorian.date(from: DateComponents(year: 2026, month: 9, day: 29, hour: 8, minute: 30))!

        #expect(DateFormatting.yearMonthDay(expectedDay, calendar: nonGregorian) == "2026-09-29")
        #expect(DateFormatting.yearMonthDayHourMinute(expectedTime, calendar: nonGregorian) == "2026-09-29 08:30")
        #expect(DateFormatting.date(year: 2026, month: 9, day: 29, calendar: nonGregorian) == expectedDay)
        #expect(DateFormatting.parseYearMonthDay("2026-09-29", calendar: nonGregorian) == expectedDay)
        #expect(try AssistantDateEdits.date("2026-09-29", calendar: nonGregorian) == expectedDay)
        #expect(DateFormatting.parseLocalISO8601("2026-09-29T08:30:00", calendar: nonGregorian) == expectedTime)

        let start = gregorian.date(from: DateComponents(year: 2026, month: 9, day: 1))!
        let now = gregorian.date(from: DateComponents(year: 2026, month: 9, day: 10, hour: 9, minute: 0))!
        let table = Timetable(name: "非公历测试", startDate: start, totalWeeks: 20, showWeekend: true, courses: [])
        let ledger = AssistantDateContext.ledger(
            table: table,
            profile: .standard,
            text: "2026年9月29日、10月20号、2026-11-03、1月5日调课",
            now: now,
            calendar: nonGregorian
        )
        #expect(ledger.contains("2026-09-29"))
        #expect(ledger.contains("2026-10-20"))
        #expect(ledger.contains("2026-11-03"))
        #expect(ledger.contains("2027-01-05"))
    }
}

@Test func parseLocalISO8601AcceptsDSTSpringForwardGapTimestamps() throws {
    var losAngeles = Calendar(identifier: .gregorian)
    losAngeles.timeZone = TimeZone(identifier: "America/Los_Angeles")!
    var havana = Calendar(identifier: .gregorian)
    havana.timeZone = TimeZone(identifier: "America/Havana")!

    // 2026-03-08 02:00 -> 03:00 PDT in America/Los_Angeles
    let gapWhole = try #require(TimetableTransfer.parseDate("2026-03-08T02:30:00", calendar: losAngeles))
    let gapFrac = try #require(TimetableTransfer.parseDate("2026-03-08T02:30:00.5", calendar: losAngeles))
    #expect(DateFormatting.yearMonthDay(gapWhole, calendar: losAngeles) == "2026-03-08")
    #expect(abs(gapFrac.timeIntervalSince(gapWhole) - 0.5) < 0.0001)

    // 2026-03-08 00:00 -> 01:00 CDT in America/Havana
    let midnightGap = try #require(TimetableTransfer.parseDate("2026-03-08T00:30:00.12", calendar: havana))
    #expect(DateFormatting.yearMonthDay(midnightGap, calendar: havana) == "2026-03-08")
}

@Test func dateFormattingHelpersAndClockRangeFormat() {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let start = calendar.date(from: DateComponents(year: 2026, month: 3, day: 5, hour: 8, minute: 5))!
    let end = calendar.date(from: DateComponents(year: 2026, month: 3, day: 5, hour: 19, minute: 45))!

    #expect(DateFormatting.yearMonthDay(start, calendar: calendar) == "2026-03-05")
    #expect(DateFormatting.hourMinute(start, calendar: calendar) == "08:05")
    #expect(DateFormatting.hourMinute(end, calendar: calendar) == "19:45")
    #expect(DateFormatting.clockRange(start: start, end: end, calendar: calendar) == "08:05–19:45")
    #expect(DateFormatting.yearMonthDayHourMinute(start, calendar: calendar) == "2026-03-05 08:05")

    // Verify AssistantDateEdits.summary handles subset courseIDs, unschedule note, and invalid move.from
    let c1 = Course(name: "高数", schedules: [CourseSchedule(weekday: 2, periods: [1, 2], weekPattern: [1])])
    let c2 = Course(name: "英语", schedules: [CourseSchedule(weekday: 2, periods: [3, 4], weekPattern: [1])])
    let table = Timetable(startDate: calendar.date(from: DateComponents(year: 2026, month: 9, day: 1))!, courses: [c1, c2])
    let moves = [
        AssistantDateMove(from: "2026-09-01", to: "2026-09-08", courseIDs: [c1.id], targetOriginal: "unschedule"),
        AssistantDateMove(from: "2026-02-30", to: "2026-09-09", courseIDs: nil, targetOriginal: "keep")
    ]
    let summary = AssistantDateEdits.summary(before: table, after: table, moves: moves, calendar: calendar)
    #expect(summary == "2026-09-01 → 2026-09-08：高数（1 门）。目标日原课程保留为未排时间。\n2026-02-30 → 2026-09-09：（0 门）。")
}

@Test func formatterAndDateHotPathsBenchmark() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let startDate = calendar.date(from: DateComponents(year: 2026, month: 9, day: 1))!

    // 1. AssistantDateEdits.summary on 30 moves and 500 courses
    let courses: [Course] = (0..<500).map { i in
        Course(
            name: "课程\(i)",
            location: "教学楼\(i % 10)",
            teacher: "教师\(i % 20)",
            schedules: [
                CourseSchedule(
                    weekday: (i % 7) + 1,
                    periods: [((i % 5) * 2) + 1, ((i % 5) * 2) + 2],
                    weekPattern: Array(1...20)
                )
            ]
        )
    }
    let table = Timetable(name: "大型课表", startDate: startDate, totalWeeks: 20, showWeekend: true, courses: courses)
    let moves: [AssistantDateMove] = (0..<30).map { offset in
        let fromDate = calendar.date(byAdding: .day, value: offset, to: startDate)!
        let toDate = calendar.date(byAdding: .day, value: offset + 40, to: startDate)!
        return AssistantDateMove(
            from: DateFormatting.yearMonthDay(fromDate, calendar: calendar),
            to: DateFormatting.yearMonthDay(toDate, calendar: calendar),
            courseIDs: nil,
            targetOriginal: "keep"
        )
    }

    // 2. TimetableTransfer.decode on a timetable with 60 holidays
    let holidayStrings: [String] = (0..<60).map { i in
        let d = calendar.date(byAdding: .day, value: i * 2, to: startDate)!
        let ymd = DateFormatting.yearMonthDay(d, calendar: calendar)
        switch i % 6 {
        case 0: return "\(ymd)T00:00:00.123Z"
        case 1: return "\(ymd)T00:00:00Z"
        case 2: return "\(ymd)T00:00:00.123456"
        case 3: return "\(ymd)T00:00:00.000"
        case 4: return "\(ymd)T00:00:00"
        default: return ymd
        }
    }
    let holidayJSON = holidayStrings.map { "\"\($0)\"" }.joined(separator: ",")
    let transferData = Data("""
    {"version":"3.0","name":"含假日课表","settings":{"startDate":"2026-09-01T00:00:00.000","totalWeeks":20,"showWeekend":true,"holidays":[\(holidayJSON)]},"courses":[{"name":"高等数学","schedules":[{"weekday":1,"periods":[1,2],"weekPattern":[1,2]}]}]}
    """.utf8)

    // 3. AssistantDateContext.ledger on 20 chat messages
    let messages: [String] = (0..<20).map { i in
        let day = (i % 28) + 1
        let dayTwo = day < 10 ? "0\(day)" : "\(day)"
        return "通知\(i)：请把2026年9月\(day)日和2026-10-\(dayTwo)的课程调整到11月\(day)号。"
    }
    let ledgerTable = Timetable(name: "测试课表", startDate: startDate, totalWeeks: 20, showWeekend: true, courses: Array(courses.prefix(20)))
    let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 15, hour: 9, minute: 30))!

    // 4. 150 HH:mm clock range formats
    let lessonPairs: [(Date, Date)] = (0..<150).map { i in
        let s = calendar.date(from: DateComponents(year: 2026, month: 9, day: 15, hour: 8 + (i % 12), minute: (i * 5) % 60))!
        let e = s.addingTimeInterval(45 * 60)
        return (s, e)
    }

    let clock = ContinuousClock()
    var summaryText = ""
    let summaryDuration = clock.measure {
        summaryText = AssistantDateEdits.summary(before: table, after: table, moves: moves, calendar: calendar)
    }

    var decodedHolidays = 0
    let decodeDuration = try clock.measure {
        let preview = try TimetableTransfer.decode(transferData)
        decodedHolidays = preview.table.holidays.count
    }

    var ledgerLength = 0
    let ledgerDuration = clock.measure {
        for message in messages {
            ledgerLength += AssistantDateContext.ledger(table: ledgerTable, profile: .standard, text: message, now: now, calendar: calendar).count
        }
    }

    var clockRangesCount = 0
    let clockDuration = clock.measure {
        for (start, end) in lessonPairs {
            let range = DateFormatting.clockRange(start: start, end: end, calendar: calendar)
            if range.count == 11 { clockRangesCount += 1 }
        }
    }

    let totalDuration = summaryDuration + decodeDuration + ledgerDuration + clockDuration

    #expect(!summaryText.isEmpty)
    #expect(decodedHolidays == 60)
    #expect(ledgerLength > 0)
    #expect(clockRangesCount == 150)
    #expect(totalDuration < .seconds(2))
}
