import Foundation
import PDFKit
import YIClassCore

// PDFKit coordinates use an unrotated bottom-left origin. Keep columns across page breaks.
enum PDFGridReader {
    static func read(_ document: PDFDocument) -> PDFGridDocument? {
        guard let first = document.page(at: 0), let firstText = first.string else { return nil }
        let headerPattern = "星期[一二三四五六日天⼀⼆⽇]"
        guard let regex = try? NSRegularExpression(pattern: headerPattern) else { return nil }
        let headers = regex.matches(in: firstText, range: NSRange(firstText.startIndex..., in: firstText))
        guard headers.count == 7 else { return nil }
        let boxes = headers.compactMap { first.selection(for: $0.range).map { canonical($0.bounds(for: first), page: first) } }
        guard let layout = PDFGridLayout(headerBoxes: boxes.map { PDFGridHeaderBox(midX: Double($0.midX), maxY: Double($0.maxY)) }) else { return nil }
        var columns = Array(repeating: "", count: PDFGridLayout.columnCount)
        var other = ""
        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex), let text = page.string else { return nil }
            let source = text as NSString
            let otherRange = source.range(of: "其他课程")
            var bottom = Double.greatestFiniteMagnitude
            if otherRange.location != NSNotFound, let selection = page.selection(for: otherRange) {
                let otherMinY = Double(canonical(selection.bounds(for: page), page: page).minY) - 1
                if otherMinY.isFinite { bottom = otherMinY }
                other += source.substring(from: otherRange.location + otherRange.length)
                    .components(separatedBy: "打印时间").first ?? ""
            }
            let top = pageIndex == 0 ? layout.headerMaxY : -Double.greatestFiniteMagnitude
            var characters: [(Int, CGFloat, CGFloat, String)] = []
            source.enumerateSubstrings(in: NSRange(location: 0, length: source.length), options: .byComposedCharacterSequences) { value, range, _, _ in
                guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      let selection = page.selection(for: range) else { return }
                let rect = canonical(selection.bounds(for: page), page: page)
                let midX = Double(rect.midX)
                let midY = Double(rect.midY)
                let minX = Double(rect.minX)
                guard midX.isFinite, midY.isFinite, minX.isFinite,
                      midY > top, midY < bottom,
                      let column = layout.columnIndex(forMidX: midX) else { return }
                characters.append((column, rect.midY, rect.minX, value))
            }
            for column in 0..<PDFGridLayout.columnCount {
                let ordered = characters.filter { $0.0 == column }.sorted { a, b in abs(a.1 - b.1) > 2 ? a.1 < b.1 : a.2 < b.2 }
                columns[column] += ordered.map { $0.3 }.joined() + "\n"
            }
        }
        // The footer legend follows the semicolon-terminated list and is not a course.
        if let last = other.lastIndex(of: ";") { other = String(other[...last]) }
        other = other.trimmingCharacters(in: CharacterSet(charactersIn: "：: \n"))
        return PDFGridDocument(columns: columns, otherCourses: other)
    }
    private static func canonical(_ rect: CGRect, page: PDFPage) -> CGRect {
        let box = page.bounds(for: .mediaBox)
        switch (page.rotation % 360 + 360) % 360 {
        case 90: return CGRect(x: rect.minY - box.minY, y: rect.minX - box.minX, width: rect.height, height: rect.width)
        case 180: return CGRect(x: box.maxX - rect.maxX, y: rect.minY - box.minY, width: rect.width, height: rect.height)
        case 270: return CGRect(x: box.maxY - rect.maxY, y: box.maxX - rect.maxX, width: rect.height, height: rect.width)
        default: return CGRect(x: rect.minX - box.minX, y: box.maxY - rect.maxY, width: rect.width, height: rect.height)
        }
    }
}
