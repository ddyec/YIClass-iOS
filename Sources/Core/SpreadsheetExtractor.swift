import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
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
    static let maxSheetsPerWorkbook = 32
    static let maxRowsPerSheet = 2_000
    static let maxCellsPerSheet = 10_000
    static let maxCellCharacters = 4_096
    static let maxSharedStrings = 50_000
    private static let maxZipEntries = 256
    private static let maxZipEntryBytes = 8_000_000
    private static let maxTotalUncompressedBytes = 16_000_000
    private static let maxColumnCount = 64
    private static let maxRowCount = 1_048_576
    private static let maxHTMLInputBytes = 2_000_000
    private static let maxHTMLRows = 2_000
    private static let maxHTMLCellsPerRow = maxColumnCount
    private static let maxHTMLCellBytes = 65_536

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

    /// Decodes at most `maxBytes` from the start of `data` using UTF-8, UTF-16 (with BOM), or GB18030,
    /// trimming incomplete trailing multi-byte sequences at the cut boundary without decoding the full buffer.
    public static func decodeTextPrefix(_ data: Data, maxBytes: Int) -> String? {
        guard !data.isEmpty, maxBytes > 0 else { return nil }

        // 1. UTF-8 (with optional BOM)
        let hasUTF8BOM = data.starts(with: [0xEF, 0xBB, 0xBF])
        let utf8Payload = hasUTF8BOM ? data.dropFirst(3) : data[...]
        if !utf8Payload.isEmpty {
            let truncated = utf8Payload.count > maxBytes
            let slice = Data(utf8Payload.prefix(maxBytes))
            let maxTrim = truncated ? min(3, slice.count - 1) : 0
            for trim in 0...maxTrim {
                let candidate = trim == 0 ? slice : slice.dropLast(trim)
                if let utf8 = String(data: candidate, encoding: .utf8) {
                    return utf8
                }
            }
        } else if hasUTF8BOM {
            return ""
        }

        // 2. UTF-16 (requires BOM so binary/GB18030 prefixes and <= maxBytes vs > maxBytes behave consistently)
        let hasUTF16BOM = data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
        if hasUTF16BOM {
            let truncated = data.count > maxBytes
            let evenLength = min(data.count, maxBytes) & ~1
            if evenLength >= 2 {
                let candidate = Data(data.prefix(evenLength))
                if let utf16 = String(data: candidate, encoding: .utf16) {
                    return utf16
                }
                if truncated, evenLength >= 4,
                   let utf16 = String(data: Data(candidate.dropLast(2)), encoding: .utf16) {
                    return utf16
                }
            }
        }

        // 3. GB18030 (Darwin / CoreFoundation)
        #if canImport(CoreFoundation)
        let gb18030 = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            )
        )
        let truncated = data.count > maxBytes
        let gbkSlice = Data(data.prefix(maxBytes))
        let maxTrim = truncated ? min(3, gbkSlice.count - 1) : 0
        for trim in 0...maxTrim {
            let candidate = trim == 0 ? gbkSlice : gbkSlice.dropLast(trim)
            if let gbk = String(data: candidate, encoding: gb18030) {
                return gbk
            }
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

        // 2. Legacy binary OLE2 .xls (BIFF8 / BIFF5)
        if data.starts(with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]) {
            if let extracted = extractBinaryXLS(data) {
                return truncate(extracted)
            }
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

    private static func columnLabel(for index: Int) -> String? {
        guard index >= 0 && index < maxColumnCount else { return nil }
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

    private static func truncateCell(_ raw: String, limit: Int = maxCellCharacters) -> String {
        guard limit > 0 else { return "" }
        if raw.utf8.count <= limit { return raw }
        return String(raw.prefix(limit))
    }

    private static func cleanCellValue(_ raw: String, maxCharacters: Int = maxCellCharacters) -> String {
        guard maxCharacters > 0 else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let boundedRaw = truncateCell(trimmed, limit: max(maxCharacters, maxCellCharacters))
        let normalized = boundedRaw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let joined = lines.joined(separator: " / ")
        return truncateCell(joined, limit: maxCharacters)
    }

    private static func formatSheet(
        name: String?,
        rows: [(rowNumber: Int, cells: [(column: Int, value: String)])],
        remainingBudget: inout Int
    ) -> String? {
        guard remainingBudget > 0 else { return nil }
        var localBudget = remainingBudget
        var lines: [String] = []
        var hasHeader = false
        if let name {
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedName.isEmpty {
                let boundedName = truncateCell(trimmedName, limit: maxCellCharacters)
                let header = "[工作表: \(boundedName)]"
                let headerCount = header.count
                guard headerCount < localBudget else { return nil }
                lines.append(header)
                localBudget -= headerCount
                hasHeader = true
            }
        }

        var processedRows = 0
        var processedCells = 0
        for row in rows {
            guard localBudget > 0,
                  processedRows < maxRowsPerSheet,
                  processedCells < maxCellsPerSheet else { break }

            let newlineCost = lines.isEmpty ? 0 : 1
            let rowPrefix = "行\(row.rowNumber): "
            let rowOverhead = newlineCost + rowPrefix.count
            guard localBudget > rowOverhead else { break }

            var rowBudget = localBudget - rowOverhead
            var renderedCells: [String] = []
            for cell in row.cells.sorted(by: { $0.column < $1.column }) {
                guard processedCells < maxCellsPerSheet else { break }
                guard let label = columnLabel(for: cell.column) else { continue }
                let sepCost = renderedCells.isEmpty ? 0 : 3
                let labelPrefix = "\(label)="
                let availableForValue = rowBudget - sepCost - labelPrefix.count
                guard availableForValue > 0 else { break }

                let cleaned = cleanCellValue(cell.value, maxCharacters: min(maxCellCharacters, availableForValue))
                guard !cleaned.isEmpty else { continue }

                let cellText = labelPrefix + cleaned
                renderedCells.append(cellText)
                processedCells += 1
                rowBudget -= (sepCost + cellText.count)
                if rowBudget <= 0 { break }
            }

            if !renderedCells.isEmpty {
                let line = rowPrefix + renderedCells.joined(separator: " | ")
                lines.append(line)
                localBudget -= (newlineCost + line.count)
                processedRows += 1
            }
        }

        guard lines.count > (hasHeader ? 1 : 0) else { return nil }
        remainingBudget = max(0, localBudget)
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
        var remainingBudget = maxOutputCharacters
        for sheet in sheets {
            guard remainingBudget > 0 else { break }
            let separatorCost = outputSections.isEmpty ? 0 : 2
            guard remainingBudget > separatorCost else { break }
            guard let sheetData = readEntry(sheet.path) else { continue }
            var sheetBudget = remainingBudget - separatorCost
            let rows = parseWorksheet(sheetData, sharedStrings: sharedStrings, characterBudget: sheetBudget)
            if let formatted = formatSheet(name: sheet.name, rows: rows, remainingBudget: &sheetBudget) {
                outputSections.append(formatted)
                remainingBudget = sheetBudget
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
            var seenPaths = Set<String>()
            for sheet in workbookSheets {
                guard resolved.count < maxSheetsPerWorkbook else { break }
                guard let target = relMap[sheet.relID] else { continue }
                let normalized = target.hasPrefix("/")
                    ? String(target.dropFirst())
                    : (target.hasPrefix("xl/") ? target : "xl/\(target)")
                let canonical = normalized.lowercased()
                guard seenPaths.insert(canonical).inserted else { continue }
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
        return Array(sheetPaths.prefix(maxSheetsPerWorkbook)).enumerated().map { index, path in ("Sheet\(index + 1)", path) }
    }

    private static func parseSharedStrings(_ data: Data) -> [String] {
        final class Delegate: NSObject, XMLParserDelegate {
            var strings: [String] = []
            var inSI = false
            var inText = false
            var current = ""
            var currentCount = 0
            var aborted = false

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                guard !aborted else { return }
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                if local == "si" {
                    if strings.count >= SpreadsheetExtractor.maxSharedStrings {
                        aborted = true
                        parser.abortParsing()
                        return
                    }
                    inSI = true
                    current = ""
                    currentCount = 0
                } else if inSI && local == "t" {
                    inText = true
                }
            }
            func parser(_ parser: XMLParser, foundCharacters string: String) {
                guard !aborted, inText, currentCount < SpreadsheetExtractor.maxCellCharacters else { return }
                let remaining = SpreadsheetExtractor.maxCellCharacters - currentCount
                if string.utf8.count <= remaining {
                    current += string
                    currentCount += string.count
                } else {
                    let slice = string.prefix(remaining)
                    current += slice
                    currentCount += slice.count
                }
            }
            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                guard !aborted else { return }
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                if local == "t" {
                    inText = false
                } else if local == "si" {
                    strings.append(current)
                    inSI = false
                    current = ""
                    currentCount = 0
                    if strings.count >= SpreadsheetExtractor.maxSharedStrings {
                        aborted = true
                        parser.abortParsing()
                    }
                }
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        _ = parser.parse()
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
        _ = parser.parse()
        return delegate.map
    }

    private static func parseWorkbookSheets(_ data: Data) -> [(name: String, relID: String)] {
        final class Delegate: NSObject, XMLParserDelegate {
            var sheets: [(name: String, relID: String)] = []
            var aborted = false
            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                guard !aborted else { return }
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                if local == "sheet",
                   let name = attributes["name"],
                   let relID = attributes["r:id"] ?? attributes["id"] {
                    sheets.append((name, relID))
                    if sheets.count >= SpreadsheetExtractor.maxZipEntries {
                        aborted = true
                        parser.abortParsing()
                    }
                }
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        _ = parser.parse()
        return delegate.sheets
    }

    private static func parseWorksheet(
        _ data: Data,
        sharedStrings: [String],
        characterBudget: Int
    ) -> [(rowNumber: Int, cells: [(column: Int, value: String)])] {
        guard characterBudget > 0 else { return [] }
        final class Delegate: NSObject, XMLParserDelegate {
            let sharedStrings: [String]
            let characterBudget: Int
            var rows: [(rowNumber: Int, cells: [(column: Int, value: String)])] = []
            var currentRowNumber = 0
            var currentRowValid = false
            var currentRowCells: [(column: Int, value: String)] = []
            var nextColumn = 0
            var inCell = false
            var cellColumn: Int?
            var cellType = ""
            var capturingValue = false
            var valueBuffer = ""
            var valueBufferCount = 0
            var totalCells = 0
            var accumulatedCharacters = 0
            var aborted = false

            init(sharedStrings: [String], characterBudget: Int) {
                self.sharedStrings = sharedStrings
                self.characterBudget = characterBudget
            }

            private func abortAndFlush(_ parser: XMLParser) {
                if currentRowValid && !currentRowCells.isEmpty && rows.count < SpreadsheetExtractor.maxRowsPerSheet {
                    rows.append((currentRowNumber, currentRowCells))
                    currentRowCells = []
                }
                aborted = true
                parser.abortParsing()
            }

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                guard !aborted else { return }
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                switch local {
                case "row":
                    if rows.count >= SpreadsheetExtractor.maxRowsPerSheet ||
                        totalCells >= SpreadsheetExtractor.maxCellsPerSheet ||
                        accumulatedCharacters >= characterBudget {
                        abortAndFlush(parser)
                        return
                    }
                    if let rawRow = attributes["r"] {
                        if let parsed = Int(rawRow), (1...SpreadsheetExtractor.maxRowCount).contains(parsed) {
                            currentRowNumber = parsed
                            currentRowValid = true
                        } else {
                            currentRowValid = false
                            if let parsed = Int(rawRow), parsed > SpreadsheetExtractor.maxRowCount {
                                currentRowNumber = SpreadsheetExtractor.maxRowCount
                            }
                        }
                    } else if currentRowNumber < SpreadsheetExtractor.maxRowCount {
                        currentRowNumber += 1
                        currentRowValid = true
                    } else {
                        currentRowValid = false
                    }
                    currentRowCells = []
                    nextColumn = 0
                    inCell = false
                    cellColumn = nil
                    capturingValue = false
                    valueBuffer = ""
                    valueBufferCount = 0
                case "c":
                    cellType = attributes["t"] ?? ""
                    capturingValue = false
                    valueBuffer = ""
                    valueBufferCount = 0
                    guard currentRowValid else {
                        inCell = false
                        cellColumn = nil
                        return
                    }
                    if let ref = attributes["r"] {
                        if let col = SpreadsheetExtractor.columnIndex(fromCellRef: ref) {
                            cellColumn = col
                            nextColumn = col + 1
                            inCell = true
                        } else {
                            cellColumn = nil
                            inCell = false
                        }
                    } else if nextColumn < SpreadsheetExtractor.maxColumnCount {
                        cellColumn = nextColumn
                        nextColumn += 1
                        inCell = true
                    } else {
                        cellColumn = nil
                        inCell = false
                    }
                case "v", "t":
                    if inCell { capturingValue = true }
                default:
                    break
                }
            }

            func parser(_ parser: XMLParser, foundCharacters string: String) {
                guard !aborted, capturingValue, inCell, valueBufferCount < SpreadsheetExtractor.maxCellCharacters else { return }
                let remaining = SpreadsheetExtractor.maxCellCharacters - valueBufferCount
                if string.utf8.count <= remaining {
                    valueBuffer += string
                    valueBufferCount += string.count
                } else {
                    let slice = string.prefix(remaining)
                    valueBuffer += slice
                    valueBufferCount += slice.count
                }
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                guard !aborted else { return }
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                switch local {
                case "v", "t":
                    capturingValue = false
                case "c":
                    if inCell, let col = cellColumn {
                        let resolved: String
                        if cellType == "s", let idx = Int(valueBuffer.trimmingCharacters(in: .whitespacesAndNewlines)),
                           idx >= 0, idx < sharedStrings.count {
                            resolved = sharedStrings[idx]
                        } else if cellType == "b" {
                            resolved = valueBuffer.trimmingCharacters(in: .whitespacesAndNewlines) == "1" ? "TRUE" : "FALSE"
                        } else {
                            resolved = valueBuffer
                        }
                        let trimmed = resolved.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            currentRowCells.append((col, resolved))
                            totalCells += 1
                            accumulatedCharacters += trimmed.count
                            if totalCells >= SpreadsheetExtractor.maxCellsPerSheet ||
                                accumulatedCharacters >= characterBudget {
                                abortAndFlush(parser)
                            }
                        }
                    }
                    inCell = false
                    cellColumn = nil
                    capturingValue = false
                    valueBuffer = ""
                    valueBufferCount = 0
                case "row":
                    if currentRowValid && !currentRowCells.isEmpty && rows.count < SpreadsheetExtractor.maxRowsPerSheet {
                        rows.append((currentRowNumber, currentRowCells))
                        currentRowCells = []
                    }
                    currentRowValid = false
                    currentRowCells = []
                    if rows.count >= SpreadsheetExtractor.maxRowsPerSheet ||
                        totalCells >= SpreadsheetExtractor.maxCellsPerSheet ||
                        accumulatedCharacters >= characterBudget {
                        abortAndFlush(parser)
                    }
                default:
                    break
                }
            }
        }
        let delegate = Delegate(sharedStrings: sharedStrings, characterBudget: characterBudget)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        _ = parser.parse()
        return delegate.rows
    }

    // MARK: - SpreadsheetML XML (.xls / .xml)

    private static func extractSpreadsheetML(_ data: Data) -> String? {
        final class Delegate: NSObject, XMLParserDelegate {
            var sheets: [(name: String?, rows: [(rowNumber: Int, cells: [(column: Int, value: String)])])] = []
            var currentSheetName: String?
            var currentRows: [(rowNumber: Int, cells: [(column: Int, value: String)])] = []
            var currentRowNumber = 0
            var currentRowValid = false
            var currentRowCells: [(column: Int, value: String)] = []
            var nextColumn = 0
            var currentColumn: Int?
            var skipSheetRows = false
            var inData = false
            var buffer = ""
            var bufferCount = 0
            var sheetCells = 0
            var totalAccumulatedCharacters = 0
            var abortedForBudget = false

            private func flushAndAbort(_ parser: XMLParser) {
                if currentRowValid && !currentRowCells.isEmpty && currentRows.count < SpreadsheetExtractor.maxRowsPerSheet {
                    currentRows.append((currentRowNumber, currentRowCells))
                    currentRowCells = []
                }
                if !currentRows.isEmpty && sheets.count < SpreadsheetExtractor.maxSheetsPerWorkbook {
                    sheets.append((currentSheetName, currentRows))
                    currentRows = []
                }
                abortedForBudget = true
                parser.abortParsing()
            }

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                guard !abortedForBudget else { return }
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                switch local {
                case "Worksheet":
                    if sheets.count >= SpreadsheetExtractor.maxSheetsPerWorkbook ||
                        totalAccumulatedCharacters >= SpreadsheetExtractor.maxOutputCharacters {
                        flushAndAbort(parser)
                        return
                    }
                    currentSheetName = attributes["ss:Name"] ?? attributes["Name"]
                    currentRows = []
                    currentRowNumber = 0
                    currentRowValid = false
                    sheetCells = 0
                    skipSheetRows = false
                case "Row":
                    if skipSheetRows ||
                        currentRows.count >= SpreadsheetExtractor.maxRowsPerSheet ||
                        sheetCells >= SpreadsheetExtractor.maxCellsPerSheet {
                        skipSheetRows = true
                        currentRowValid = false
                        currentRowCells = []
                        nextColumn = 0
                        currentColumn = nil
                        inData = false
                        buffer = ""
                        bufferCount = 0
                        return
                    }
                    if let rawIndex = attributes["ss:Index"] ?? attributes["Index"] {
                        if let idx = Int(rawIndex), (1...SpreadsheetExtractor.maxRowCount).contains(idx) {
                            currentRowNumber = idx
                            currentRowValid = true
                        } else {
                            currentRowValid = false
                            if let idx = Int(rawIndex), idx > SpreadsheetExtractor.maxRowCount {
                                currentRowNumber = SpreadsheetExtractor.maxRowCount
                            }
                        }
                    } else if currentRowNumber < SpreadsheetExtractor.maxRowCount {
                        currentRowNumber += 1
                        currentRowValid = true
                    } else {
                        currentRowValid = false
                    }
                    currentRowCells = []
                    nextColumn = 0
                    currentColumn = nil
                    inData = false
                    buffer = ""
                    bufferCount = 0
                case "Cell":
                    inData = false
                    buffer = ""
                    bufferCount = 0
                    guard !skipSheetRows, currentRowValid else {
                        currentColumn = nil
                        return
                    }
                    if let rawIndex = attributes["ss:Index"] ?? attributes["Index"] {
                        if let idx = Int(rawIndex), (1...SpreadsheetExtractor.maxColumnCount).contains(idx) {
                            currentColumn = idx - 1
                            nextColumn = idx
                        } else {
                            currentColumn = nil
                            if let idx = Int(rawIndex), idx > SpreadsheetExtractor.maxColumnCount {
                                nextColumn = SpreadsheetExtractor.maxColumnCount
                            }
                        }
                    } else if nextColumn < SpreadsheetExtractor.maxColumnCount {
                        currentColumn = nextColumn
                        nextColumn += 1
                    } else {
                        currentColumn = nil
                    }
                case "Data":
                    inData = !skipSheetRows && currentRowValid && currentColumn != nil
                    buffer = ""
                    bufferCount = 0
                default:
                    break
                }
            }

            func parser(_ parser: XMLParser, foundCharacters string: String) {
                guard !abortedForBudget, inData, bufferCount < SpreadsheetExtractor.maxCellCharacters else { return }
                let remaining = SpreadsheetExtractor.maxCellCharacters - bufferCount
                if string.utf8.count <= remaining {
                    buffer += string
                    bufferCount += string.count
                } else {
                    let slice = string.prefix(remaining)
                    buffer += slice
                    bufferCount += slice.count
                }
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                guard !abortedForBudget else { return }
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                switch local {
                case "Data":
                    guard inData else { return }
                    inData = false
                    if currentRowValid, let col = currentColumn {
                        let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty {
                            currentRowCells.append((col, buffer))
                            sheetCells += 1
                            totalAccumulatedCharacters += trimmed.count
                            if totalAccumulatedCharacters >= SpreadsheetExtractor.maxOutputCharacters {
                                flushAndAbort(parser)
                            } else if sheetCells >= SpreadsheetExtractor.maxCellsPerSheet {
                                skipSheetRows = true
                            }
                        }
                    }
                    buffer = ""
                    bufferCount = 0
                case "Cell":
                    currentColumn = nil
                    inData = false
                    buffer = ""
                    bufferCount = 0
                case "Row":
                    if currentRowValid && !currentRowCells.isEmpty && currentRows.count < SpreadsheetExtractor.maxRowsPerSheet {
                        currentRows.append((currentRowNumber, currentRowCells))
                        currentRowCells = []
                        if currentRows.count >= SpreadsheetExtractor.maxRowsPerSheet {
                            skipSheetRows = true
                        }
                    }
                    currentRowValid = false
                    currentRowCells = []
                case "Worksheet":
                    if !currentRows.isEmpty && sheets.count < SpreadsheetExtractor.maxSheetsPerWorkbook {
                        sheets.append((currentSheetName, currentRows))
                        currentRows = []
                    }
                    if sheets.count >= SpreadsheetExtractor.maxSheetsPerWorkbook {
                        flushAndAbort(parser)
                    }
                default:
                    break
                }
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        guard parser.parse() || delegate.abortedForBudget else { return nil }
        var sections: [String] = []
        var remainingBudget = maxOutputCharacters
        for sheet in delegate.sheets {
            guard remainingBudget > 0 else { break }
            let separatorCost = sections.isEmpty ? 0 : 2
            guard remainingBudget > separatorCost else { break }
            var sheetBudget = remainingBudget - separatorCost
            if let formatted = formatSheet(name: sheet.name, rows: sheet.rows, remainingBudget: &sheetBudget) {
                sections.append(formatted)
                remainingBudget = sheetBudget
            }
        }
        guard !sections.isEmpty else { return nil }
        return sections.joined(separator: "\n\n")
    }

    // MARK: - HTML Tables (portal-exported .xls / .html)

    private static func extractHTMLTable(_ html: String) -> String? {
        let rows: [(rowNumber: Int, cells: [(column: Int, value: String)])]
        if let extracted = html.utf8.withContiguousStorageIfAvailable({ buffer in
            scanHTMLTableRows(buffer)
        }) {
            rows = extracted
        } else {
            let bytes = Array(html.utf8.prefix(maxHTMLInputBytes))
            rows = bytes.withUnsafeBufferPointer { scanHTMLTableRows($0) }
        }
        guard !rows.isEmpty else { return nil }
        var remainingBudget = maxOutputCharacters
        return formatSheet(name: nil, rows: rows, remainingBudget: &remainingBudget)
    }

    private static func scanHTMLTableRows(_ buffer: UnsafeBufferPointer<UInt8>) -> [(rowNumber: Int, cells: [(column: Int, value: String)])] {
        let limit = min(buffer.count, maxHTMLInputBytes)
        guard limit > 0 else { return [] }

        var rows: [(rowNumber: Int, cells: [(column: Int, value: String)])] = []
        var inRow = false
        var currentRowNumber = 0
        var currentRowCells: [(column: Int, value: String)] = []
        var currentRowEstimatedChars = 0
        var nextColumn = 0

        var inCell = false
        var currentCellColumn = 0
        var cellBytes: [UInt8] = []
        cellBytes.reserveCapacity(256)

        var accumulatedOutputChars = 0
        var reachedLimit = false

        func isASCIIWhitespace(_ b: UInt8) -> Bool {
            b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C
        }

        func isASCIILetter(_ b: UInt8) -> Bool {
            (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A)
        }

        func lowerASCII(_ b: UInt8) -> UInt8 {
            (b >= 0x41 && b <= 0x5A) ? (b + 32) : b
        }

        func appendLiteralBytes(_ start: Int, _ end: Int) {
            guard inCell, start < end else { return }
            let remaining = maxHTMLCellBytes - cellBytes.count
            guard remaining > 0 else { return }
            let copyEnd = min(end, start + remaining)
            cellBytes.append(contentsOf: buffer[start..<copyEnd])
        }

        enum AttrState {
            case beforeAttrName
            case attrName
            case afterAttrName
            case beforeAttrValue
            case unquotedAttrValue
            case quotedAttrValue
        }

        func finishCell() {
            guard inCell else { return }
            inCell = false
            defer { cellBytes.removeAll(keepingCapacity: true) }
            guard !cellBytes.isEmpty else { return }
            let raw = String(decoding: cellBytes, as: UTF8.self)
            let decoded = decodeHTMLEntities(raw)
            let cleaned = cleanCellValue(decoded)
            if !cleaned.isEmpty {
                currentRowCells.append((currentCellColumn, cleaned))
                currentRowEstimatedChars += cleaned.count + 6
            }
        }

        func finishRow() {
            finishCell()
            guard inRow else { return }
            inRow = false
            if !currentRowCells.isEmpty {
                rows.append((currentRowNumber, currentRowCells))
                accumulatedOutputChars += currentRowEstimatedChars + 10
                if rows.count >= maxHTMLRows || accumulatedOutputChars >= maxOutputCharacters {
                    reachedLimit = true
                }
            }
            currentRowCells = []
            currentRowEstimatedChars = 0
            nextColumn = 0
        }

        var i = 0
        while i < limit && !reachedLimit {
            let b = buffer[i]
            if b != 0x3C { // '<'
                if inCell && cellBytes.count < maxHTMLCellBytes {
                    cellBytes.append(b)
                }
                i += 1
                continue
            }

            // HTML comment: <!-- ... -->
            if i + 3 < limit,
               buffer[i + 1] == 0x21, // '!'
               buffer[i + 2] == 0x2D, // '-'
               buffer[i + 3] == 0x2D { // '-'
                var j = i + 4
                var closed = false
                while j + 2 < limit {
                    if buffer[j] == 0x2D && buffer[j + 1] == 0x2D && buffer[j + 2] == 0x3E {
                        i = j + 3
                        closed = true
                        break
                    }
                    j += 1
                }
                if !closed {
                    i = limit
                }
                continue
            }

            // Check whether '<' starts a tag: <letter, </letter, <! or <?
            guard i + 1 < limit else {
                if inCell && cellBytes.count < maxHTMLCellBytes {
                    cellBytes.append(b)
                }
                i += 1
                break
            }

            let next = buffer[i + 1]
            let isClosing = (next == 0x2F) // '/'
            let isSpecial = (next == 0x21 || next == 0x3F) // '!' or '?'
            let nameStart: Int
            if isClosing {
                guard i + 2 < limit, isASCIILetter(buffer[i + 2]) else {
                    if inCell && cellBytes.count < maxHTMLCellBytes {
                        cellBytes.append(b)
                    }
                    i += 1
                    continue
                }
                nameStart = i + 2
            } else if isASCIILetter(next) {
                nameStart = i + 1
            } else if isSpecial {
                // Skip declaration / processing instruction linearly to '>', aborting on unquoted '<'
                var j = i + 2
                var quote: UInt8 = 0
                var foundClose = false
                while j < limit {
                    let c = buffer[j]
                    if quote != 0 {
                        if c == quote { quote = 0 }
                    } else if c == 0x3E { // '>'
                        foundClose = true
                        j += 1
                        break
                    } else if c == 0x3C { // '<'
                        break
                    } else if (c == 0x22 || c == 0x27),
                              j > i + 2,
                              (buffer[j - 1] == 0x3D || isASCIIWhitespace(buffer[j - 1])) {
                        quote = c
                    }
                    j += 1
                }
                if !foundClose {
                    appendLiteralBytes(i, j)
                }
                i = j
                continue
            } else {
                // Literal '<' inside cell content (e.g. "x < 5")
                if inCell && cellBytes.count < maxHTMLCellBytes {
                    cellBytes.append(b)
                }
                i += 1
                continue
            }

            // Read tag name (only ASCII letters/digits/hyphen/underscore/colon)
            var nameEnd = nameStart
            while nameEnd < limit {
                let c = buffer[nameEnd]
                if isASCIILetter(c) || (c >= 0x30 && c <= 0x39) || c == 0x2D || c == 0x5F || c == 0x3A {
                    nameEnd += 1
                } else {
                    break
                }
            }

            let nameLen = nameEnd - nameStart
            let hasBoundary = nameEnd < limit && (
                isASCIIWhitespace(buffer[nameEnd]) || buffer[nameEnd] == 0x3E || buffer[nameEnd] == 0x2F
            )
            guard hasBoundary else {
                // Not a valid HTML tag (e.g. "x<y</td>" or "x<y=1"): emit literally and resume at nameEnd
                appendLiteralBytes(i, nameEnd)
                i = nameEnd
                continue
            }

            // Advance linearly to closing '>' using HTML5 attribute tokenization rules:
            // quotes only open after '=', unquoted '<' aborts and emits literal cell text.
            var j = nameEnd
            var foundClose = false
            var selfClosingSlash = false

            if isClosing {
                while j < limit {
                    let c = buffer[j]
                    if c == 0x3E { // '>'
                        foundClose = true
                        j += 1
                        break
                    } else if c == 0x3C { // '<'
                        break
                    }
                    j += 1
                }
            } else {
                var state = AttrState.beforeAttrName
                var quote: UInt8 = 0
                tagScan: while j < limit {
                    let c = buffer[j]
                    switch state {
                    case .quotedAttrValue:
                        if c == quote {
                            quote = 0
                            state = .beforeAttrName
                        }
                        selfClosingSlash = false
                    case .beforeAttrName:
                        if isASCIIWhitespace(c) {
                            // keep selfClosingSlash as-is
                        } else if c == 0x3E { // '>'
                            foundClose = true
                            j += 1
                            break tagScan
                        } else if c == 0x3C { // '<'
                            break tagScan
                        } else if c == 0x2F { // '/'
                            selfClosingSlash = true
                        } else {
                            selfClosingSlash = false
                            state = .attrName
                        }
                    case .attrName:
                        if isASCIIWhitespace(c) {
                            state = .afterAttrName
                        } else if c == 0x3D { // '='
                            selfClosingSlash = false
                            state = .beforeAttrValue
                        } else if c == 0x3E { // '>'
                            foundClose = true
                            j += 1
                            break tagScan
                        } else if c == 0x3C { // '<'
                            break tagScan
                        } else if c == 0x2F { // '/'
                            selfClosingSlash = true
                            state = .beforeAttrName
                        } else {
                            selfClosingSlash = false
                        }
                    case .afterAttrName:
                        if isASCIIWhitespace(c) {
                            // keep waiting for '=' or next attribute
                        } else if c == 0x3D { // '='
                            selfClosingSlash = false
                            state = .beforeAttrValue
                        } else if c == 0x3E { // '>'
                            foundClose = true
                            j += 1
                            break tagScan
                        } else if c == 0x3C { // '<'
                            break tagScan
                        } else if c == 0x2F { // '/'
                            selfClosingSlash = true
                            state = .beforeAttrName
                        } else {
                            selfClosingSlash = false
                            state = .attrName
                        }
                    case .beforeAttrValue:
                        if isASCIIWhitespace(c) {
                            // skip whitespace after '='
                        } else if c == 0x22 || c == 0x27 { // '"' or '\''
                            quote = c
                            selfClosingSlash = false
                            state = .quotedAttrValue
                        } else if c == 0x3E { // '>'
                            foundClose = true
                            j += 1
                            break tagScan
                        } else if c == 0x3C { // '<'
                            break tagScan
                        } else {
                            selfClosingSlash = false
                            state = .unquotedAttrValue
                        }
                    case .unquotedAttrValue:
                        if isASCIIWhitespace(c) {
                            state = .beforeAttrName
                        } else if c == 0x3E { // '>'
                            foundClose = true
                            j += 1
                            break tagScan
                        } else if c == 0x3C { // '<'
                            break tagScan
                        } else {
                            selfClosingSlash = false
                        }
                    }
                    j += 1
                }
            }

            guard foundClose else {
                appendLiteralBytes(i, j)
                i = j
                continue
            }
            i = j

            guard nameLen == 2 else {
                continue
            }

            let c0 = lowerASCII(buffer[nameStart])
            let c1 = lowerASCII(buffer[nameStart + 1])
            let isSelfClosing = !isClosing && selfClosingSlash

            if c0 == 0x74 && c1 == 0x72 { // "tr"
                if isClosing {
                    finishRow()
                } else {
                    if inRow {
                        finishRow()
                        if reachedLimit { break }
                    }
                    currentRowNumber += 1
                    if !isSelfClosing {
                        inRow = true
                        currentRowCells = []
                        currentRowEstimatedChars = 0
                        nextColumn = 0
                    }
                }
            } else if c0 == 0x74 && (c1 == 0x64 || c1 == 0x68) { // "td" or "th"
                if isClosing {
                    finishCell()
                } else if inRow {
                    if inCell {
                        finishCell()
                    }
                    let col = nextColumn
                    nextColumn += 1
                    if !isSelfClosing && col < maxHTMLCellsPerRow {
                        inCell = true
                        currentCellColumn = col
                        cellBytes.removeAll(keepingCapacity: true)
                    }
                }
            } else if !isClosing && c0 == 0x62 && c1 == 0x72 { // "br"
                if inCell && cellBytes.count < maxHTMLCellBytes {
                    cellBytes.append(0x0A)
                }
            }
        }

        // Flush any truncated or unclosed final row without dropping valid data
        if !reachedLimit && inRow {
            finishRow()
        }

        return rows
    }

    private static func decodeHTMLEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        let result = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
        // Decode numeric entities &#123; / &#x1A; linearly without regex
        guard result.contains("&#") else { return result }
        return decodeNumericHTMLEntities(result)
    }

    private static func decodeNumericHTMLEntities(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        let count = scalars.count
        var output = String.UnicodeScalarView()
        output.reserveCapacity(count)

        var i = 0
        while i < count {
            if scalars[i] == "&", i + 2 < count, scalars[i + 1] == "#" {
                var j = i + 2
                let isHex = (scalars[j] == "x" || scalars[j] == "X")
                if isHex { j += 1 }

                var value: UInt32 = 0
                var digits = 0
                var overflow = false
                let maxDigits = isHex ? 8 : 10
                while j < count, scalars[j] != ";", digits < maxDigits {
                    let v = scalars[j].value
                    let digit: UInt32?
                    if v >= 48 && v <= 57 {
                        digit = v - 48
                    } else if isHex && v >= 65 && v <= 70 {
                        digit = v - 55
                    } else if isHex && v >= 97 && v <= 102 {
                        digit = v - 87
                    } else {
                        digit = nil
                    }
                    guard let d = digit else { break }
                    let base: UInt32 = isHex ? 16 : 10
                    if value > (0x10FFFF - d) / base {
                        overflow = true
                    } else {
                        value = value * base + d
                    }
                    digits += 1
                    j += 1
                }

                if digits > 0, !overflow, j < count, scalars[j] == ";",
                   let scalar = UnicodeScalar(value) {
                    output.append(scalar)
                    i = j + 1
                    continue
                }
            }
            output.append(scalars[i])
            i += 1
        }
        return String(output)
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
        var currentFieldCount = 0
        var inQuotes = false
        var atFieldStart = true
        var rowNumber = 1
        var totalCells = 0
        var accumulatedCharacters = 0

        func flushRow() -> Bool {
            if currentRow.count < maxColumnCount {
                currentRow.append(currentField)
            }
            currentField = ""
            currentFieldCount = 0
            atFieldStart = true
            var indexed: [(Int, String)] = []
            for (idx, val) in currentRow.enumerated() {
                guard idx < maxColumnCount,
                      totalCells < maxCellsPerSheet,
                      accumulatedCharacters < maxOutputCharacters else { break }
                let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    indexed.append((idx, val))
                    totalCells += 1
                    accumulatedCharacters += trimmed.count
                }
            }
            if !indexed.isEmpty {
                rows.append((rowNumber, indexed))
            }
            rowNumber += 1
            currentRow = []
            return rows.count < maxRowsPerSheet &&
                totalCells < maxCellsPerSheet &&
                accumulatedCharacters < maxOutputCharacters
        }

        var i = text.startIndex
        var reachedBudget = false
        while i < text.endIndex {
            let ch = text[i]
            if inQuotes {
                if ch == "\"" {
                    let next = text.index(after: i)
                    if next < text.endIndex && text[next] == "\"" {
                        if currentRow.count < maxColumnCount && currentFieldCount < maxCellCharacters {
                            currentField.append("\"")
                            currentFieldCount += 1
                        }
                        i = next
                    } else {
                        inQuotes = false
                    }
                } else {
                    if currentRow.count < maxColumnCount && currentFieldCount < maxCellCharacters {
                        currentField.append(ch)
                        currentFieldCount += 1
                    }
                }
            } else {
                if ch == "\"" && atFieldStart {
                    inQuotes = true
                    atFieldStart = false
                } else if ch == delimiter {
                    if currentRow.count < maxColumnCount {
                        currentRow.append(currentField)
                    }
                    currentField = ""
                    currentFieldCount = 0
                    atFieldStart = true
                } else if ch == "\r" || ch == "\n" {
                    if ch == "\r" {
                        let next = text.index(after: i)
                        if next < text.endIndex && text[next] == "\n" {
                            i = next
                        }
                    }
                    if !flushRow() {
                        reachedBudget = true
                        break
                    }
                } else {
                    atFieldStart = false
                    if currentRow.count < maxColumnCount && currentFieldCount < maxCellCharacters {
                        currentField.append(ch)
                        currentFieldCount += 1
                    }
                }
            }
            i = text.index(after: i)
        }
        if !reachedBudget && (!currentField.isEmpty || !currentRow.isEmpty) {
            _ = flushRow()
        }
        var remainingBudget = maxOutputCharacters
        return formatSheet(name: nil, rows: rows, remainingBudget: &remainingBudget)
    }

    // MARK: - Legacy Binary OLE2 .xls (CFBF + BIFF8 / BIFF5)

    private static let maxOLEStreamBytes = 32_000_000
    private static let maxOLEFATEntries = 1_048_576
    private static let maxOLEDIFATSectors = 256
    private static let maxBIFFSharedStrings = maxSharedStrings
    private static let cfbfEndOfChain: UInt32 = 0xFFFFFFFE
    private static let cfbfFreeSect: UInt32 = 0xFFFFFFFF
    private static let cfbfSpecialStart: UInt32 = 0xFFFFFFFC

    private static func extractBinaryXLS(_ data: Data) -> String? {
        let normalized = data.startIndex == 0 ? data : Data(data)
        guard let workbook = extractOLEWorkbookStream(normalized) else { return nil }
        return parseBIFFWorkbook(workbook)
    }

    private static func extractOLEWorkbookStream(_ data: Data) -> Data? {
        guard data.count >= 512,
              let sectorShift = readUInt16LE(data, at: 30),
              let miniSectorShift = readUInt16LE(data, at: 32),
              sectorShift == 9 || sectorShift == 12,
              miniSectorShift >= 4, miniSectorShift <= sectorShift,
              let firstDirSector = readUInt32LE(data, at: 48),
              let miniStreamCutoff = readUInt32LE(data, at: 56),
              let firstMiniFATSector = readUInt32LE(data, at: 60),
              let numMiniFATSectors = readUInt32LE(data, at: 64),
              let firstDIFATSector = readUInt32LE(data, at: 68),
              let numDIFATSectors = readUInt32LE(data, at: 72) else {
            return nil
        }

        let sectorSize = 1 << Int(sectorShift)
        let miniSectorSize = 1 << Int(miniSectorShift)
        guard data.count >= sectorSize else { return nil }

        let entriesPerFATSector = sectorSize / 4
        let maxPhysicalSectors = (data.count - sectorSize) / sectorSize
        guard maxPhysicalSectors > 0 else { return nil }
        let maxFATSectors = maxOLEFATEntries / entriesPerFATSector
        let fatSectorLimit = min(maxPhysicalSectors, maxFATSectors)
        guard Int(numDIFATSectors) <= min(maxPhysicalSectors, maxOLEDIFATSectors) else { return nil }

        // 1. Collect FAT sector indices from header DIFAT (109 entries) + chained DIFAT sectors.
        var fatSectorIDs: [UInt32] = []
        fatSectorIDs.reserveCapacity(min(128, fatSectorLimit))
        var seenFATSectors = Set<UInt32>()
        seenFATSectors.reserveCapacity(min(128, fatSectorLimit))

        func appendFATSector(_ id: UInt32) -> Bool {
            guard id < cfbfSpecialStart else { return true }
            guard Int(id) < maxPhysicalSectors else { return false }
            guard fatSectorIDs.count < fatSectorLimit else { return false }
            guard seenFATSectors.insert(id).inserted else { return false }
            fatSectorIDs.append(id)
            return true
        }

        for i in 0..<109 {
            guard let id = readUInt32LE(data, at: 76 + i * 4), appendFATSector(id) else {
                return nil
            }
        }
        var difatSector = firstDIFATSector
        var difatVisited = Set<UInt32>()
        let entriesPerDIFAT = entriesPerFATSector - 1
        for _ in 0..<Int(numDIFATSectors) {
            guard difatSector < cfbfSpecialStart else { break }
            guard Int(difatSector) < maxPhysicalSectors, difatVisited.insert(difatSector).inserted else {
                return nil
            }
            let base = (Int(difatSector) + 1) * sectorSize
            for i in 0..<entriesPerDIFAT {
                guard let id = readUInt32LE(data, at: base + i * 4), appendFATSector(id) else {
                    return nil
                }
            }
            guard let next = readUInt32LE(data, at: base + entriesPerDIFAT * 4) else { return nil }
            difatSector = next
        }
        guard !fatSectorIDs.isEmpty else { return nil }

        let (totalFATEntries, overflow) = fatSectorIDs.count.multipliedReportingOverflow(by: entriesPerFATSector)
        guard !overflow, totalFATEntries <= maxOLEFATEntries else { return nil }

        // 2. Build FAT table.
        var fat: [UInt32] = []
        fat.reserveCapacity(totalFATEntries)
        for sectorID in fatSectorIDs {
            let base = (Int(sectorID) + 1) * sectorSize
            guard base >= 0, base + sectorSize <= data.count else { return nil }
            for i in 0..<entriesPerFATSector {
                fat.append(readUInt32LE(data, at: base + i * 4) ?? cfbfFreeSect)
            }
        }
        guard !fat.isEmpty else { return nil }

        // 3. Read Directory stream.
        guard let dirBytes = readCFBFChain(
            startSector: firstDirSector,
            table: fat,
            sectorSize: sectorSize,
            source: data,
            baseOffset: sectorSize,
            maxBytes: 8_000_000
        ) else { return nil }

        struct DirEntry {
            let name: String
            let objectType: UInt8
            let startSector: UInt32
            let size: Int
        }
        var rootEntry: DirEntry?
        var workbookEntry: DirEntry?
        let entryCount = dirBytes.count / 128
        for i in 0..<entryCount {
            let off = i * 128
            let objectType = dirBytes[off + 66]
            guard objectType == 2 || objectType == 5 else { continue }
            let rawNameLen = Int(readUInt16LE(dirBytes, at: off + 64) ?? 0)
            let clampedNameLen = min(max(rawNameLen, 0), 64)
            let charBytesLen = clampedNameLen >= 2 ? clampedNameLen - 2 : clampedNameLen
            let nameData = dirBytes.subdata(in: off..<(off + charBytesLen))
            let name = String(data: nameData, encoding: .utf16LittleEndian) ?? ""
            let startSector = readUInt32LE(dirBytes, at: off + 116) ?? cfbfEndOfChain
            let sizeLow = UInt64(readUInt32LE(dirBytes, at: off + 120) ?? 0)
            let sizeHigh = sectorSize >= 4096 ? UInt64(readUInt32LE(dirBytes, at: off + 124) ?? 0) : 0
            let size64 = sizeLow | (sizeHigh << 32)
            guard size64 <= UInt64(maxOLEStreamBytes) else { continue }
            let entry = DirEntry(name: name, objectType: objectType, startSector: startSector, size: Int(size64))
            if objectType == 5 && rootEntry == nil {
                rootEntry = entry
            } else if objectType == 2 {
                let lower = name.lowercased()
                if lower == "workbook" {
                    workbookEntry = entry
                } else if lower == "book" && workbookEntry == nil {
                    workbookEntry = entry
                }
            }
        }

        guard let target = workbookEntry, target.size > 0 else { return nil }

        // 4. Read Workbook stream from either MiniStream or regular FAT.
        if UInt32(target.size) < miniStreamCutoff,
           let root = rootEntry,
           root.startSector < cfbfSpecialStart,
           firstMiniFATSector < cfbfSpecialStart,
           numMiniFATSectors > 0,
           let miniStreamRaw = readCFBFChain(
               startSector: root.startSector,
               table: fat,
               sectorSize: sectorSize,
               source: data,
               baseOffset: sectorSize,
               maxBytes: min(max(root.size, sectorSize), maxOLEStreamBytes)
           ),
           let miniFATRaw = readCFBFChain(
               startSector: firstMiniFATSector,
               table: fat,
               sectorSize: sectorSize,
               source: data,
               baseOffset: sectorSize,
               maxBytes: min(Int(numMiniFATSectors) * sectorSize, 4_000_000)
           ) {
            let miniStream = miniStreamRaw.prefix(root.size)
            var miniFAT: [UInt32] = []
            miniFAT.reserveCapacity(miniFATRaw.count / 4)
            for i in 0..<(miniFATRaw.count / 4) {
                miniFAT.append(readUInt32LE(miniFATRaw, at: i * 4) ?? cfbfFreeSect)
            }
            if let stream = readCFBFChain(
                startSector: target.startSector,
                table: miniFAT,
                sectorSize: miniSectorSize,
                source: Data(miniStream),
                baseOffset: 0,
                maxBytes: target.size
            ) {
                return Data(stream.prefix(target.size))
            }
        }

        guard let stream = readCFBFChain(
            startSector: target.startSector,
            table: fat,
            sectorSize: sectorSize,
            source: data,
            baseOffset: sectorSize,
            maxBytes: target.size
        ) else { return nil }
        return Data(stream.prefix(target.size))
    }

    private static func readCFBFChain(
        startSector: UInt32,
        table: [UInt32],
        sectorSize: Int,
        source: Data,
        baseOffset: Int,
        maxBytes: Int
    ) -> Data? {
        guard startSector < cfbfSpecialStart else { return nil }
        var output = Data()
        output.reserveCapacity(min(maxBytes, 65_536))
        var sector = startSector
        var visited = Set<UInt32>()
        let maxSectors = (maxBytes / max(sectorSize, 1)) + 4

        while sector < cfbfSpecialStart && visited.count < maxSectors {
            guard !visited.contains(sector) else { break }
            visited.insert(sector)
            let offset = baseOffset + Int(sector) * sectorSize
            guard offset >= 0, offset < source.count else { break }
            let end = min(offset + sectorSize, source.count)
            output.append(source[offset..<end])
            if output.count >= maxBytes {
                break
            }
            let idx = Int(sector)
            guard idx >= 0, idx < table.count else { break }
            sector = table[idx]
        }
        return output.isEmpty ? nil : output
    }

    private struct BIFFRecord {
        let id: UInt16
        let offset: Int
        let payload: Data
    }

    private struct BIFFChunkReader {
        let chunks: [Data]
        var chunkIndex = 0
        var offset = 0

        var hasMore: Bool {
            while chunkIndex < chunks.count {
                if offset < chunks[chunkIndex].count { return true }
                return chunkIndex + 1 < chunks.count
            }
            return false
        }

        mutating func advanceIfAtEnd() -> Bool {
            while chunkIndex < chunks.count && offset >= chunks[chunkIndex].count {
                chunkIndex += 1
                offset = 0
            }
            return chunkIndex < chunks.count
        }

        mutating func readByte() -> UInt8? {
            guard advanceIfAtEnd() else { return nil }
            let b = chunks[chunkIndex][offset]
            offset += 1
            return b
        }

        mutating func readUInt16() -> UInt16? {
            guard let lo = readByte(), let hi = readByte() else { return nil }
            return UInt16(lo) | (UInt16(hi) << 8)
        }

        mutating func readUInt32() -> UInt32? {
            guard let b0 = readByte(), let b1 = readByte(), let b2 = readByte(), let b3 = readByte() else { return nil }
            return UInt32(b0) | (UInt32(b1) << 8) | (UInt32(b2) << 16) | (UInt32(b3) << 24)
        }

        mutating func skipBytes(_ count: Int) {
            var remaining = count
            while remaining > 0 {
                guard advanceIfAtEnd() else { return }
                let avail = chunks[chunkIndex].count - offset
                let take = min(avail, remaining)
                offset += take
                remaining -= take
            }
        }

        mutating func readBIFF8String(maxCharacters: Int = SpreadsheetExtractor.maxCellCharacters) -> String? {
            guard let charCount = readUInt16(), let flags = readByte() else { return nil }
            var isUTF16 = (flags & 0x01) != 0
            let hasRichText = (flags & 0x08) != 0
            let hasPhonetic = (flags & 0x04) != 0
            let rtRuns = hasRichText ? Int(readUInt16() ?? 0) : 0
            let extSize = hasPhonetic ? Int(readUInt32() ?? 0) : 0

            let keepLimit = max(0, maxCharacters)
            var utf16Units: [UInt16] = []
            utf16Units.reserveCapacity(min(Int(charCount), keepLimit))
            var remaining = Int(charCount)

            while remaining > 0 {
                if chunkIndex < chunks.count && offset >= chunks[chunkIndex].count {
                    chunkIndex += 1
                    offset = 0
                    guard chunkIndex < chunks.count else { break }
                    // Crossing into a CONTINUE record mid-string starts with a 1-byte compression flag.
                    if offset < chunks[chunkIndex].count {
                        let contFlags = chunks[chunkIndex][offset]
                        offset += 1
                        isUTF16 = (contFlags & 0x01) != 0
                    }
                }
                guard chunkIndex < chunks.count else { break }
                let avail = chunks[chunkIndex].count - offset
                if avail <= 0 { continue }

                if isUTF16 {
                    let charsHere = min(remaining, avail / 2)
                    if charsHere == 0 {
                        // Odd trailing byte before CONTINUE boundary
                        offset = chunks[chunkIndex].count
                        continue
                    }
                    let toStore = min(charsHere, max(0, keepLimit - utf16Units.count))
                    for _ in 0..<toStore {
                        let lo = UInt16(chunks[chunkIndex][offset])
                        let hi = UInt16(chunks[chunkIndex][offset + 1])
                        utf16Units.append(lo | (hi << 8))
                        offset += 2
                    }
                    let toSkip = charsHere - toStore
                    if toSkip > 0 {
                        offset += toSkip * 2
                    }
                    remaining -= charsHere
                } else {
                    let charsHere = min(remaining, avail)
                    let toStore = min(charsHere, max(0, keepLimit - utf16Units.count))
                    for _ in 0..<toStore {
                        utf16Units.append(UInt16(chunks[chunkIndex][offset]))
                        offset += 1
                    }
                    let toSkip = charsHere - toStore
                    if toSkip > 0 {
                        offset += toSkip
                    }
                    remaining -= charsHere
                }
            }

            if rtRuns > 0 { skipBytes(rtRuns * 4) }
            if extSize > 0 { skipBytes(extSize) }
            return String(decoding: utf16Units, as: UTF16.self)
        }
    }

    private static func parseBIFFWorkbook(_ data: Data) -> String? {
        var records: [BIFFRecord] = []
        records.reserveCapacity(512)
        var pos = 0
        while pos + 4 <= data.count {
            guard let id = readUInt16LE(data, at: pos),
                  let len = readUInt16LE(data, at: pos + 2) else { break }
            let payloadStart = pos + 4
            let payloadEnd = payloadStart + Int(len)
            guard payloadEnd <= data.count else { break }
            records.append(BIFFRecord(id: id, offset: pos, payload: data.subdata(in: payloadStart..<payloadEnd)))
            pos = payloadEnd
        }
        guard !records.isEmpty else { return nil }

        // Parse workbook globals (first BOF..EOF).
        var isBIFF8 = true
        var codepage: UInt16 = 936
        var sharedStrings: [String] = []
        var boundSheets: [(name: String, offset: Int)] = []

        var idx = 0
        var inGlobals = false
        while idx < records.count {
            let rec = records[idx]
            if rec.id == 0x0809 { // BOF
                if inGlobals { break }
                if let version = readUInt16LE(rec.payload, at: 0) {
                    isBIFF8 = version >= 0x0600
                }
                inGlobals = true
            } else if rec.id == 0x000A && inGlobals { // EOF
                idx += 1
                break
            } else if rec.id == 0x0042, let cp = readUInt16LE(rec.payload, at: 0) { // CODEPAGE
                codepage = cp
            } else if rec.id == 0x0085, rec.payload.count >= 8 { // BOUNDSHEET
                let sheetOffset = Int(readUInt32LE(rec.payload, at: 0) ?? 0)
                let sheetType = rec.payload[5]
                if sheetType == 0x00 { // Worksheet
                    let name = readBIFFShortString(rec.payload, at: 6, isBIFF8: isBIFF8, codepage: codepage) ?? ""
                    boundSheets.append((name: name, offset: sheetOffset))
                }
            } else if rec.id == 0x00FC { // SST
                var chunks = [rec.payload]
                var nextIdx = idx + 1
                while nextIdx < records.count && records[nextIdx].id == 0x003C { // CONTINUE
                    chunks.append(records[nextIdx].payload)
                    nextIdx += 1
                }
                sharedStrings = parseBIFFSharedStrings(chunks: chunks)
                idx = nextIdx - 1
            }
            idx += 1
        }

        // Map byte offset -> record index for BOUNDSHEET jumps.
        var offsetToIndex: [Int: Int] = [:]
        offsetToIndex.reserveCapacity(records.count)
        for (i, rec) in records.enumerated() {
            offsetToIndex[rec.offset] = i
        }

        var sheetStarts: [(name: String?, startIndex: Int)] = []
        var seenOffsets = Set<Int>()
        for sheet in boundSheets {
            guard sheetStarts.count < maxSheetsPerWorkbook else { break }
            guard seenOffsets.insert(sheet.offset).inserted else { continue }
            if let start = offsetToIndex[sheet.offset] {
                sheetStarts.append((sheet.name.isEmpty ? nil : sheet.name, start))
            }
        }
        if sheetStarts.isEmpty {
            // Fallback: scan all worksheet BOF substreams (substream type 0x0010).
            for i in idx..<records.count {
                guard sheetStarts.count < maxSheetsPerWorkbook else { break }
                let rec = records[i]
                if rec.id == 0x0809, let subType = readUInt16LE(rec.payload, at: 2), subType == 0x0010 {
                    sheetStarts.append((nil, i))
                }
            }
        }
        guard !sheetStarts.isEmpty else { return nil }

        var sections: [String] = []
        var remainingBudget = maxOutputCharacters
        for (sheetIndex, sheet) in sheetStarts.enumerated() {
            guard remainingBudget > 0 else { break }
            let separatorCost = sections.isEmpty ? 0 : 2
            guard remainingBudget > separatorCost else { break }
            var sheetBudget = remainingBudget - separatorCost
            let rows = parseBIFFWorksheet(
                records: records,
                startIndex: sheet.startIndex,
                sharedStrings: sharedStrings,
                isBIFF8: isBIFF8,
                codepage: codepage,
                characterBudget: sheetBudget
            )
            let sheetName = sheet.name ?? (sheetStarts.count > 1 ? "Sheet\(sheetIndex + 1)" : nil)
            if let formatted = formatSheet(name: sheetName, rows: rows, remainingBudget: &sheetBudget) {
                sections.append(formatted)
                remainingBudget = sheetBudget
            }
        }
        guard !sections.isEmpty else { return nil }
        return sections.joined(separator: "\n\n")
    }

    private static func parseBIFFSharedStrings(chunks: [Data]) -> [String] {
        var reader = BIFFChunkReader(chunks: chunks)
        guard reader.readUInt32() != nil,
              let uniqueCount = reader.readUInt32() else { return [] }
        let limit = min(Int(uniqueCount), maxBIFFSharedStrings)
        var strings: [String] = []
        strings.reserveCapacity(min(limit, 4096))
        for _ in 0..<limit {
            guard let s = reader.readBIFF8String(maxCharacters: maxCellCharacters) else { break }
            strings.append(s)
        }
        return strings
    }

    private static func parseBIFFWorksheet(
        records: [BIFFRecord],
        startIndex: Int,
        sharedStrings: [String],
        isBIFF8: Bool,
        codepage: UInt16,
        characterBudget: Int
    ) -> [(rowNumber: Int, cells: [(column: Int, value: String)])] {
        guard characterBudget > 0 else { return [] }
        var rowMap: [Int: [(Int, String)]] = [:]
        var totalCells = 0
        var accumulatedCharacters = 0
        var budgetExhausted = false

        func appendCell(row: Int, col: Int, value: String) -> Bool {
            guard totalCells < maxCellsPerSheet, accumulatedCharacters < characterBudget else {
                budgetExhausted = true
                return false
            }
            let boundedValue = truncateCell(value, limit: maxCellCharacters)
            let trimmed = boundedValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return true }
            if rowMap[row] == nil {
                guard rowMap.count < maxRowsPerSheet else {
                    budgetExhausted = true
                    return false
                }
            }
            rowMap[row, default: []].append((col, boundedValue))
            totalCells += 1
            accumulatedCharacters += trimmed.count
            if totalCells >= maxCellsPerSheet || accumulatedCharacters >= characterBudget {
                budgetExhausted = true
                return false
            }
            return true
        }

        var depth = 0
        var i = startIndex
        while i < records.count && !budgetExhausted {
            let rec = records[i]
            if rec.id == 0x0809 { // BOF
                depth += 1
                i += 1
                continue
            }
            if rec.id == 0x000A { // EOF
                depth -= 1
                if depth <= 0 { break }
                i += 1
                continue
            }
            // Skip nested substreams (e.g., embedded charts).
            guard depth == 1 else { i += 1; continue }

            switch rec.id {
            case 0x00FD: // LABELSST
                if rec.payload.count >= 10,
                   let row = readUInt16LE(rec.payload, at: 0),
                   let col = readUInt16LE(rec.payload, at: 2),
                   let sstIdx = readUInt32LE(rec.payload, at: 6),
                   Int(col) < maxColumnCount,
                   Int(sstIdx) < sharedStrings.count {
                    _ = appendCell(row: Int(row) + 1, col: Int(col), value: sharedStrings[Int(sstIdx)])
                }
            case 0x0204, 0x00D6: // LABEL / RSTRING
                if rec.payload.count >= 8,
                   let row = readUInt16LE(rec.payload, at: 0),
                   let col = readUInt16LE(rec.payload, at: 2),
                   Int(col) < maxColumnCount,
                   let value = readBIFFLongString(rec.payload, at: 6, isBIFF8: isBIFF8, codepage: codepage) {
                    _ = appendCell(row: Int(row) + 1, col: Int(col), value: value)
                }
            case 0x0203: // NUMBER
                if rec.payload.count >= 14,
                   let row = readUInt16LE(rec.payload, at: 0),
                   let col = readUInt16LE(rec.payload, at: 2),
                   Int(col) < maxColumnCount,
                   let num = readDoubleLE(rec.payload, at: 6) {
                    _ = appendCell(row: Int(row) + 1, col: Int(col), value: formatExcelNumber(num))
                }
            case 0x027E: // RK
                if rec.payload.count >= 10,
                   let row = readUInt16LE(rec.payload, at: 0),
                   let col = readUInt16LE(rec.payload, at: 2),
                   let rk = readUInt32LE(rec.payload, at: 6),
                   Int(col) < maxColumnCount {
                    _ = appendCell(row: Int(row) + 1, col: Int(col), value: formatExcelNumber(decodeRK(rk)))
                }
            case 0x00BD: // MULRK
                if rec.payload.count >= 12,
                   let row = readUInt16LE(rec.payload, at: 0),
                   let firstCol = readUInt16LE(rec.payload, at: 2),
                   let lastCol = readUInt16LE(rec.payload, at: rec.payload.count - 2),
                   lastCol >= firstCol {
                    let count = Int(lastCol - firstCol) + 1
                    for k in 0..<count {
                        let col = Int(firstCol) + k
                        guard col < maxColumnCount else { break }
                        let rkOffset = 4 + k * 6 + 2
                        guard let rk = readUInt32LE(rec.payload, at: rkOffset) else { break }
                        if !appendCell(row: Int(row) + 1, col: col, value: formatExcelNumber(decodeRK(rk))) {
                            break
                        }
                    }
                }
            case 0x0006: // FORMULA
                if rec.payload.count >= 14,
                   let row = readUInt16LE(rec.payload, at: 0),
                   let col = readUInt16LE(rec.payload, at: 2),
                   Int(col) < maxColumnCount {
                    if rec.payload[12] == 0xFF && rec.payload[13] == 0xFF {
                        let tag = rec.payload[6]
                        if tag == 0x00 {
                            // Cached string result lives in a subsequent STRING (0x0207) record.
                            var lookahead = i + 1
                            while lookahead < records.count && lookahead <= i + 3 {
                                let nextRec = records[lookahead]
                                if nextRec.id == 0x0207 { // STRING
                                    if let value = readBIFFLongString(nextRec.payload, at: 0, isBIFF8: isBIFF8, codepage: codepage) {
                                        _ = appendCell(row: Int(row) + 1, col: Int(col), value: value)
                                    }
                                    i = lookahead
                                    break
                                } else if nextRec.id == 0x04BC || nextRec.id == 0x0221 || nextRec.id == 0x0236 {
                                    // SHRFMLA / ARRAY / TABLE may sit between FORMULA and STRING
                                    lookahead += 1
                                } else {
                                    break
                                }
                            }
                        } else if tag == 0x01 {
                            _ = appendCell(row: Int(row) + 1, col: Int(col), value: rec.payload[8] != 0 ? "TRUE" : "FALSE")
                        }
                    } else if let num = readDoubleLE(rec.payload, at: 6) {
                        _ = appendCell(row: Int(row) + 1, col: Int(col), value: formatExcelNumber(num))
                    }
                }
            default:
                break
            }
            i += 1
        }

        return rowMap.keys.sorted().map { rowNumber in
            (rowNumber, rowMap[rowNumber] ?? [])
        }
    }

    private static func readBIFFShortString(_ data: Data, at offset: Int, isBIFF8: Bool, codepage: UInt16) -> String? {
        guard offset < data.count else { return nil }
        let charCount = Int(data[offset])
        if isBIFF8 {
            guard offset + 2 <= data.count else { return nil }
            let isUTF16 = (data[offset + 1] & 0x01) != 0
            let byteCount = charCount * (isUTF16 ? 2 : 1)
            guard offset + 2 + byteCount <= data.count else { return nil }
            let slice = data.subdata(in: (offset + 2)..<(offset + 2 + byteCount))
            if isUTF16 {
                return String(data: slice, encoding: .utf16LittleEndian)
            }
            return String(data: slice, encoding: .isoLatin1)
        } else {
            guard offset + 1 + charCount <= data.count else { return nil }
            return decodeCodepageBytes(data.subdata(in: (offset + 1)..<(offset + 1 + charCount)), codepage: codepage)
        }
    }

    private static func readBIFFLongString(_ data: Data, at offset: Int, isBIFF8: Bool, codepage: UInt16) -> String? {
        guard let charCount16 = readUInt16LE(data, at: offset) else { return nil }
        let charCount = Int(charCount16)
        if isBIFF8 {
            guard offset + 3 <= data.count else { return nil }
            let flags = data[offset + 2]
            let isUTF16 = (flags & 0x01) != 0
            var cursor = offset + 3
            if (flags & 0x08) != 0 { cursor += 2 }
            if (flags & 0x04) != 0 { cursor += 4 }
            let byteCount = charCount * (isUTF16 ? 2 : 1)
            guard cursor + byteCount <= data.count else { return nil }
            let keptChars = min(charCount, maxCellCharacters)
            let keptBytes = keptChars * (isUTF16 ? 2 : 1)
            let slice = data.subdata(in: cursor..<(cursor + keptBytes))
            if isUTF16 {
                return String(data: slice, encoding: .utf16LittleEndian)
            }
            return String(data: slice, encoding: .isoLatin1)
        } else {
            guard offset + 2 + charCount <= data.count else { return nil }
            let keptBytes = min(charCount, maxCellCharacters * 4)
            return decodeCodepageBytes(data.subdata(in: (offset + 2)..<(offset + 2 + keptBytes)), codepage: codepage)
                .map { truncateCell($0, limit: maxCellCharacters) }
        }
    }

    private static func decodeCodepageBytes(_ data: Data, codepage: UInt16) -> String? {
        if codepage == 65001, let s = String(data: data, encoding: .utf8) { return s }
        if codepage == 1200, let s = String(data: data, encoding: .utf16LittleEndian) { return s }
        if codepage == 1252, let s = String(data: data, encoding: .windowsCP1252) { return s }
        #if canImport(CoreFoundation)
        let cfEncoding: CFStringEncoding?
        switch codepage {
        case 936: cfEncoding = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        case 950: cfEncoding = CFStringEncoding(CFStringEncodings.big5.rawValue)
        case 932: cfEncoding = CFStringEncoding(CFStringEncodings.shiftJIS.rawValue)
        case 949: cfEncoding = CFStringEncoding(CFStringEncodings.EUC_KR.rawValue)
        default: cfEncoding = nil
        }
        if let cfEncoding {
            let nsEnc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
            if let s = String(data: data, encoding: nsEnc) { return s }
        }
        #endif
        return decodeText(data) ?? String(data: data, encoding: .isoLatin1)
    }

    private static func readDoubleLE(_ data: Data, at offset: Int) -> Double? {
        guard offset >= 0, offset + 8 <= data.count else { return nil }
        var bits: UInt64 = 0
        for i in 0..<8 {
            bits |= UInt64(data[offset + i]) << (UInt64(i) * 8)
        }
        return Double(bitPattern: bits)
    }

    private static func decodeRK(_ rk: UInt32) -> Double {
        let isDiv100 = (rk & 0x01) != 0
        let isInt = (rk & 0x02) != 0
        var value: Double
        if isInt {
            let signed = Int32(bitPattern: rk) >> 2
            value = Double(signed)
        } else {
            let bits = UInt64(rk & 0xFFFFFFFC) << 32
            value = Double(bitPattern: bits)
        }
        if isDiv100 { value /= 100.0 }
        return value
    }

    private static func formatExcelNumber(_ value: Double) -> String {
        guard value.isFinite else { return "" }
        if value.rounded(.towardZero) == value && abs(value) < 1e15 {
            return String(Int64(value))
        }
        return String(value)
    }
}
