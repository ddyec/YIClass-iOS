import Foundation

/// Pure value-type, Sendable date formatting and parsing helpers without ICU DateFormatter allocations.
public enum DateFormatting: Sendable {
    public static func gregorianCalendar(from calendar: Calendar = .current) -> Calendar {
        if calendar.identifier == .gregorian {
            return calendar
        }
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = calendar.timeZone
        return gregorian
    }

    public static func yearMonthDay(_ date: Date, calendar: Calendar = .current) -> String {
        let gregorian = gregorianCalendar(from: calendar)
        let components = gregorian.dateComponents([.year, .month, .day], from: date)
        var buffer: [UInt8] = []
        buffer.reserveCapacity(10)
        appendFourDigits(components.year ?? 0, to: &buffer)
        buffer.append(0x2D) // '-'
        appendTwoDigits(components.month ?? 0, to: &buffer)
        buffer.append(0x2D) // '-'
        appendTwoDigits(components.day ?? 0, to: &buffer)
        return String(decoding: buffer, as: UTF8.self)
    }

    public static func hourMinute(_ date: Date, calendar: Calendar = .current) -> String {
        let gregorian = gregorianCalendar(from: calendar)
        let components = gregorian.dateComponents([.hour, .minute], from: date)
        var buffer: [UInt8] = []
        buffer.reserveCapacity(5)
        appendTwoDigits(components.hour ?? 0, to: &buffer)
        buffer.append(0x3A) // ':'
        appendTwoDigits(components.minute ?? 0, to: &buffer)
        return String(decoding: buffer, as: UTF8.self)
    }

    public static func clockRange(start: Date, end: Date, calendar: Calendar = .current) -> String {
        hourMinute(start, calendar: calendar) + "–" + hourMinute(end, calendar: calendar)
    }

    public static func yearMonthDayHourMinute(_ date: Date, calendar: Calendar = .current) -> String {
        let gregorian = gregorianCalendar(from: calendar)
        let components = gregorian.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        var buffer: [UInt8] = []
        buffer.reserveCapacity(16)
        appendFourDigits(components.year ?? 0, to: &buffer)
        buffer.append(0x2D) // '-'
        appendTwoDigits(components.month ?? 0, to: &buffer)
        buffer.append(0x2D) // '-'
        appendTwoDigits(components.day ?? 0, to: &buffer)
        buffer.append(0x20) // ' '
        appendTwoDigits(components.hour ?? 0, to: &buffer)
        buffer.append(0x3A) // ':'
        appendTwoDigits(components.minute ?? 0, to: &buffer)
        return String(decoding: buffer, as: UTF8.self)
    }

    public static func date(year: Int, month: Int, day: Int, calendar: Calendar = .current) -> Date? {
        guard year >= 1, (1...12).contains(month), (1...daysInGregorianMonth(year: year, month: month)).contains(day) else { return nil }
        let gregorian = gregorianCalendar(from: calendar)
        let components = DateComponents(calendar: gregorian, timeZone: gregorian.timeZone, year: year, month: month, day: day)
        guard let result = gregorian.date(from: components) else { return nil }
        let roundTrip = gregorian.dateComponents([.year, .month, .day], from: result)
        guard roundTrip.year == year, roundTrip.month == month, roundTrip.day == day else { return nil }
        return result
    }

    public static func parseYearMonthDay(_ text: String, calendar: Calendar = .current) -> Date? {
        guard text.utf8.count == 10 else { return nil }
        let bytes = Array(text.utf8)
        guard bytes[4] == 0x2D, bytes[7] == 0x2D,
              let year = parseDigits(bytes, start: 0, count: 4),
              let month = parseDigits(bytes, start: 5, count: 2),
              let day = parseDigits(bytes, start: 8, count: 2) else { return nil }
        return date(year: year, month: month, day: day, calendar: calendar)
    }

    /// Parses timezone-less Flutter ISO-8601 strings in the specified calendar's timezone (Gregorian):
    /// `yyyy-MM-dd'T'HH:mm:ss` with optional 1–9 digit fractional seconds (`.S` through `.SSSSSSSSS`), and `yyyy-MM-dd`.
    public static func parseLocalISO8601(_ text: String, calendar: Calendar = .current) -> Date? {
        let count = text.utf8.count
        guard count == 10 || count == 19 || (21...29).contains(count) else { return nil }
        let bytes = Array(text.utf8)
        guard bytes[4] == 0x2D, bytes[7] == 0x2D,
              let year = parseDigits(bytes, start: 0, count: 4),
              let month = parseDigits(bytes, start: 5, count: 2),
              let day = parseDigits(bytes, start: 8, count: 2) else { return nil }
        if count == 10 {
            return date(year: year, month: month, day: day, calendar: calendar)
        }
        guard bytes[10] == 0x54, bytes[13] == 0x3A, bytes[16] == 0x3A,
              let hour = parseDigits(bytes, start: 11, count: 2),
              let minute = parseDigits(bytes, start: 14, count: 2),
              let second = parseDigits(bytes, start: 17, count: 2),
              year >= 1, (1...12).contains(month), (1...daysInGregorianMonth(year: year, month: month)).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else { return nil }

        let fractionalSeconds: Double
        if count == 19 {
            fractionalSeconds = 0
        } else {
            let fracCount = count - 20
            guard bytes[19] == 0x2E, let fraction = parseDigits(bytes, start: 20, count: fracCount) else { return nil }
            fractionalSeconds = Double(fraction) / fractionalScale(digits: fracCount)
        }

        // Calendar date and wall-clock bounds are validated above; avoid strict hour/minute
        // round-trip rejection so exports landing in a local DST spring-forward gap still import.
        let gregorian = gregorianCalendar(from: calendar)
        let components = DateComponents(
            calendar: gregorian,
            timeZone: gregorian.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )
        guard let base = gregorian.date(from: components) else { return nil }
        return fractionalSeconds == 0 ? base : base.addingTimeInterval(fractionalSeconds)
    }

    private static func daysInGregorianMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return isLeap ? 29 : 28
        default: return 0
        }
    }

    private static func fractionalScale(digits: Int) -> Double {
        switch digits {
        case 1: return 10.0
        case 2: return 100.0
        case 3: return 1_000.0
        case 4: return 10_000.0
        case 5: return 100_000.0
        case 6: return 1_000_000.0
        case 7: return 10_000_000.0
        case 8: return 100_000_000.0
        case 9: return 1_000_000_000.0
        default: return 1.0
        }
    }

    private static func parseDigits(_ bytes: [UInt8], start: Int, count: Int) -> Int? {
        var value = 0
        for index in start..<(start + count) {
            let byte = bytes[index]
            guard byte >= 0x30 && byte <= 0x39 else { return nil }
            value = value * 10 + Int(byte &- 0x30)
        }
        return value
    }

    private static func appendTwoDigits(_ value: Int, to buffer: inout [UInt8]) {
        let v = value >= 0 ? value : -value
        if v < 100 {
            buffer.append(0x30 &+ UInt8(v / 10))
            buffer.append(0x30 &+ UInt8(v % 10))
        } else {
            buffer.append(contentsOf: String(v).utf8)
        }
    }

    private static func appendFourDigits(_ value: Int, to buffer: inout [UInt8]) {
        let v = value >= 0 ? value : -value
        if v < 10_000 {
            buffer.append(0x30 &+ UInt8(v / 1000))
            buffer.append(0x30 &+ UInt8((v / 100) % 10))
            buffer.append(0x30 &+ UInt8((v / 10) % 10))
            buffer.append(0x30 &+ UInt8(v % 10))
        } else {
            buffer.append(contentsOf: String(v).utf8)
        }
    }
}
