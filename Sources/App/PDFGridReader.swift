import Foundation
import PDFKit
import YIClassCore

// PDFKit coordinates use an unrotated bottom-left origin. Keep columns across page breaks.
enum PDFGridReader {
    private static let headerRegex = try! NSRegularExpression(pattern: "星期[一二三四五六日天⼀⼆⽇]")
    private static let whitespaceAndNewlines = CharacterSet.whitespacesAndNewlines

    static func read(_ document: PDFDocument) -> PDFGridDocument? {
        guard let first = document.page(at: 0), let firstText = first.string else { return nil }
        let headers = headerRegex.matches(in: firstText, range: NSRange(firstText.startIndex..., in: firstText))
        guard headers.count == 7 else { return nil }
        let firstMediaBox = first.bounds(for: .mediaBox)
        let firstRotation = normalizedRotation(first.rotation)
        let boxes = headers.compactMap {
            first.selection(for: $0.range).map { canonical($0.bounds(for: first), mediaBox: firstMediaBox, rotation: firstRotation) }
        }.sorted { $0.midX < $1.midX }
        guard boxes.count == 7 else { return nil }
        let spacing = (boxes[6].midX - boxes[0].midX) / 6
        let left = boxes[0].midX - spacing / 2
        let firstPageTop = boxes.map(\.maxY).max()!
        var columns = Array(repeating: "", count: 7)
        var other = ""
        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex), let text = page.string else { return nil }
            let mediaBox = page.bounds(for: .mediaBox)
            let rotation = normalizedRotation(page.rotation)
            let source = text as NSString
            let otherRange = source.range(of: "其他课程")
            var bottom = Double.greatestFiniteMagnitude
            if otherRange.location != NSNotFound, let selection = page.selection(for: otherRange) {
                bottom = canonical(selection.bounds(for: page), mediaBox: mediaBox, rotation: rotation).minY - 1
                other += source.substring(from: otherRange.location + otherRange.length)
                    .components(separatedBy: "打印时间").first ?? ""
            }
            let top = pageIndex == 0 ? firstPageTop : -Double.greatestFiniteMagnitude
            var buckets: [[PositionedGlyph]] = Array(repeating: [], count: 7)
            source.enumerateSubstrings(in: NSRange(location: 0, length: source.length), options: .byComposedCharacterSequences) { value, range, _, _ in
                guard let value,
                      value.unicodeScalars.contains(where: { !whitespaceAndNewlines.contains($0) }),
                      let selection = page.selection(for: range) else { return }
                let rect = canonical(selection.bounds(for: page), mediaBox: mediaBox, rotation: rotation)
                guard rect.midY > top, rect.midY < bottom, rect.midX.isFinite, rect.minX.isFinite else { return }
                let column = Int(floor((rect.midX - left) / spacing))
                guard (0..<7).contains(column) else { return }
                buckets[column].append(PositionedGlyph(midY: rect.midY, minX: rect.minX, text: value))
            }
            for column in 0..<7 {
                sortColumn(&buckets[column])
                for item in buckets[column] {
                    columns[column].append(item.text)
                }
                columns[column].append("\n")
            }
        }
        // The footer legend follows the semicolon-terminated list and is not a course.
        if let last = other.lastIndex(of: ";") { other = String(other[...last]) }
        other = other.trimmingCharacters(in: CharacterSet(charactersIn: "：: \n"))
        return PDFGridDocument(columns: columns, otherCourses: other)
    }

    struct PositionedGlyph {
        let midY: CGFloat
        let minX: CGFloat
        let text: String
    }

    static func sortColumn(_ items: inout [PositionedGlyph], lineTolerance: CGFloat = 2) {
        guard items.count > 1 else { return }
        items.sort { a, b in
            if a.midY != b.midY { return a.midY < b.midY }
            return a.minX < b.minX
        }
        var lineStart = 0
        while lineStart < items.count {
            let anchorY = items[lineStart].midY
            var lineEnd = lineStart + 1
            while lineEnd < items.count && items[lineEnd].midY - anchorY <= lineTolerance {
                lineEnd += 1
            }
            if lineEnd - lineStart > 1 {
                items[lineStart..<lineEnd].sort { a, b in
                    if a.minX != b.minX { return a.minX < b.minX }
                    return a.midY < b.midY
                }
            }
            lineStart = lineEnd
        }
    }

    private static func normalizedRotation(_ rotation: Int) -> Int {
        (rotation % 360 + 360) % 360
    }

    private static func canonical(_ rect: CGRect, mediaBox box: CGRect, rotation: Int) -> CGRect {
        switch rotation {
        case 90: return CGRect(x: rect.minY - box.minY, y: rect.minX - box.minX, width: rect.height, height: rect.width)
        case 180: return CGRect(x: box.maxX - rect.maxX, y: rect.minY - box.minY, width: rect.width, height: rect.height)
        case 270: return CGRect(x: box.maxY - rect.maxY, y: box.maxX - rect.maxX, width: rect.height, height: rect.width)
        default: return CGRect(x: rect.minX - box.minX, y: box.maxY - rect.maxY, width: rect.width, height: rect.height)
        }
    }
}
