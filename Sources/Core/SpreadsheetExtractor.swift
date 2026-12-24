import Foundation
#if canImport(Compression)
import Compression
#endif
#if canImport(CoreFoundation)
import CoreFoundation
#endif

/// Lossless, dependency-free extractor for common timetable spreadsheets (.xlsx, HTML/XML .xls, .csv, .tsv)
/// so tabular data reaches the AI assistant intact without PDF layout clipping.
public enum SpreadsheetExtractor {
    public static let maxOutputCharacters = 100_000
    private static let maxZipEntries = 256
    private static let maxZipEntryBytes = 8_000_000
    private static let maxTotalUncompressedBytes = 16_000_000
    private static let maxColumnCount = 64

    /// Decodes UTF-8 (with optional BOM), UTF-16, or GB18030 text.
    public static func decodeText(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        var bytes = data
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            bytes.removeFirst(3)
        }
        if let utf8 = String(data: bytes, encoding: .utf8) {
            return utf8
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        #if canImport(CoreFoundation)
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        if let gbk = String(data: data, encoding: gb18030) {
            return gbk
        }
        #endif
        return nil
    }

    /// Attempts to extract structured tabular text from .xlsx, HTML/SpreadsheetML .xls, .csv, or .tsv data.
    /// Returns `nil` when the payload is not a supported spreadsheet format (e.g., legacy binary OLE2 .xls or .numbers).
    public static func extract(_ data: Data, filename: String = "") -> String? {
        guard !data.isEmpty else { return nil }
        let ext = (filename as NSString).pathExtension.lowercased()

        // 1. OOXML .xlsx (ZIP archive)
        if data.starts(with: [0x50, 0x4B, 0x03, 0x04]) {
            if let extracted = extractXLSX(data) {
                return truncate(extracted)
            }
            return nil
        }

        // Reject legacy binary OLE2 .xls (let caller hand raw file to AI)
        if data.starts(with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) {
            return nil
        }

        guard let text = decodeText(data) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let loweredPrefix = String(trimmed.prefix(4096)).lowercased()

        // 2. Excel 2003 SpreadsheetML XML (.xls / .xml exported by many school portals)
        if loweredPrefix.contains("<workbook") && (loweredPrefix.contains("<worksheet") || loweredPrefix.contains("<row")) {
            if let extracted = extractSpreadsheetML(data) {
                return truncate(extracted)
            }
        }

        // 3. HTML table (many Chinese university portal .xls exports are HTML tables)
        if loweredPrefix.contains("<table") || loweredPrefix.contains("<html") || loweredPrefix.contains("<tr") {
            if let extracted = extractHTMLTable(trimmed) {
                return truncate(extracted)
            }
        }

        // 4. CSV / TSV
        if ext == "csv" || ext == "tsv" {
            let delimiter: Character = ext == "tsv" ? "\t" : detectDelimiter(in: trimmed)
            if let extracted = extractDelimited(trimmed, delimiter: delimiter) {
                return truncate(extracted)
            }
        }

        return nil
    }

    private static func truncate(_ text: String) -> String {
        guard text.count > maxOutputCharacters else { return text }
        return String(text.prefix(maxOutputCharacters))
    }

    private static func columnLabel(for index: Int) -> String {
        var n = index + 1
        var chars: [Character] = []
        while n > 0 {
            let rem = (n - 1) % 26
            chars.append(Character(UnicodeScalar(65 + rem)!))
            n = (n - 1) / 26
        }
        return String(chars.reversed())
    }

    private static func columnIndex(fromCellRef ref: String) -> Int? {
        var index = 0
        var sawLetter = false
        for scalar in ref.unicodeScalars {
            let v = scalar.value
            if v >= 65 && v <= 90 { // A-Z
                sawLetter = true
                index = index * 26 + Int(v - 64)
            } else if v >= 97 && v <= 122 { // a-z
                sawLetter = true
                index = index * 26 + Int(v - 96)
            } else {
                break
            }
            if index > maxColumnCount { return nil }
        }
        return sawLetter ? (index - 1) : nil
    }

    private static func cleanCellValue(_ raw: String) -> String {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return lines.joined(separator: " / ")
    }

    private static func formatSheet(name: String?, rows: [(rowNumber: Int, cells: [(column: Int, value: String)])]) -> String? {
        var lines: [String] = []
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            lines.append("[工作表: \(name)]")
        }
        for row in rows {
            let renderedCells = row.cells
                .sorted { $0.column < $1.column }
                .compactMap { cell -> String? in
                    let cleaned = cleanCellValue(cell.value)
                    guard !cleaned.isEmpty else { return nil }
                    return "\(columnLabel(for: cell.column))=\(cleaned)"
                }
            if !renderedCells.isEmpty {
                lines.append("行\(row.rowNumber): " + renderedCells.joined(separator: " | "))
            }
        }
        guard lines.count > (name == nil ? 0 : 1) else { return nil }
        return lines.joined(separator: "\n")
    }

    // MARK: - XLSX (ZIP + OOXML)

    private struct ZipEntry {
        let name: String
        let compressionMethod: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private static func extractXLSX(_ data: Data) -> String? {
        guard let entries = parseZipCentralDirectory(data) else { return nil }
        var totalInflated = 0
        func readEntry(_ name: String) -> Data? {
            guard let entry = entries[name] ?? entries[name.lowercased()] else { return nil }
            guard let bytes = extractZipEntry(entry, from: data) else { return nil }
            totalInflated += bytes.count
            guard totalInflated <= maxTotalUncompressedBytes else { return nil }
            return bytes
        }

        let sharedStrings: [String]
        if let sstData = readEntry("xl/sharedStrings.xml") {
            sharedStrings = parseSharedStrings(sstData)
        } else {
            sharedStrings = []
        }

        let sheets = resolveSheetOrder(entries: entries, readEntry: readEntry)
        guard !sheets.isEmpty else { return nil }

        var outputSections: [String] = []
        for sheet in sheets {
            guard let sheetData = readEntry(sheet.path) else { continue }
            let rows = parseWorksheet(sheetData, sharedStrings: sharedStrings)
            if let formatted = formatSheet(name: sheet.name, rows: rows) {
                outputSections.append(formatted)
            }
        }
        guard !outputSections.isEmpty else { return nil }
        return outputSections.joined(separator: "\n\n")
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count else { return nil }
        return UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func parseZipCentralDirectory(_ data: Data) -> [String: ZipEntry]? {
        guard data.count >= 22 else { return nil }
        // Locate End of Central Directory record (PK\x05\x06) within the last 65KB
        let searchStart = max(0, data.count - 65_557)
        var eocdOffset: Int?
        var pos = data.count - 22
        while pos >= searchStart {
            if data[pos] == 0x50 && data[pos + 1] == 0x4B && data[pos + 2] == 0x05 && data[pos + 3] == 0x06 {
                eocdOffset = pos
                break
            }
            pos -= 1
        }
        guard let eocd = eocdOffset,
              let totalEntries = readUInt16LE(data, at: eocd + 10).map(Int.init),
              let cdSize = readUInt32LE(data, at: eocd + 12).map(Int.init),
              let cdOffset = readUInt32LE(data, at: eocd + 16).map(Int.init),
              totalEntries > 0, totalEntries <= maxZipEntries,
              cdOffset >= 0, cdSize >= 0, cdOffset + cdSize <= data.count else {
            return nil
        }

        var result: [String: ZipEntry] = [:]
        var cursor = cdOffset
        let cdEnd = cdOffset + cdSize
        for _ in 0..<totalEntries {
            guard cursor + 46 <= cdEnd,
                  data[cursor] == 0x50, data[cursor + 1] == 0x4B,
                  data[cursor + 2] == 0x01, data[cursor + 3] == 0x02,
                  let method = readUInt16LE(data, at: cursor + 10),
                  let compSize = readUInt32LE(data, at: cursor + 20).map(Int.init),
                  let uncompSize = readUInt32LE(data, at: cursor + 24).map(Int.init),
                  let nameLen = readUInt16LE(data, at: cursor + 28).map(Int.init),
                  let extraLen = readUInt16LE(data, at: cursor + 30).map(Int.init),
                  let commentLen = readUInt16LE(data, at: cursor + 32).map(Int.init),
                  let localOffset = readUInt32LE(data, at: cursor + 42).map(Int.init),
                  cursor + 46 + nameLen + extraLen + commentLen <= cdEnd else {
                return nil
            }
            let nameData = data[(cursor + 46)..<(cursor + 46 + nameLen)]
            if let name = String(data: nameData, encoding: .utf8) {
                let entry = ZipEntry(
                    name: name,
                    compressionMethod: method,
                    compressedSize: compSize,
                    uncompressedSize: uncompSize,
                    localHeaderOffset: localOffset
                )
                result[name] = entry
                result[name.lowercased()] = entry
            }
            cursor += 46 + nameLen + extraLen + commentLen
        }
        return result
    }

    private static func extractZipEntry(_ entry: ZipEntry, from data: Data) -> Data? {
        guard entry.uncompressedSize >= 0, entry.uncompressedSize <= maxZipEntryBytes,
              entry.compressedSize >= 0, entry.localHeaderOffset >= 0,
              entry.localHeaderOffset + 30 <= data.count,
              data[entry.localHeaderOffset] == 0x50,
              data[entry.localHeaderOffset + 1] == 0x4B,
              data[entry.localHeaderOffset + 2] == 0x03,
              data[entry.localHeaderOffset + 3] == 0x04,
              let localNameLen = readUInt16LE(data, at: entry.localHeaderOffset + 26).map(Int.init),
              let localExtraLen = readUInt16LE(data, at: entry.localHeaderOffset + 28).map(Int.init) else {
            return nil
        }
        let payloadStart = entry.localHeaderOffset + 30 + localNameLen + localExtraLen
        let payloadEnd = payloadStart + entry.compressedSize
        guard payloadStart >= 0, payloadEnd <= data.count else { return nil }
        let compressed = data[payloadStart..<payloadEnd]

        if entry.compressionMethod == 0 {
            guard compressed.count <= maxZipEntryBytes else { return nil }
            return Data(compressed)
        }
        guard entry.compressionMethod == 8 else { return nil }
        if entry.uncompressedSize == 0 && compressed.isEmpty { return Data() }

        #if canImport(Compression)
        let targetCapacity = max(entry.uncompressedSize, 1) + 1
        guard targetCapacity <= maxZipEntryBytes + 1 else { return nil }
        var output = Data(count: targetCapacity)
        let decodedCount = output.withUnsafeMutableBytes { dstRaw -> Int in
            guard let dst = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compressed.withUnsafeBytes { srcRaw -> Int in
                guard let src = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dst, targetCapacity, src, compressed.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard decodedCount > 0, decodedCount <= maxZipEntryBytes, decodedCount < targetCapacity else {
            return nil
        }
        output.count = decodedCount
        return output
        #else
        return nil
        #endif
    }

    private static func resolveSheetOrder(
        entries: [String: ZipEntry],
        readEntry: (String) -> Data?
    ) -> [(name: String, path: String)] {
        if let workbookData = readEntry("xl/workbook.xml"),
           let relsData = readEntry("xl/_rels/workbook.xml.rels") {
            let relMap = parseWorkbookRelationships(relsData)
            let workbookSheets = parseWorkbookSheets(workbookData)
            var resolved: [(name: String, path: String)] = []
            for sheet in workbookSheets {
                guard let target = relMap[sheet.relID] else { continue }
                let normalized = target.hasPrefix("/")
                    ? String(target.dropFirst())
                    : (target.hasPrefix("xl/") ? target : "xl/\(target)")
                resolved.append((sheet.name, normalized))
            }
            if !resolved.isEmpty { return resolved }
        }

        // Fallback: enumerate xl/worksheets/sheet*.xml in natural order
        let uniqueNames = Set(entries.values.map(\.name))
        let sheetPaths = uniqueNames
            .filter { let l = $0.lowercased(); return l.hasPrefix("xl/worksheets/sheet") && l.hasSuffix(".xml") }
            .sorted { lhs, rhs in
                lhs.localizedStandardCompare(rhs) == .orderedAscending
            }
        return sheetPaths.enumerated().map { index, path in ("Sheet\(index + 1)", path) }
    }

    private static func parseSharedStrings(_ data: Data) -> [String] {
        final class Delegate: NSObject, XMLParserDelegate {
            var strings: [String] = []
            var inSI = false
            var inText = false
            var current = ""

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                if local == "si" { inSI = true; current = "" }
                else if inSI && local == "t" { inText = true }
            }
            func parser(_ parser: XMLParser, foundCharacters string: String) {
                if inText { current += string }
            }
            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                if local == "t" { inText = false }
                else if local == "si" {
                    strings.append(current)
                    inSI = false
                }
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.strings
    }

    private static func parseWorkbookRelationships(_ data: Data) -> [String: String] {
        final class Delegate: NSObject, XMLParserDelegate {
            var map: [String: String] = [:]
            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                if local == "Relationship", let id = attributes["Id"], let target = attributes["Target"] {
                    map[id] = target
                }
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.map
    }

    private static func parseWorkbookSheets(_ data: Data) -> [(name: String, relID: String)] {
        final class Delegate: NSObject, XMLParserDelegate {
            var sheets: [(name: String, relID: String)] = []
            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                if local == "sheet",
                   let name = attributes["name"],
                   let relID = attributes["r:id"] ?? attributes["id"] {
                    sheets.append((name, relID))
                }
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.sheets
    }

    private static func parseWorksheet(_ data: Data, sharedStrings: [String]) -> [(rowNumber: Int, cells: [(column: Int, value: String)])] {
        final class Delegate: NSObject, XMLParserDelegate {
            let sharedStrings: [String]
            var rows: [(rowNumber: Int, cells: [(column: Int, value: String)])] = []
            var currentRowNumber = 0
            var currentRowCells: [(column: Int, value: String)] = []
            var nextColumn = 0
            var inCell = false
            var cellColumn = 0
            var cellType = ""
            var capturingValue = false
            var valueBuffer = ""

            init(sharedStrings: [String]) { self.sharedStrings = sharedStrings }

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                switch local {
                case "row":
                    currentRowNumber = attributes["r"].flatMap(Int.init) ?? (currentRowNumber + 1)
                    currentRowCells = []
                    nextColumn = 0
                case "c":
                    inCell = true
                    cellType = attributes["t"] ?? ""
                    if let ref = attributes["r"], let col = SpreadsheetExtractor.columnIndex(fromCellRef: ref) {
                        cellColumn = col
                        nextColumn = col + 1
                    } else {
                        cellColumn = nextColumn
                        nextColumn += 1
                    }
                    valueBuffer = ""
                case "v", "t":
                    if inCell { capturingValue = true }
                default:
                    break
                }
            }

            func parser(_ parser: XMLParser, foundCharacters string: String) {
                if capturingValue { valueBuffer += string }
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                switch local {
                case "v", "t":
                    capturingValue = false
                case "c":
                    inCell = false
                    let resolved: String
                    if cellType == "s", let idx = Int(valueBuffer.trimmingCharacters(in: .whitespacesAndNewlines)),
                       idx >= 0, idx < sharedStrings.count {
                        resolved = sharedStrings[idx]
                    } else if cellType == "b" {
                        resolved = valueBuffer.trimmingCharacters(in: .whitespacesAndNewlines) == "1" ? "TRUE" : "FALSE"
                    } else {
                        resolved = valueBuffer
                    }
                    if !resolved.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        currentRowCells.append((cellColumn, resolved))
                    }
                    valueBuffer = ""
                case "row":
                    if !currentRowCells.isEmpty {
                        rows.append((currentRowNumber, currentRowCells))
                    }
                default:
                    break
                }
            }
        }
        let delegate = Delegate(sharedStrings: sharedStrings)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.rows
    }

    // MARK: - SpreadsheetML XML (.xls / .xml)

    private static func extractSpreadsheetML(_ data: Data) -> String? {
        final class Delegate: NSObject, XMLParserDelegate {
            var sheets: [(name: String?, rows: [(rowNumber: Int, cells: [(column: Int, value: String)])])] = []
            var currentSheetName: String?
            var currentRows: [(rowNumber: Int, cells: [(column: Int, value: String)])] = []
            var currentRowNumber = 0
            var currentRowCells: [(column: Int, value: String)] = []
            var nextColumn = 0
            var currentColumn = 0
            var inData = false
            var buffer = ""

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                switch local {
                case "Worksheet":
                    currentSheetName = attributes["ss:Name"] ?? attributes["Name"]
                    currentRows = []
                    currentRowNumber = 0
                case "Row":
                    if let idx = (attributes["ss:Index"] ?? attributes["Index"]).flatMap(Int.init) {
                        currentRowNumber = idx
                    } else {
                        currentRowNumber += 1
                    }
                    currentRowCells = []
                    nextColumn = 0
                case "Cell":
                    if let idx = (attributes["ss:Index"] ?? attributes["Index"]).flatMap(Int.init), idx >= 1 {
                        currentColumn = idx - 1
                        nextColumn = idx
                    } else {
                        currentColumn = nextColumn
                        nextColumn += 1
                    }
                    buffer = ""
                case "Data":
                    inData = true
                    buffer = ""
                default:
                    break
                }
            }

            func parser(_ parser: XMLParser, foundCharacters string: String) {
                if inData { buffer += string }
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                switch local {
                case "Data":
                    inData = false
                    if !buffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        currentRowCells.append((currentColumn, buffer))
                    }
                case "Row":
                    if !currentRowCells.isEmpty {
                        currentRows.append((currentRowNumber, currentRowCells))
                    }
                case "Worksheet":
                    if !currentRows.isEmpty {
                        sheets.append((currentSheetName, currentRows))
                    }
                default:
                    break
                }
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() else { return nil }
        let sections = delegate.sheets.compactMap { formatSheet(name: $0.name, rows: $0.rows) }
        guard !sections.isEmpty else { return nil }
        return sections.joined(separator: "\n\n")
    }

    // MARK: - HTML Tables (portal-exported .xls / .html)

    private static let rowRegex = try! NSRegularExpression(pattern: #"<tr\b[^>]*>(.*?)</tr>"#, options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static let cellRegex = try! NSRegularExpression(pattern: #"<t[dh]\b[^>]*>(.*?)</t[dh]>"#, options: [.caseInsensitive, .dotMatchesLineSeparators])
    private static let brRegex = try! NSRegularExpression(pattern: #"<br\s*/?>"#, options: [.caseInsensitive])
    private static let tagRegex = try! NSRegularExpression(pattern: #"<[^>]+>"#, options: [.dotMatchesLineSeparators])

    private static func extractHTMLTable(_ html: String) -> String? {
        let ns = html as NSString
        let rowMatches = rowRegex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        guard !rowMatches.isEmpty else { return nil }

        var rows: [(rowNumber: Int, cells: [(column: Int, value: String)])] = []
        for (rowIdx, rowMatch) in rowMatches.enumerated() {
            let rowContent = ns.substring(with: rowMatch.range(at: 1))
            let rowNS = rowContent as NSString
            let cellMatches = cellRegex.matches(in: rowContent, range: NSRange(location: 0, length: rowNS.length))
            var cells: [(column: Int, value: String)] = []
            for (colIdx, cellMatch) in cellMatches.enumerated() {
                var raw = rowNS.substring(with: cellMatch.range(at: 1))
                raw = brRegex.stringByReplacingMatches(in: raw, range: NSRange(location: 0, length: (raw as NSString).length), withTemplate: "\n")
                raw = tagRegex.stringByReplacingMatches(in: raw, range: NSRange(location: 0, length: (raw as NSString).length), withTemplate: "")
                let decoded = decodeHTMLEntities(raw)
                if !decoded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    cells.append((colIdx, decoded))
                }
            }
            if !cells.isEmpty {
                rows.append((rowIdx + 1, cells))
            }
        }
        return formatSheet(name: nil, rows: rows)
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        var result = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
        // Decode numeric entities &#123; / &#x1A;
        guard result.contains("&#") else { return result }
        let regex = try! NSRegularExpression(pattern: #"&#(?:x([0-9a-fA-F]+)|(\d+));"#)
        let ns = result as NSString
        let matches = regex.matches(in: result, range: NSRange(location: 0, length: ns.length))
        for match in matches.reversed() {
            let codePoint: UInt32?
            if match.range(at: 1).location != NSNotFound {
                codePoint = UInt32(ns.substring(with: match.range(at: 1)), radix: 16)
            } else if match.range(at: 2).location != NSNotFound {
                codePoint = UInt32(ns.substring(with: match.range(at: 2)), radix: 10)
            } else {
                codePoint = nil
            }
            if let cp = codePoint, let scalar = UnicodeScalar(cp), let range = Range(match.range, in: result) {
                result.replaceSubrange(range, with: String(scalar))
            }
        }
        return result
    }

    // MARK: - CSV / TSV

    private static func detectDelimiter(in text: String) -> Character {
        let sample = String(text.prefix(2048))
        let tabs = sample.filter { $0 == "\t" }.count
        let commas = sample.filter { $0 == "," }.count
        return tabs > commas ? "\t" : ","
    }

    private static func extractDelimited(_ text: String, delimiter: Character) -> String? {
        var rows: [(rowNumber: Int, cells: [(column: Int, value: String)])] = []
        var currentRow: [String] = []
        var currentField = ""
        var inQuotes = false
        var rowNumber = 1

        var i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if inQuotes {
                if ch == "\"" {
                    let next = text.index(after: i)
                    if next < text.endIndex && text[next] == "\"" {
                        currentField.append("\"")
                        i = next
                    } else {
                        inQuotes = false
                    }
                } else {
                    currentField.append(ch)
                }
            } else {
                if ch == "\"" && currentField.isEmpty {
                    inQuotes = true
                } else if ch == delimiter {
                    currentRow.append(currentField)
                    currentField = ""
                } else if ch == "\r" || ch == "\n" {
                    if ch == "\r" {
                        let next = text.index(after: i)
                        if next < text.endIndex && text[next] == "\n" {
                            i = next
                        }
                    }
                    currentRow.append(currentField)
                    currentField = ""
                    let indexed = currentRow.enumerated().compactMap { idx, val -> (Int, String)? in
                        val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : (idx, val)
                    }
                    if !indexed.isEmpty {
                        rows.append((rowNumber, indexed))
                    }
                    rowNumber += 1
                    currentRow = []
                } else {
                    currentField.append(ch)
                }
            }
            i = text.index(after: i)
        }
        if !currentField.isEmpty || !currentRow.isEmpty {
            currentRow.append(currentField)
            let indexed = currentRow.enumerated().compactMap { idx, val -> (Int, String)? in
                val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : (idx, val)
            }
            if !indexed.isEmpty {
                rows.append((rowNumber, indexed))
            }
        }
        return formatSheet(name: nil, rows: rows)
    }
}
