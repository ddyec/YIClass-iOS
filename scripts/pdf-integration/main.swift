import CoreGraphics
import CoreText
import Foundation
import PDFKit
import YIClassCore

let path = CommandLine.arguments[1]
guard let pdf = PDFDocument(url: URL(fileURLWithPath: path)), let grid = try PDFGridReader.read(pdf) else { fatalError("PDF columns were not detected") }
if path == "Tests/Fixtures/timetable-grid.pdf" {
    let expectedGrid = try JSONDecoder().decode(PDFGridDocument.self, from: Data(contentsOf: URL(fileURLWithPath: "Tests/Core/Fixtures/timetable-grid-columns.json")))
    if grid != expectedGrid {
        for index in 0..<min(grid.columns.count, expectedGrid.columns.count) where grid.columns[index] != expectedGrid.columns[index] {
            print("Column \(index) mismatch:\nActual:\n\(grid.columns[index])\nExpected:\n\(expectedGrid.columns[index])")
        }
        if grid.otherCourses != expectedGrid.otherCourses {
            print("otherCourses mismatch:\nActual:\n\(grid.otherCourses)\nExpected:\n\(expectedGrid.otherCourses)")
        }
        fatalError("PDFGridReader output did not match Tests/Core/Fixtures/timetable-grid-columns.json")
    }
}
let table = try PDFTimetableImporter.parse(grid, template: Timetable(), profile: .standard)
let expected = try JSONDecoder().decode([PDFExpectedRow].self, from: Data(contentsOf: URL(fileURLWithPath: "Tests/Core/Fixtures/timetable-grid-expected.json"))).sorted { $0.key < $1.key }
let actual = PDFExpectedRow.rows(table)
if actual != expected {
    for row in actual where !expected.contains(row) { print("Unexpected:", row) }
    for row in expected where !actual.contains(row) { print("Missing:", row) }
    fatalError("PDF contents did not exactly match the manually audited 26 records")
}
let scheduled = table.courses.filter { !$0.schedules.isEmpty }
let unscheduled = table.courses.filter { $0.unscheduledWeeks != nil }
let arrangements = scheduled.flatMap(\.schedules)
guard Set(scheduled.map(\.name)).count == 12, arrangements.count == 21, unscheduled.count == 5 else {
    print(grid.source)
    fatalError("Expected 12 course names, 21 arrangements, 5 unscheduled courses; got \(Set(scheduled.map(\.name)).count)/\(arrangements.count)/\(unscheduled.count)")
}
let odd = scheduled.first { $0.name == "习近平新时代中国特色社会主义思想概论" && $0.location == "未排地点" }
precondition(odd?.schedules.first?.weekday == 3)
precondition(odd?.schedules.first?.periods == [9,10])
precondition(odd?.schedules.first?.weekPattern == [5,7,9,11])
let even = scheduled.first { $0.name == "普通化学II" && $0.location == "致明楼_501" }
precondition(even?.schedules.first?.weekday == 5)
precondition(even?.schedules.first?.weekPattern == [4,6,8,10,12])
let crossPage = scheduled.first { $0.name == "新时代实践教育" && $0.location == "致明楼_2号多媒体教室" }
precondition(crossPage?.schedules.first?.weekPattern == [9])
let saturday = scheduled.filter { $0.name == "大学生职业发展与就业指导" }.flatMap(\.schedules)
precondition(saturday.count == 2)
precondition(saturday.contains { $0.periods == [1,2,3,4] && $0.weekPattern == [9] && $0.weekday == 6 })
let before = Timetable(courses: [Course(name: "原有课程", schedules: [.init(weekday: 1, periods: [1], weekPattern: [1])])])
var profile = TimeProfile.standard
try profile.moveStart(0, to: 500)
let existing = AppData(timeProfile: profile, timetables: [before], selectedID: before.id)
let imported = try TimetableTransfer.applying(ImportPreview(table: table, suggestedProfile: nil), to: existing)
precondition(imported.timeProfile == profile && imported.timetables[0] == before)
let bytes = try TimetableTransfer.encode(table: table, profile: profile)
let restored = try TimetableTransfer.decode(bytes)
precondition(restored.table.courses == table.courses)
let manifest: [String: Any] = ["scheduledCourseNames": Set(scheduled.map(\.name)).sorted(), "arrangements": arrangements.count,
                               "unscheduled": unscheduled.map(\.name).sorted(), "courseRecords": table.courses.count,
                               "crossPage": true, "oddEven": true, "customTimesPreserved": true, "existingTablePreserved": true]
let json = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted,.sortedKeys])
print(String(decoding: json, as: UTF8.self))

// Verify strict-weak-ordering line clustering in PDFGridReader.sortColumn
do {
    var jittered: [PDFGridReader.PositionedGlyph] = [
        .init(midY: 25.2, minX: 30, text: ":"),
        .init(midY: 11.8, minX: 20, text: "-"),
        .init(midY: 10.0, minX: 10, text: "1"),
        .init(midY: 24.0, minX: 10, text: "场"),
        .init(midY: 10.5, minX: 30, text: "2"),
        .init(midY: 24.6, minX: 20, text: "地"),
        .init(midY: 11.2, minX: 40, text: "周"),
        .init(midY: 25.9, minX: 40, text: "A"),
        .init(midY: 25.5, minX: 50, text: "_"),
        .init(midY: 24.2, minX: 60, text: "5"),
        .init(midY: 25.8, minX: 70, text: "."),
        .init(midY: 24.4, minX: 80, text: "1")
    ]
    PDFGridReader.sortColumn(&jittered)
    precondition(jittered.map(\.text).joined() == "1-2周场地:A_5.1", "Unexpected jittered sort order: \(jittered.map(\.text).joined())")

    var ramp = (0..<120).map { i in
        PDFGridReader.PositionedGlyph(midY: CGFloat(i) * 0.5, minX: CGFloat(120 - i), text: "\(i)")
    }
    PDFGridReader.sortColumn(&ramp)
    precondition(ramp.count == 120)
}

// Verify unrotated multi-punctuation PDF extraction and parsing (rotation == 0, larger font size)
do {
    let pdfData = NSMutableData()
    var mediaBox = CGRect(x: 0, y: 0, width: 1600, height: 600)
    guard let consumer = CGDataConsumer(data: pdfData as CFMutableData),
          let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
        fatalError("Failed to create synthetic PDF context")
    }
    context.beginPDFPage(nil)
    let headerFont = CTFontCreateWithName("PingFangSC-Regular" as CFString, 16, nil)
    let bodyFont = CTFontCreateWithName("PingFangSC-Regular" as CFString, 14, nil)
    func drawText(_ text: String, at point: CGPoint, font: CTFont) {
        let attrs = [kCTFontAttributeName: font] as CFDictionary
        guard let attrString = CFAttributedStringCreate(nil, text as CFString, attrs) else {
            fatalError("Failed to create attributed string")
        }
        let line = CTLineCreateWithAttributedString(attrString)
        context.textPosition = point
        CTLineDraw(line, context)
    }
    let weekdays = ["星期一", "星期二", "星期三", "星期四", "星期五", "星期六", "星期日"]
    for (index, label) in weekdays.enumerated() {
        drawText(label, at: CGPoint(x: 120 + index * 210, y: 540), font: headerFont)
    }
    drawText("高等数学(1-2节)", at: CGPoint(x: 50, y: 490), font: bodyFont)
    drawText("1-16周/场地:A_5.1", at: CGPoint(x: 50, y: 468), font: bodyFont)
    drawText("/教师:教师B,教师A", at: CGPoint(x: 50, y: 446), font: bodyFont)
    drawText("/教学班:高等数学-0001", at: CGPoint(x: 50, y: 424), font: bodyFont)
    context.endPDFPage()
    context.closePDF()

    guard let syntheticPDF = PDFDocument(data: pdfData as Data),
          let syntheticGrid = try PDFGridReader.read(syntheticPDF) else {
        fatalError("Failed to read unrotated synthetic PDF")
    }
    let syntheticTable = try PDFTimetableImporter.parse(syntheticGrid, template: Timetable(), profile: .standard)
    precondition(syntheticTable.courses.count == 1, "Expected 1 synthetic course, got \(syntheticTable.courses.count)")
    let course = syntheticTable.courses[0]
    precondition(course.name == "高等数学", "Unexpected course name: \(course.name)")
    precondition(course.location == "A_5.1", "Unexpected location: \(course.location)")
    precondition(course.teacher == "教师A,教师B", "Unexpected teacher: \(course.teacher)")
    precondition(course.schedules.count == 1)
    precondition(course.schedules[0].weekday == 1)
    precondition(course.schedules[0].periods == [1, 2])
    precondition(course.schedules[0].weekPattern == Array(1...16))
}

print("PASS: PDFKit extraction → column reconstruction → complete import preview → application → export/reload")
