import Foundation

public struct PDFGridDocument: Codable, Equatable, Sendable {
    public let columns: [String]
    public let otherCourses: String
    public let source: String

    public init(columns: [String], otherCourses: String) {
        self.columns = columns
        self.otherCourses = otherCourses
        self.source = Self.buildSource(columns: columns, otherCourses: otherCourses)
    }

    private enum CodingKeys: String, CodingKey {
        case columns
        case otherCourses
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let columns = try container.decode([String].self, forKey: .columns)
        let otherCourses = try container.decode(String.self, forKey: .otherCourses)
        self.init(columns: columns, otherCourses: otherCourses)
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.columns == rhs.columns && lhs.otherCourses == rhs.otherCourses
    }

    private static func buildSource(columns: [String], otherCourses: String) -> String {
        columns.enumerated().map { "星期\($0.offset + 1)：\n\($0.element)" }.joined(separator: "\n\n") + "\n其他课程：\n" + otherCourses
    }
}

public struct SourceReviewMetrics: Equatable, Sendable {
    public static let maxAITextCharacters = 18_000

    public let characterCount: Int
    public let matchesGridSource: Bool
    public let hasNonWhitespaceText: Bool

    public init(text: String, gridSource: String?) {
        self.characterCount = text.count
        if let gridSource {
            self.matchesGridSource = text.utf8.count == gridSource.utf8.count && text == gridSource
        } else {
            self.matchesGridSource = false
        }
        let whitespace = CharacterSet.whitespacesAndNewlines
        self.hasNonWhitespaceText = text.unicodeScalars.contains { !whitespace.contains($0) }
    }

    public init(text: String, grid: PDFGridDocument?) {
        self.init(text: text, gridSource: grid?.source)
    }

    public func canDirectPreview(changesCurrent: Bool) -> Bool {
        !changesCurrent && matchesGridSource
    }

    public func exceedsAITextLimit(limit: Int = maxAITextCharacters) -> Bool {
        characterCount > limit
    }

    public func canSubmitToAI(hasAttachments: Bool, limit: Int = maxAITextCharacters) -> Bool {
        (hasNonWhitespaceText || hasAttachments) && characterCount <= limit
    }
}

public struct PDFGridHeaderBox: Sendable, Equatable {
    public let midX: Double
    public let maxY: Double
    public init(midX: Double, maxY: Double) {
        self.midX = midX
        self.maxY = maxY
    }
}

public struct PDFGridLayout: Sendable, Equatable {
    public static let columnCount = 7
    public static let minimumSpacing: Double = 1

    public let spacing: Double
    public let left: Double
    public let headerMaxY: Double

    public init?(headerBoxes: [PDFGridHeaderBox]) {
        guard headerBoxes.count == Self.columnCount else { return nil }
        guard headerBoxes.allSatisfy({ $0.midX.isFinite && $0.maxY.isFinite }) else { return nil }
        let sortedMidX = headerBoxes.map(\.midX).sorted()
        let spacing = (sortedMidX[Self.columnCount - 1] - sortedMidX[0]) / Double(Self.columnCount - 1)
        let left = sortedMidX[0] - spacing / 2
        guard let headerMaxY = headerBoxes.map(\.maxY).max(),
              spacing.isFinite, spacing > Self.minimumSpacing,
              left.isFinite, headerMaxY.isFinite else { return nil }
        self.spacing = spacing
        self.left = left
        self.headerMaxY = headerMaxY
    }

    public func columnIndex(forMidX midX: Double) -> Int? {
        guard midX.isFinite else { return nil }
        let rawColumn = floor((midX - left) / spacing)
        guard rawColumn.isFinite, rawColumn >= 0, rawColumn < Double(Self.columnCount) else { return nil }
        return Int(rawColumn)
    }
}

public enum PDFTimetableImporter {
    public static let maxSourceCharacters = 200_000

    private struct CourseKey: Hashable {
        let name: String
        let location: String
        let teacher: String
    }

    private static let anchorRegex = try! NSRegularExpression(
        pattern: #"\((\d+)(?:[-~—](\d+))?节\)(第?\d+(?:[-~—]\d+)?周(?:\([单双]\))?)"#,
        options: [.dotMatchesLineSeparators]
    )
    private static let periodMarkerRegex = try! NSRegularExpression(
        pattern: #"\(\d+(?:[-~—]\d+)?节\)"#,
        options: [.dotMatchesLineSeparators]
    )
    private static let teachingFieldRegex = try! NSRegularExpression(
        pattern: #"(?:^|/)教学班:([^/]+)"#,
        options: [.dotMatchesLineSeparators]
    )
    private static let locationFieldRegex = try! NSRegularExpression(
        pattern: #"(?:^|/)场地:([^/]+)"#,
        options: [.dotMatchesLineSeparators]
    )
    private static let teacherFieldRegex = try! NSRegularExpression(
        pattern: #"(?:^|/)教师:([^/]+)"#,
        options: [.dotMatchesLineSeparators]
    )
    private static let teachingSuffixRegex = try! NSRegularExpression(pattern: #"-\d+.*$"#)
    private static let otherWhitespaceRegex = try! NSRegularExpression(pattern: #"\s+"#)
    private static let otherSeparatorRegex = try! NSRegularExpression(pattern: #" ?([-/]) ?"#)
    private static let unscheduledEntryRegex = try! NSRegularExpression(
        pattern: #"(?<=\s)([^\s()]+)\(共\d+周\)/([\d\-]+)周/(.*)$"#,
        options: [.dotMatchesLineSeparators]
    )
    private static let weekNumberRegex = try! NSRegularExpression(
        pattern: #"\d+"#,
        options: [.dotMatchesLineSeparators]
    )

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> [NSTextCheckingResult] {
        regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
    }
    private static func capture(_ match: NSTextCheckingResult, _ group: Int, _ text: String) -> String {
        guard let range = Range(match.range(at: group), in: text) else { return "" }; return String(text[range])
    }
    private static func capture(_ match: NSTextCheckingResult, _ group: Int, _ nsText: NSString) -> String {
        guard group >= 0, group < match.numberOfRanges else { return "" }
        let range = match.range(at: group)
        guard range.location != NSNotFound,
              range.location >= 0,
              range.length >= 0,
              range.location <= nsText.length,
              range.length <= nsText.length - range.location else { return "" }
        return nsText.substring(with: range)
    }
    private static func field(_ regex: NSRegularExpression, in text: String) -> String {
        guard let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return "" }
        return capture(match, 1, text)
    }
    public static func parse(_ document: PDFGridDocument, template: Timetable, profile: TimeProfile) throws -> Timetable {
        guard document.columns.count == 7 else { throw AppFailure("无法确定 PDF 的星期列，请使用 AI 识别。") }
        let rawCharacters = document.columns.reduce(document.otherCourses.count) { $0 + $1.count }
        guard rawCharacters <= maxSourceCharacters, document.source.count <= maxSourceCharacters else {
            throw AppFailure("课表内容较长，请按页或分批导入，避免截断漏课。")
        }
        var courses: [Course] = []
        var courseIndices: [CourseKey: Int] = [:]
        for (day, raw) in document.columns.enumerated() {
            let text = raw.precomposedStringWithCompatibilityMapping.filter { !$0.isWhitespace }
            let nsText = text as NSString
            let fullRange = NSRange(location: 0, length: nsText.length)
            let anchors = anchorRegex.matches(in: text, range: fullRange)
            let allPeriodMarkers = periodMarkerRegex.matches(in: text, range: fullRange)
            guard anchors.count == allPeriodMarkers.count else { throw AppFailure("PDF 中有无法识别的周次，请使用 AI 补充核对。") }
            for (index, match) in anchors.enumerated() {
                let first = Int(capture(match, 1, nsText)) ?? 0
                let last = Int(capture(match, 2, nsText)) ?? first
                guard first >= 1, last >= first, last <= profile.periods.count else { throw AppFailure("PDF 节次超出当前设置，请先增加每日课节数。") }
                let weekText = capture(match, 3, nsText)
                let weeks = try parseWeeks(weekText, totalWeeks: template.totalWeeks)
                let start = match.range.location
                let end = index + 1 < anchors.count ? anchors[index + 1].range.location : nsText.length
                let content = nsText.substring(with: NSRange(location: start, length: end - start))
                let teaching = field(teachingFieldRegex, in: content)
                guard let suffixMatch = teachingSuffixRegex.firstMatch(in: teaching, range: NSRange(teaching.startIndex..., in: teaching)),
                      let suffix = Range(suffixMatch.range, in: teaching) else {
                    throw AppFailure("PDF 课程名称不完整，请使用 AI 识别。")
                }
                let name = String(teaching[..<suffix.lowerBound])
                let location = field(locationFieldRegex, in: content)
                let teacher = field(teacherFieldRegex, in: content).split(separator: ",").map(String.init).sorted().joined(separator: ",")
                let schedule = CourseSchedule(weekday: day + 1, periods: Array(first...last), weekPattern: weeks)
                let key = CourseKey(name: name, location: location, teacher: teacher)
                if let i = courseIndices[key] {
                    courses[i].schedules.append(schedule)
                } else {
                    courseIndices[key] = courses.count
                    courses.append(Course(name: name, location: location, teacher: teacher, color: Course.suggestedColor(for: name), schedules: [schedule]))
                }
            }
        }
        guard !courses.isEmpty else { throw AppFailure("未找到可识别的 PDF 课程。") }
        let precomposedOther = document.otherCourses.precomposedStringWithCompatibilityMapping
        let collapsedOther = otherWhitespaceRegex.stringByReplacingMatches(
            in: precomposedOther,
            range: NSRange(precomposedOther.startIndex..., in: precomposedOther),
            withTemplate: " "
        )
        let other = otherSeparatorRegex.stringByReplacingMatches(
            in: collapsedOther,
            range: NSRange(collapsedOther.startIndex..., in: collapsedOther),
            withTemplate: "$1"
        )
        let entries = other.split(separator: ";").map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        for entry in entries {
            guard let match = unscheduledEntryRegex.firstMatch(in: entry, range: NSRange(entry.startIndex..., in: entry)),
                  let matchRange = Range(match.range, in: entry) else {
                throw AppFailure("PDF 的未排课课程无法完整读取，请使用 AI 核对，避免漏课。")
            }
            let name = String(entry[..<matchRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else {
                throw AppFailure("PDF 的未排课课程无法完整读取，请使用 AI 核对，避免漏课。")
            }
            courses.append(Course(name: name, location: capture(match, 3, entry).trimmingCharacters(in: .whitespaces),
                teacher: capture(match, 1, entry), schedules: [], unscheduledWeeks: try parseWeeks(capture(match, 2, entry), totalWeeks: template.totalWeeks)))
        }
        var result = template.emptyCopy(name: "导入课表")
        result.courses = courses
        if courses.flatMap(\.schedules).contains(where: { $0.weekday >= 6 }) { result.showWeekend = true }
        try result.validate(profile: profile)
        return result
    }
    public static func parseWeeks(_ text: String, totalWeeks: Int) throws -> [Int] {
        let numbers = matches(weekNumberRegex, text).compactMap { Int(capture($0, 0, text)) }
        guard let first = numbers.first, let last = numbers.last, first >= 1, last >= first, last <= totalWeeks else {
            throw AppFailure("课表周次超出当前学期，请核对学期总周数。")
        }
        let result = Array(first...last).filter { text.contains("单") ? $0 % 2 == 1 : (text.contains("双") ? $0 % 2 == 0 : true) }
        guard !result.isEmpty else { throw AppFailure("课表周次为空。") }; return result
    }
}
