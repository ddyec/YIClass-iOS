import Foundation

/// Pure value-type, Sendable date formatting and parsing helpers without ICU DateFormatter allocations.
public enum DateFormatting: Sendable {
    public static func yearMonthDay(_ date: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.year, .month, .day], from: date)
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
        let components = calendar.dateComponents([.hour, .minute], from: date)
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
        let components = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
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
        guard year >= 1, (1...12).contains(month), (1...31).contains(day) else { return nil }
        let components = DateComponents(calendar: calendar, timeZone: calendar.timeZone, year: year, month: month, day: day)
        guard let result = calendar.date(from: components) else { return nil }
        let roundTrip = calendar.dateComponents([.year, .month, .day], from: result)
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

    /// Parses timezone-less Flutter ISO-8601 strings in the specified calendar's timezone:
    /// `yyyy-MM-dd'T'HH:mm:ss.SSSSSS`, `yyyy-MM-dd'T'HH:mm:ss.SSS`, `yyyy-MM-dd'T'HH:mm:ss`, and `yyyy-MM-dd`.
    public static func parseLocalISO8601(_ text: String, calendar: Calendar = .current) -> Date? {
        let count = text.utf8.count
        guard count == 10 || count == 19 || count == 23 || count == 26 else { return nil }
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
              year >= 1, (1...12).contains(month), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else { return nil }

        let fractionalSeconds: Double
        if count == 19 {
            fractionalSeconds = 0
        } else if count == 23 {
            guard bytes[19] == 0x2E, let milliseconds = parseDigits(bytes, start: 20, count: 3) else { return nil }
            fractionalSeconds = Double(milliseconds) / 1_000.0
        } else {
            guard bytes[19] == 0x2E, let microseconds = parseDigits(bytes, start: 20, count: 6) else { return nil }
            fractionalSeconds = Double(microseconds) / 1_000_000.0
        }

        let components = DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )
        guard let base = calendar.date(from: components) else { return nil }
        let roundTrip = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: base)
        guard roundTrip.year == year, roundTrip.month == month, roundTrip.day == day,
              roundTrip.hour == hour, roundTrip.minute == minute, roundTrip.second == second else { return nil }
        return fractionalSeconds == 0 ? base : base.addingTimeInterval(fractionalSeconds)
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
