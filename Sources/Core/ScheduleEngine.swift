import Foundation

public struct CourseBlock: Identifiable, Equatable, Sendable {
    public var course: Course
    public var weekday: Int
    public var first: Int
    public var last: Int
    public var key: String
    public var id: String { key }
}

public enum ScheduleEngine {
    public static func monday(of date: Date, calendar: Calendar = .current) -> Date {
        let day = calendar.startOfDay(for: date)
        let offset = (calendar.component(.weekday, from: day) + 5) % 7
        return calendar.date(byAdding: .day, value: -offset, to: day)!
    }
    public static func week(on date: Date, table: Timetable, calendar: Calendar = .current) -> Int {
        week(on: date, semesterMonday: monday(of: table.startDate, calendar: calendar), calendar: calendar)
    }
    internal static func week(on date: Date, semesterMonday: Date, calendar: Calendar) -> Int {
        let days = calendar.dateComponents([.day], from: semesterMonday,
                                          to: calendar.startOfDay(for: date)).day ?? 0
        return Int(floor(Double(days) / 7)) + 1
    }
    public static func date(week: Int, weekday: Int, table: Timetable, calendar: Calendar = .current) -> Date {
        calendar.date(byAdding: .day, value: (week - 1) * 7 + weekday - 1,
                      to: monday(of: table.startDate, calendar: calendar))!
    }
    internal static func holidayDays(for table: Timetable, calendar: Calendar) -> Set<Date> {
        guard !table.holidays.isEmpty else { return [] }
        return Set(table.holidays.map { calendar.startOfDay(for: $0) })
    }
    public static func blocks(table: Timetable, week: Int, calendar: Calendar = .current) -> [CourseBlock] {
        guard !table.courses.isEmpty else { return [] }
        let semesterMonday = monday(of: table.startDate, calendar: calendar)
        let holidays = holidayDays(for: table, calendar: calendar)
        return blocks(table: table, week: week, semesterMonday: semesterMonday, holidayDays: holidays, calendar: calendar)
    }
    internal static func blocks(table: Timetable, week: Int, semesterMonday: Date,
                                holidayDays: Set<Date>, calendar: Calendar) -> [CourseBlock] {
        guard !table.courses.isEmpty else { return [] }
        var isHoliday = [Bool](repeating: false, count: 8)
        if !holidayDays.isEmpty {
            let weekOffset = (week - 1) * 7
            var hasActiveDay = false
            for day in 1...7 {
                let dayDate = calendar.date(byAdding: .day, value: weekOffset + day - 1, to: semesterMonday)!
                let holiday = holidayDays.contains(calendar.startOfDay(for: dayDate))
                isHoliday[day] = holiday
                if !holiday { hasActiveDay = true }
            }
            guard hasActiveDay else { return [] }
        }

        var blocks: [CourseBlock] = []
        for course in table.courses {
            var periodsByDay = [[Int]](repeating: [], count: 8)
            for schedule in course.schedules where (1...7).contains(schedule.weekday)
                && !isHoliday[schedule.weekday]
                && schedule.weekPattern.contains(week) {
                periodsByDay[schedule.weekday].append(contentsOf: schedule.periods)
            }
            for day in 1...7 where !periodsByDay[day].isEmpty {
                let periods = Set(periodsByDay[day]).sorted()
                var runStart = periods[0]
                var runEnd = periods[0]
                for period in periods.dropFirst() {
                    if runEnd + 1 == period {
                        runEnd = period
                    } else {
                        blocks.append(CourseBlock(course: course, weekday: day, first: runStart, last: runEnd,
                                                  key: "\(course.id)-\(day)-\(runStart)"))
                        runStart = period
                        runEnd = period
                    }
                }
                blocks.append(CourseBlock(course: course, weekday: day, first: runStart, last: runEnd,
                                          key: "\(course.id)-\(day)-\(runStart)"))
            }
        }
        return blocks.sorted { ($0.weekday, $0.first, $0.course.name) < ($1.weekday, $1.first, $1.course.name) }
    }
    /// Transitive overlap groups stay together; no conflicting course is hidden.
    public static func overlapGroups(_ blocks: [CourseBlock]) -> [[CourseBlock]] {
        var groups: [[CourseBlock]] = []
        for block in blocks.sorted(by: { $0.first < $1.first }) {
            if let group = groups.last, let end = group.map(\.last).max(), block.first <= end {
                groups[groups.count - 1].append(block)
            } else { groups.append([block]) }
        }
        return groups
    }
    private struct PreparedSchedule: Hashable {
        let weekday: Int
        let periodMask: UInt64
        let weekMask: UInt64
        let overflowPeriods: Set<Int>?
        let overflowWeeks: Set<Int>?

        init(_ schedule: CourseSchedule) {
            weekday = schedule.weekday
            (periodMask, overflowPeriods) = Self.mask(for: schedule.periods)
            (weekMask, overflowWeeks) = Self.mask(for: schedule.weekPattern)
        }

        private static func mask(for values: [Int]) -> (UInt64, Set<Int>?) {
            var bits: UInt64 = 0
            var overflow: Set<Int>?
            for value in values {
                if (1...64).contains(value) {
                    bits |= UInt64(1) << UInt64(value - 1)
                } else if overflow == nil {
                    overflow = [value]
                } else {
                    overflow?.insert(value)
                }
            }
            return (bits, overflow)
        }

        var hasOutOfRangeSlot: Bool {
            !(1...7).contains(weekday) || overflowPeriods != nil || overflowWeeks != nil
        }

        private static func overlaps(_ lhsMask: UInt64, _ lhsOverflow: Set<Int>?,
                                     _ rhsMask: UInt64, _ rhsOverflow: Set<Int>?) -> Bool {
            if (lhsMask & rhsMask) != 0 { return true }
            if let lhsOverflow, let rhsOverflow { return !lhsOverflow.isDisjoint(with: rhsOverflow) }
            return false
        }

        func conflicts(with other: PreparedSchedule) -> Bool {
            weekday == other.weekday
                && Self.overlaps(periodMask, overflowPeriods, other.periodMask, other.overflowPeriods)
                && Self.overlaps(weekMask, overflowWeeks, other.weekMask, other.overflowWeeks)
        }
    }

    public static func conflictCount(courses: [Course]) -> Int {
        let courseCount = courses.count
        guard courseCount > 1 else { return 0 }

        var courseWeekMasks = [UInt64](repeating: 0, count: 7 * 64)
        var touchedSlots: [Int] = []
        var slotBuckets: [Int: [Int]] = [:]
        var overflowByWeekday: [Int: [(courseIndex: Int, schedules: [PreparedSchedule])]] = [:]

        for (courseIndex, course) in courses.enumerated() {
            guard !course.schedules.isEmpty else { continue }
            var overflowSetByWeekday: [Int: Set<PreparedSchedule>] = [:]

            for schedule in course.schedules {
                guard !schedule.periods.isEmpty, !schedule.weekPattern.isEmpty else { continue }
                let prepared = PreparedSchedule(schedule)
                if (1...7).contains(prepared.weekday), prepared.periodMask != 0, prepared.weekMask != 0 {
                    let dayOffset = (prepared.weekday - 1) * 64
                    var periodBits = prepared.periodMask
                    while periodBits != 0 {
                        let periodBit = periodBits.trailingZeroBitCount
                        periodBits &= periodBits &- 1
                        let slot = dayOffset + periodBit
                        if courseWeekMasks[slot] == 0 {
                            touchedSlots.append(slot)
                        }
                        courseWeekMasks[slot] |= prepared.weekMask
                    }
                }
                if prepared.hasOutOfRangeSlot {
                    overflowSetByWeekday[prepared.weekday, default: []].insert(prepared)
                }
            }

            for slot in touchedSlots {
                var weekBits = courseWeekMasks[slot]
                courseWeekMasks[slot] = 0
                let slotPrefix = slot << 6
                while weekBits != 0 {
                    let weekBit = weekBits.trailingZeroBitCount
                    weekBits &= weekBits &- 1
                    slotBuckets[slotPrefix | weekBit, default: []].append(courseIndex)
                }
            }
            touchedSlots.removeAll(keepingCapacity: true)

            for (weekday, schedules) in overflowSetByWeekday {
                overflowByWeekday[weekday, default: []].append((courseIndex, Array(schedules)))
            }
        }

        let wordCount = (courseCount + 63) >> 6
        var conflictBits: [UInt64] = []
        var bucketMask: [UInt64] = []

        func ensureConflictBits() {
            if conflictBits.isEmpty {
                conflictBits = [UInt64](repeating: 0, count: courseCount * wordCount)
            }
        }

        @inline(__always)
        func markPair(_ left: Int, _ right: Int) {
            conflictBits[left * wordCount + (right >> 6)] |= UInt64(1) << UInt64(right & 63)
        }

        @inline(__always)
        func isMarked(_ left: Int, _ right: Int) -> Bool {
            guard !conflictBits.isEmpty else { return false }
            return (conflictBits[left * wordCount + (right >> 6)] & (UInt64(1) << UInt64(right & 63))) != 0
        }

        for bucket in slotBuckets.values where bucket.count > 1 {
            ensureConflictBits()
            if bucket.count == 2 {
                markPair(bucket[0], bucket[1])
            } else if bucket.count <= 16 {
                for leftPos in 0..<(bucket.count - 1) {
                    let left = bucket[leftPos]
                    let rowBase = left * wordCount
                    for rightPos in (leftPos + 1)..<bucket.count {
                        let right = bucket[rightPos]
                        conflictBits[rowBase + (right >> 6)] |= UInt64(1) << UInt64(right & 63)
                    }
                }
            } else {
                if bucketMask.isEmpty {
                    bucketMask = [UInt64](repeating: 0, count: wordCount)
                } else {
                    for w in 0..<wordCount { bucketMask[w] = 0 }
                }
                for courseIndex in bucket {
                    bucketMask[courseIndex >> 6] |= UInt64(1) << UInt64(courseIndex & 63)
                }
                for courseIndex in bucket {
                    let rowBase = courseIndex * wordCount
                    let startWord = courseIndex >> 6
                    let bit = courseIndex & 63
                    if bit < 63 {
                        let upperMask = ~UInt64(0) << UInt64(bit + 1)
                        conflictBits[rowBase + startWord] |= bucketMask[startWord] & upperMask
                    }
                    if startWord + 1 < wordCount {
                        for w in (startWord + 1)..<wordCount {
                            conflictBits[rowBase + w] |= bucketMask[w]
                        }
                    }
                }
            }
        }

        for entries in overflowByWeekday.values where entries.count > 1 {
            for leftPos in 0..<(entries.count - 1) {
                let leftEntry = entries[leftPos]
                for rightPos in (leftPos + 1)..<entries.count {
                    let rightEntry = entries[rightPos]
                    let left = min(leftEntry.courseIndex, rightEntry.courseIndex)
                    let right = max(leftEntry.courseIndex, rightEntry.courseIndex)
                    if isMarked(left, right) { continue }
                    if leftEntry.schedules.contains(where: { a in
                        rightEntry.schedules.contains { b in a.conflicts(with: b) }
                    }) {
                        ensureConflictBits()
                        markPair(left, right)
                    }
                }
            }
        }

        guard !conflictBits.isEmpty else { return 0 }
        var count = 0
        for word in conflictBits {
            count += word.nonzeroBitCount
        }
        return count
    }
}
