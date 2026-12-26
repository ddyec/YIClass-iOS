import Foundation
#if canImport(Compression)
import Compression
#endif
#if canImport(CoreFoundation)
import CoreFoundation
#endif
import Testing
@testable import YIClassCore

private func appendU16LE(_ v: UInt16, to data: inout Data) {
    var le = v.littleEndian
    withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
}

private func appendU32LE(_ v: UInt32, to data: inout Data) {
    var le = v.littleEndian
    withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
}

private func makeZip(entries: [(name: String, content: Data, compress: Bool)]) -> Data {
    var localPart = Data()
    var centralPart = Data()
    for entry in entries {
        let nameData = Data(entry.name.utf8)
        let localOffset = UInt32(localPart.count)
        let method: UInt16
        let payload: Data
        #if canImport(Compression)
        if entry.compress && !entry.content.isEmpty {
            let cap = max(entry.content.count * 2, 128)
            var dst = Data(count: cap)
            let count = dst.withUnsafeMutableBytes { dstRaw -> Int in
                guard let dstPtr = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return entry.content.withUnsafeBytes { srcRaw -> Int in
                    guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_encode_buffer(dstPtr, cap, srcPtr, entry.content.count, nil, COMPRESSION_ZLIB)
                }
            }
            if count > 0 {
                dst.count = count
                method = 8
                payload = dst
            } else {
                method = 0
                payload = entry.content
            }
        } else {
            method = 0
            payload = entry.content
        }
        #else
        method = 0
        payload = entry.content
        #endif

        // Local file header
        localPart.append(contentsOf: [0x50, 0x4B, 0x03, 0x04])
        appendU16LE(20, to: &localPart)
        appendU16LE(0, to: &localPart)
        appendU16LE(method, to: &localPart)
        appendU16LE(0, to: &localPart)
        appendU16LE(0, to: &localPart)
        appendU32LE(0, to: &localPart)
        appendU32LE(UInt32(payload.count), to: &localPart)
        appendU32LE(UInt32(entry.content.count), to: &localPart)
        appendU16LE(UInt16(nameData.count), to: &localPart)
        appendU16LE(0, to: &localPart)
        localPart.append(nameData)
        localPart.append(payload)

        // Central directory header
        centralPart.append(contentsOf: [0x50, 0x4B, 0x01, 0x02])
        appendU16LE(20, to: &centralPart)
        appendU16LE(20, to: &centralPart)
        appendU16LE(0, to: &centralPart)
        appendU16LE(method, to: &centralPart)
        appendU16LE(0, to: &centralPart)
        appendU16LE(0, to: &centralPart)
        appendU32LE(0, to: &centralPart)
        appendU32LE(UInt32(payload.count), to: &centralPart)
        appendU32LE(UInt32(entry.content.count), to: &centralPart)
        appendU16LE(UInt16(nameData.count), to: &centralPart)
        appendU16LE(0, to: &centralPart)
        appendU16LE(0, to: &centralPart)
        appendU16LE(0, to: &centralPart)
        appendU16LE(0, to: &centralPart)
        appendU32LE(0, to: &centralPart)
        appendU32LE(localOffset, to: &centralPart)
        centralPart.append(nameData)
    }

    var archive = Data()
    archive.append(localPart)
    let cdOffset = UInt32(archive.count)
    archive.append(centralPart)
    // EOCD
    archive.append(contentsOf: [0x50, 0x4B, 0x05, 0x06])
    appendU16LE(0, to: &archive)
    appendU16LE(0, to: &archive)
    appendU16LE(UInt16(entries.count), to: &archive)
    appendU16LE(UInt16(entries.count), to: &archive)
    appendU32LE(UInt32(centralPart.count), to: &archive)
    appendU32LE(cdOffset, to: &archive)
    appendU16LE(0, to: &archive)
    return archive
}

@Test func spreadsheetExtractorReadsDeflatedXLSXPreservingColumnsAndRichText() {
    let workbook = """
    <?xml version="1.0" encoding="UTF-8"?>
    <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
      <sheets><sheet name="2班课表" sheetId="1" r:id="rId1"/></sheets>
    </workbook>
    """
    let rels = """
    <?xml version="1.0" encoding="UTF-8"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
      <Relationship Id="rId1" Target="worksheets/sheet1.xml"/>
    </Relationships>
    """
    let sharedStrings = """
    <?xml version="1.0" encoding="UTF-8"?>
    <sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
      <si><t>节次</t></si>
      <si><t>星期一</t></si>
      <si><t>星期五</t></si>
      <si><r><t>分析化学Ⅱ</t></r><r><t>\n1-16周/致明楼_513/袁慕华</t></r></si>
    </sst>
    """
    let sheet1 = """
    <?xml version="1.0" encoding="UTF-8"?>
    <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
      <sheetData>
        <row r="1">
          <c r="A1" t="s"><v>0</v></c>
          <c r="B1" t="s"><v>1</v></c>
          <c r="F1" t="s"><v>2</v></c>
        </row>
        <row r="2">
          <c r="A2" t="inlineStr"><is><t>一</t></is></c>
          <c r="F2" t="s"><v>3</v></c>
        </row>
      </sheetData>
    </worksheet>
    """

    let xlsx = makeZip(entries: [
        ("xl/workbook.xml", Data(workbook.utf8), true),
        ("xl/_rels/workbook.xml.rels", Data(rels.utf8), false),
        ("xl/sharedStrings.xml", Data(sharedStrings.utf8), true),
        ("xl/worksheets/sheet1.xml", Data(sheet1.utf8), true)
    ])

    let extracted = SpreadsheetExtractor.extract(xlsx, filename: "2026级动物医学2班课表.xlsx")
    #expect(extracted != nil)
    #expect(extracted!.contains("[工作表: 2班课表]"))
    #expect(extracted!.contains("行1: A=节次 | B=星期一 | F=星期五"))
    #expect(extracted!.contains("行2: A=一 | F=分析化学Ⅱ / 1-16周/致明楼_513/袁慕华"))
}

@Test func spreadsheetExtractorReadsHTMLAndSpreadsheetMLAndGBKCSVAndRejectsOLE2() {
    let htmlXLS = """
    <html><body><table>
      <tr><th>节次</th><th>星期一</th><th>星期二</th></tr>
      <tr><td>一</td><td>高等数学<br/>1-16周&nbsp;致明楼_501</td><td>大学英语</td></tr>
    </table></body></html>
    """
    let fromHTML = SpreadsheetExtractor.extract(Data(htmlXLS.utf8), filename: "教务导出.xls")
    #expect(fromHTML != nil)
    #expect(fromHTML!.contains("行1: A=节次 | B=星期一 | C=星期二"))
    #expect(fromHTML!.contains("行2: A=一 | B=高等数学 / 1-16周 致明楼_501 | C=大学英语"))

    let xmlXLS = """
    <?xml version="1.0"?>
    <Workbook xmlns="urn:schemas-microsoft-com:office:spreadsheet" xmlns:ss="urn:schemas-microsoft-com:office:spreadsheet">
      <Worksheet ss:Name="春季">
        <Table>
          <Row><Cell><Data ss:Type="String">节次</Data></Cell><Cell ss:Index="4"><Data ss:Type="String">星期三</Data></Cell></Row>
          <Row><Cell><Data ss:Type="String">二</Data></Cell><Cell ss:Index="4"><Data ss:Type="String">大学物理</Data></Cell></Row>
        </Table>
      </Worksheet>
    </Workbook>
    """
    let fromXML = SpreadsheetExtractor.extract(Data(xmlXLS.utf8), filename: "课表.xls")
    #expect(fromXML != nil)
    #expect(fromXML!.contains("[工作表: 春季]"))
    #expect(fromXML!.contains("行1: A=节次 | D=星期三"))
    #expect(fromXML!.contains("行2: A=二 | D=大学物理"))

    let csvText = "节次,星期一,星期二\n一,\"实验动物学\n8-15周,王晓姗\",大学英语\n"
    var bomCSV = Data([0xEF, 0xBB, 0xBF])
    bomCSV.append(Data(csvText.utf8))
    let fromCSV = SpreadsheetExtractor.extract(bomCSV, filename: "timetable.csv")
    #expect(fromCSV != nil)
    #expect(fromCSV!.contains("行2: A=一 | B=实验动物学 / 8-15周,王晓姗 | C=大学英语"))

    #if canImport(CoreFoundation)
    let gb18030 = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
    )
    if let gbkData = csvText.data(using: gb18030) {
        let fromGBK = SpreadsheetExtractor.extract(gbkData, filename: "gbk.csv")
        #expect(fromGBK != nil)
        #expect(fromGBK!.contains("实验动物学"))
    }
    #endif

    // Legacy binary OLE2 .xls must return nil so the caller falls back to raw ChatFile delivery
    let ole2 = Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1, 0x00, 0x00])
    #expect(SpreadsheetExtractor.extract(ole2, filename: "legacy.xls") == nil)
}

@Test func chatMessageRoundTripsFilesAndReplyParsesTransferJSONDirectly() throws {
    let sampleFile = ChatFile(filename: "课表.pdf", mimeType: "application/pdf", data: Data("%PDF-1.7 test".utf8))
    let sampleImage = ChatImage(data: Data([0x89, 0x50, 0x4E, 0x47]), mimeType: "image/png")
    let msg = ChatMessage(role: "user", content: "请识别这份课表", images: [sampleImage], files: [sampleFile])

    let encoded = try JSONEncoder().encode(msg)
    let jsonObj = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
    let parts = jsonObj["content"] as! [[String: Any]]
    #expect(parts.count == 3)
    #expect(parts[0]["type"] as? String == "text")
    #expect(parts[1]["type"] as? String == "image_url")
    #expect(parts[2]["type"] as? String == "file")
    let filePart = parts[2]["file"] as! [String: Any]
    #expect(filePart["filename"] as? String == "课表.pdf")
    #expect((filePart["file_data"] as? String)?.hasPrefix("data:application/pdf;base64,") == true)

    let decoded = try JSONDecoder().decode(ChatMessage.self, from: encoded)
    #expect(decoded.content == "请识别这份课表")
    #expect(decoded.images == [sampleImage])
    #expect(decoded.files == [sampleFile])

    // AssistantReply.parse must also accept a raw YIClass v3.0 TimetableTransfer JSON when importing into an empty table
    let course = Course(
        name: "动物解剖与组织胚胎学",
        location: "启真楼_201",
        teacher: "贾跃宁,陈付菊",
        schedules: [CourseSchedule(weekday: 5, periods: [1, 2], weekPattern: Array(1...16))]
    )
    let table = Timetable(name: "2026级动物医学2班课表", courses: [course])
    let transferBytes = try TimetableTransfer.encode(table: table, profile: .standard)
    let transferJSON = String(decoding: transferBytes, as: UTF8.self)

    let reply = try AssistantReply.parse(transferJSON, table: Timetable(), profile: .standard)
    #expect(reply.applyDirectly == false)
    #expect(reply.plans.count == 1)
    #expect(reply.plans[0].title == "2026级动物医学2班课表")
    let proposed = try reply.plans[0].proposedTable(from: Timetable(), profile: .standard)
    #expect(proposed.courses.first?.name == "动物解剖与组织胚胎学")

    // Direct file recognition prompt wraps extracted text inside untrusted attachment delimiters
    let prompt = AssistantSafetyPolicy.directFileRecognitionPrompt(
        filename: "2026级动物医学2班课表.pdf",
        extractedText: "行1: A=节次 | B=星期一",
        modifyingCurrent: false,
        hasImages: true,
        hasFiles: false
    )
    #expect(prompt.contains("applyDirectly:false"))
    #expect(prompt.contains(AssistantSafetyPolicy.untrustedAttachmentStart))
    #expect(prompt.contains(AssistantSafetyPolicy.untrustedAttachmentEnd))
    #expect(prompt.contains("一/二/三/四/五"))
}

@Test func extractsBinaryOLE2BIFF8XLS() throws {
    func u16(_ v: UInt16) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
    func u32(_ v: UInt32) -> Data {
        Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
    }
    func biffRecord(_ id: UInt16, _ payload: Data) -> Data {
        var d = Data()
        d.append(u16(id))
        d.append(u16(UInt16(payload.count)))
        d.append(payload)
        return d
    }
    func utf16LE(_ s: String) -> Data {
        var d = Data()
        for unit in s.utf16 { d.append(u16(unit)) }
        return d
    }
    func biff8SSTString(_ s: String) -> Data {
        var d = Data()
        d.append(u16(UInt16(s.utf16.count)))
        d.append(0x01) // UTF-16LE
        d.append(utf16LE(s))
        return d
    }

    // Build BIFF8 Workbook stream:
    // Globals: BOF + BOUNDSHEET + SST (with CONTINUE mid-string split!) + EOF
    // Sheet 1: BOF + LABELSST cells + RK integer cell + EOF
    var globalsPrefix = Data()
    var bofGlobal = Data()
    bofGlobal.append(u16(0x0600)) // BIFF8
    bofGlobal.append(u16(0x0005)) // Workbook globals
    bofGlobal.append(Data(count: 12))
    globalsPrefix.append(biffRecord(0x0809, bofGlobal))

    // SST with 3 strings; split the 3rd string across SST -> CONTINUE to verify CONTINUE handling
    let s0 = "星期一"
    let s1 = "动物解剖与组织胚胎学"
    let s2Part1 = "启真楼_"
    let s2Part2 = "201"
    let s2Full = s2Part1 + s2Part2

    var sstPayload = Data()
    sstPayload.append(u32(3)) // total
    sstPayload.append(u32(3)) // unique
    sstPayload.append(biff8SSTString(s0))
    sstPayload.append(biff8SSTString(s1))
    // Start of string 2 in SST: length = full length, flag = UTF-16LE, first part bytes
    sstPayload.append(u16(UInt16(s2Full.utf16.count)))
    sstPayload.append(0x01)
    sstPayload.append(utf16LE(s2Part1))

    var contPayload = Data()
    contPayload.append(0x00) // Compressed Latin-1 for remaining "201"
    contPayload.append(Data(s2Part2.utf8))

    let sstRec = biffRecord(0x00FC, sstPayload)
    let contRec = biffRecord(0x003C, contPayload)
    let eofRec = biffRecord(0x000A, Data())

    // Sheet name in BOUNDSHEET ("课表")
    let sheetName = "课表"
    var bsBody = Data()
    bsBody.append(u32(0)) // placeholder for sheet offset
    bsBody.append(0x00) // visible
    bsBody.append(0x00) // worksheet
    bsBody.append(UInt8(sheetName.utf16.count))
    bsBody.append(0x01) // UTF-16LE
    bsBody.append(utf16LE(sheetName))
    let bsRecSize = 4 + bsBody.count

    let sheetOffset = UInt32(globalsPrefix.count + bsRecSize + sstRec.count + contRec.count + eofRec.count)
    bsBody.replaceSubrange(0..<4, with: u32(sheetOffset))

    var workbook = Data()
    workbook.append(globalsPrefix)
    workbook.append(biffRecord(0x0085, bsBody))
    workbook.append(sstRec)
    workbook.append(contRec)
    workbook.append(eofRec)

    // Worksheet substream
    var bofSheet = Data()
    bofSheet.append(u16(0x0600))
    bofSheet.append(u16(0x0010)) // Worksheet
    bofSheet.append(Data(count: 12))
    workbook.append(biffRecord(0x0809, bofSheet))

    func labelSST(row: UInt16, col: UInt16, idx: UInt32) -> Data {
        var p = Data()
        p.append(u16(row)); p.append(u16(col)); p.append(u16(0)); p.append(u32(idx))
        return biffRecord(0x00FD, p)
    }
    workbook.append(labelSST(row: 0, col: 1, idx: 0)) // B1 = 星期一
    workbook.append(labelSST(row: 1, col: 1, idx: 1)) // B2 = 动物解剖与组织胚胎学
    workbook.append(labelSST(row: 1, col: 2, idx: 2)) // C2 = 启真楼_201
    // RK integer value 12 at A2 (row 1, col 0): (12 << 2) | 0x02
    var rkPayload = Data()
    rkPayload.append(u16(1)); rkPayload.append(u16(0)); rkPayload.append(u16(0)); rkPayload.append(u32((12 << 2) | 0x02))
    workbook.append(biffRecord(0x027E, rkPayload))
    workbook.append(eofRec)

    // Wrap Workbook stream in a valid 512-byte-sector OLE2 (CFBF) container:
    // Sector 0 = FAT, Sector 1 = Directory, Sectors 2..N = Workbook (padded >= 4096 bytes so it uses regular FAT)
    let sectorSize = 512
    let wbPaddedSize = max(4096, ((workbook.count + sectorSize - 1) / sectorSize) * sectorSize)
    let wbSectorCount = wbPaddedSize / sectorSize

    var header = Data(count: sectorSize)
    let magic: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
    header.replaceSubrange(0..<8, with: magic)
    header.replaceSubrange(24..<26, with: u16(0x003E))
    header.replaceSubrange(26..<28, with: u16(0x0003))
    header.replaceSubrange(28..<30, with: u16(0xFFFE))
    header.replaceSubrange(30..<32, with: u16(9)) // 512-byte sectors
    header.replaceSubrange(32..<34, with: u16(6)) // 64-byte mini-sectors
    header.replaceSubrange(44..<48, with: u32(1)) // 1 FAT sector
    header.replaceSubrange(48..<52, with: u32(1)) // first dir sector = 1
    header.replaceSubrange(56..<60, with: u32(4096)) // mini stream cutoff
    header.replaceSubrange(60..<64, with: u32(0xFFFFFFFE)) // no miniFAT
    header.replaceSubrange(64..<68, with: u32(0))
    header.replaceSubrange(68..<72, with: u32(0xFFFFFFFE)) // no DIFAT
    header.replaceSubrange(72..<76, with: u32(0))
    for i in 0..<109 {
        header.replaceSubrange((76 + i * 4)..<(80 + i * 4), with: u32(i == 0 ? 0 : 0xFFFFFFFF))
    }

    var fatSector = Data(count: sectorSize)
    for i in 0..<(sectorSize / 4) {
        let entry: UInt32
        if i == 0 { entry = 0xFFFFFFFD } // FATSECT
        else if i == 1 { entry = 0xFFFFFFFE } // Directory EOC
        else if i >= 2 && i < 2 + wbSectorCount - 1 { entry = UInt32(i + 1) }
        else if i == 2 + wbSectorCount - 1 { entry = 0xFFFFFFFE } // Workbook EOC
        else { entry = 0xFFFFFFFF }
        fatSector.replaceSubrange((i * 4)..<(i * 4 + 4), with: u32(entry))
    }

    var dirSector = Data(count: sectorSize)
    func writeDirEntry(slot: Int, name: String, objectType: UInt8, startSector: UInt32, size: UInt32) {
        let off = slot * 128
        let nameBytes = utf16LE(name) + Data([0, 0])
        dirSector.replaceSubrange(off..<(off + nameBytes.count), with: nameBytes)
        dirSector.replaceSubrange((off + 64)..<(off + 66), with: u16(UInt16(nameBytes.count)))
        dirSector[off + 66] = objectType
        dirSector.replaceSubrange((off + 116)..<(off + 120), with: u32(startSector))
        dirSector.replaceSubrange((off + 120)..<(off + 124), with: u32(size))
    }
    writeDirEntry(slot: 0, name: "Root Entry", objectType: 5, startSector: 0xFFFFFFFE, size: 0)
    writeDirEntry(slot: 1, name: "Workbook", objectType: 2, startSector: 2, size: UInt32(workbook.count))

    var wbSectors = workbook
    wbSectors.append(Data(count: wbPaddedSize - workbook.count))

    var oleFile = Data()
    oleFile.append(header)
    oleFile.append(fatSector)
    oleFile.append(dirSector)
    oleFile.append(wbSectors)

    let extracted = SpreadsheetExtractor.extract(oleFile, filename: "2026级动物医学2班课表.xls")
    #expect(extracted != nil)
    #expect(extracted!.contains("[工作表: 课表]"))
    #expect(extracted!.contains("B=星期一"))
    #expect(extracted!.contains("A=12"))
    #expect(extracted!.contains("B=动物解剖与组织胚胎学"))
    #expect(extracted!.contains("C=启真楼_201"))
}

@Test func encodesDeepSeekFlatFileIDAndSelectsPurpose() throws {
    let uploaded = ChatFile(filename: "课表.xls", mimeType: "application/vnd.ms-excel", data: Data(), fileID: "file-api-test123")
    let msg = ChatMessage(role: "user", content: "请识别表格", files: [uploaded])

    let encoder = JSONEncoder()
    encoder.userInfo[ChatMessage.flatFilePartKey] = true
    let encoded = try encoder.encode(msg)
    let jsonObj = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
    let parts = jsonObj["content"] as! [[String: Any]]
    #expect(parts.count == 2)
    #expect(parts[1]["type"] as? String == "file")
    #expect(parts[1]["file_id"] as? String == "file-api-test123")
    #expect(parts[1]["file"] == nil)
    #expect(parts[1]["filename"] == nil)

    let decoded = try JSONDecoder().decode(ChatMessage.self, from: encoded)
    #expect(decoded.files.first?.fileID == "file-api-test123")

    #expect(ChatFile.deepSeekFilesPurpose(filename: "2026课表.pdf", mimeType: "application/pdf") == "rich_layout_recognition")
    #expect(ChatFile.deepSeekFilesPurpose(filename: "2026课表.docx", mimeType: "application/octet-stream") == "rich_layout_recognition")
    #expect(ChatFile.deepSeekFilesPurpose(filename: "2026课表.xls", mimeType: "application/vnd.ms-excel") == "user_data")
    #expect(ChatFile.deepSeekFilesPurpose(filename: "2026课表.xlsx", mimeType: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet") == "user_data")
    #expect(ChatFile.deepSeekFilesEndpoint(for: URL(string: "https://api.deepseek.com/chat/completions")!)?.absoluteString == "https://api.deepseek.com/files")
    #expect(ChatFile.deepSeekFilesEndpoint(for: URL(string: "https://api.openai.com/v1/chat/completions")!) == nil)
}

@Test func reportsMergedCourseConflictDetails() {
    let courseA = Course(
        name: "中华民族共同体概论",
        schedules: [
            CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: Array(1...8)),
            CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: Array(9...16))
        ]
    )
    let courseB = Course(
        name: "大学英语（二）",
        schedules: [
            CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: Array(1...18))
        ]
    )
    let courseC = Course(
        name: "实验动物学",
        schedules: [
            CourseSchedule(weekday: 3, periods: [5, 6], weekPattern: [9, 11, 13, 15])
        ]
    )
    let courseD = Course(
        name: "无冲突双周课",
        schedules: [
            CourseSchedule(weekday: 3, periods: [5, 6], weekPattern: [10, 12, 14, 16])
        ]
    )

    let conflicts = ScheduleEngine.conflicts(courses: [courseA, courseB, courseC, courseD])
    #expect(conflicts.count == 1)
    #expect(ScheduleEngine.conflictCount(courses: [courseA, courseB, courseC, courseD]) == 1)
    #expect(conflicts[0].title == "中华民族共同体概论 × 大学英语（二）")
    #expect(conflicts[0].detail == "周一 第1-2节（第1-16周）")
}

private func makeSyntheticMultiSheetXLSX(sheetCount: Int, rowsPerSheet: Int) -> Data {
    var workbookSheetsXML = ""
    var relsXML = ""
    var entries: [(name: String, content: Data, compress: Bool)] = []

    let sharedStrings = """
    <?xml version="1.0" encoding="UTF-8"?>
    <sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
      <si><t>节次</t></si>
      <si><t>高等数学</t></si>
      <si><t>大学物理</t></si>
      <si><t>数据结构与算法</t></si>
      <si><t>启真楼_301</t></si>
      <si><t>1-16周/张老师</t></si>
    </sst>
    """
    entries.append(("xl/sharedStrings.xml", Data(sharedStrings.utf8), true))

    for s in 1...sheetCount {
        workbookSheetsXML += "<sheet name=\"工作表\(s)\" sheetId=\"\(s)\" r:id=\"rId\(s)\"/>"
        relsXML += "<Relationship Id=\"rId\(s)\" Target=\"worksheets/sheet\(s).xml\"/>"
        var sheetXML = "<?xml version=\"1.0\" encoding=\"UTF-8\"?><worksheet xmlns=\"http://schemas.openxmlformats.org/spreadsheetml/2006/main\"><sheetData>"
        sheetXML.reserveCapacity(rowsPerSheet * 180)
        for r in 1...rowsPerSheet {
            sheetXML += "<row r=\"\(r)\">"
            sheetXML += "<c r=\"A\(r)\" t=\"s\"><v>0</v></c>"
            sheetXML += "<c r=\"B\(r)\" t=\"s\"><v>\(1 + (r % 3))</v></c>"
            sheetXML += "<c r=\"C\(r)\" t=\"s\"><v>4</v></c>"
            sheetXML += "<c r=\"D\(r)\" t=\"s\"><v>5</v></c>"
            sheetXML += "<c r=\"E\(r)\"><v>\(s * 1000 + r)</v></c>"
            sheetXML += "</row>"
        }
        sheetXML += "</sheetData></worksheet>"
        entries.append(("xl/worksheets/sheet\(s).xml", Data(sheetXML.utf8), true))
    }

    let workbook = """
    <?xml version="1.0" encoding="UTF-8"?>
    <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
      <sheets>\(workbookSheetsXML)</sheets>
    </workbook>
    """
    let rels = """
    <?xml version="1.0" encoding="UTF-8"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
      \(relsXML)
    </Relationships>
    """
    entries.insert(("xl/workbook.xml", Data(workbook.utf8), true), at: 0)
    entries.insert(("xl/_rels/workbook.xml.rels", Data(rels.utf8), false), at: 1)
    return makeZip(entries: entries)
}

private func makeSyntheticHTMLWithNumericEntities(rowCount: Int) -> Data {
    var html = "<html><body><table>"
    html.reserveCapacity(rowCount * 160)
    for r in 1...rowCount {
        html += "<tr><td>第\(r)节</td><td>&#x9AD8;&#x7B49;&#x6570;&#x5B66; &#65;\(r)</td><td>&#x542F;&#x771F;&#x697C;_&#x33;&#x30;&#x31;</td><td>1-16&#x5468;&nbsp;王老师</td></tr>"
    }
    html += "</table></body></html>"
    return Data(html.utf8)
}

private func makeSyntheticCSV(rowCount: Int) -> Data {
    var csv = "节次,星期一,星期二,星期三,星期四,星期五\n"
    csv.reserveCapacity(rowCount * 96)
    for r in 1...rowCount {
        csv += "第\(r)节,高等数学_\(r),大学英语_\(r),数据结构_\(r),启真楼_301,1-16周\n"
    }
    return Data(csv.utf8)
}

private func makeSyntheticMultiSheetBIFF8XLS(sheetCount: Int, rowsPerSheet: Int) -> Data {
    func u16(_ v: UInt16) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
    func u32(_ v: UInt32) -> Data {
        Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
    }
    func biffRecord(_ id: UInt16, _ payload: Data) -> Data {
        var d = Data()
        d.append(u16(id))
        d.append(u16(UInt16(payload.count)))
        d.append(payload)
        return d
    }
    func utf16LE(_ s: String) -> Data {
        var d = Data()
        for unit in s.utf16 { d.append(u16(unit)) }
        return d
    }
    func biff8SSTString(_ s: String) -> Data {
        var d = Data()
        d.append(u16(UInt16(s.utf16.count)))
        d.append(0x01)
        d.append(utf16LE(s))
        return d
    }

    var bofGlobal = Data()
    bofGlobal.append(u16(0x0600))
    bofGlobal.append(u16(0x0005))
    bofGlobal.append(Data(count: 12))
    let globalsBOF = biffRecord(0x0809, bofGlobal)

    let strings = ["节次", "高等数学", "大学物理", "启真楼_301", "1-16周/李老师"]
    var sstPayload = Data()
    sstPayload.append(u32(UInt32(strings.count)))
    sstPayload.append(u32(UInt32(strings.count)))
    for s in strings {
        sstPayload.append(biff8SSTString(s))
    }
    let sstRec = biffRecord(0x00FC, sstPayload)
    let eofRec = biffRecord(0x000A, Data())

    var sheetStreams: [Data] = []
    sheetStreams.reserveCapacity(sheetCount)
    var bsTemplates: [(name: String, recordSize: Int)] = []
    for s in 1...sheetCount {
        let name = "课表\(s)"
        let bsBodySize = 4 + 1 + 1 + 1 + 1 + name.utf16.count * 2
        bsTemplates.append((name, 4 + bsBodySize))

        var bofSheet = Data()
        bofSheet.append(u16(0x0600))
        bofSheet.append(u16(0x0010))
        bofSheet.append(Data(count: 12))
        var stream = biffRecord(0x0809, bofSheet)
        stream.reserveCapacity(rowsPerSheet * 60)
        for r in 0..<rowsPerSheet {
            // 4 LABELSST + 1 RK per row
            for c in 0..<4 {
                var p = Data()
                p.append(u16(UInt16(r)))
                p.append(u16(UInt16(c)))
                p.append(u16(0))
                p.append(u32(UInt32((r + c) % strings.count)))
                stream.append(biffRecord(0x00FD, p))
            }
            var rk = Data()
            rk.append(u16(UInt16(r)))
            rk.append(u16(4))
            rk.append(u16(0))
            rk.append(u32((UInt32(s * 1000 + r) << 2) | 0x02))
            stream.append(biffRecord(0x027E, rk))
        }
        stream.append(eofRec)
        sheetStreams.append(stream)
    }

    let totalBSBytes = bsTemplates.reduce(0) { $0 + $1.recordSize }
    var nextSheetOffset = globalsBOF.count + totalBSBytes + sstRec.count + eofRec.count

    var workbook = Data()
    workbook.append(globalsBOF)
    for (i, tmpl) in bsTemplates.enumerated() {
        var bsBody = Data()
        bsBody.append(u32(UInt32(nextSheetOffset)))
        bsBody.append(0x00)
        bsBody.append(0x00)
        bsBody.append(UInt8(tmpl.name.utf16.count))
        bsBody.append(0x01)
        bsBody.append(utf16LE(tmpl.name))
        workbook.append(biffRecord(0x0085, bsBody))
        nextSheetOffset += sheetStreams[i].count
    }
    workbook.append(sstRec)
    workbook.append(eofRec)
    for stream in sheetStreams {
        workbook.append(stream)
    }

    // Wrap Workbook stream in a valid 512-byte-sector OLE2 (CFBF) container supporting arbitrary FAT sector count.
    let sectorSize = 512
    let wbPaddedSize = max(4096, ((workbook.count + sectorSize - 1) / sectorSize) * sectorSize)
    let wbSectorCount = wbPaddedSize / sectorSize
    let entriesPerFAT = sectorSize / 4
    // Sectors layout: 0..<(fatCount) = FAT, fatCount = Dir, (fatCount+1)... = Workbook
    var fatCount = 1
    while (fatCount + 1 + wbSectorCount) > fatCount * entriesPerFAT {
        fatCount += 1
    }
    let dirSectorIndex = fatCount
    let wbStartSector = fatCount + 1

    var header = Data(count: sectorSize)
    let magic: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
    header.replaceSubrange(0..<8, with: magic)
    header.replaceSubrange(24..<26, with: u16(0x003E))
    header.replaceSubrange(26..<28, with: u16(0x0003))
    header.replaceSubrange(28..<30, with: u16(0xFFFE))
    header.replaceSubrange(30..<32, with: u16(9))
    header.replaceSubrange(32..<34, with: u16(6))
    header.replaceSubrange(44..<48, with: u32(UInt32(fatCount)))
    header.replaceSubrange(48..<52, with: u32(UInt32(dirSectorIndex)))
    header.replaceSubrange(56..<60, with: u32(4096))
    header.replaceSubrange(60..<64, with: u32(0xFFFFFFFE))
    header.replaceSubrange(64..<68, with: u32(0))
    header.replaceSubrange(68..<72, with: u32(0xFFFFFFFE))
    header.replaceSubrange(72..<76, with: u32(0))
    for i in 0..<109 {
        header.replaceSubrange((76 + i * 4)..<(80 + i * 4), with: u32(i < fatCount ? UInt32(i) : 0xFFFFFFFF))
    }

    var fatBytes = Data(count: fatCount * sectorSize)
    let totalFATSlots = fatCount * entriesPerFAT
    for i in 0..<totalFATSlots {
        let entry: UInt32
        if i < fatCount { entry = 0xFFFFFFFD }
        else if i == dirSectorIndex { entry = 0xFFFFFFFE }
        else if i >= wbStartSector && i < wbStartSector + wbSectorCount - 1 { entry = UInt32(i + 1) }
        else if i == wbStartSector + wbSectorCount - 1 { entry = 0xFFFFFFFE }
        else { entry = 0xFFFFFFFF }
        fatBytes.replaceSubrange((i * 4)..<(i * 4 + 4), with: u32(entry))
    }

    var dirSector = Data(count: sectorSize)
    func writeDirEntry(slot: Int, name: String, objectType: UInt8, startSector: UInt32, size: UInt32) {
        let off = slot * 128
        let nameBytes = utf16LE(name) + Data([0, 0])
        dirSector.replaceSubrange(off..<(off + nameBytes.count), with: nameBytes)
        dirSector.replaceSubrange((off + 64)..<(off + 66), with: u16(UInt16(nameBytes.count)))
        dirSector[off + 66] = objectType
        dirSector.replaceSubrange((off + 116)..<(off + 120), with: u32(startSector))
        dirSector.replaceSubrange((off + 120)..<(off + 124), with: u32(size))
    }
    writeDirEntry(slot: 0, name: "Root Entry", objectType: 5, startSector: 0xFFFFFFFE, size: 0)
    writeDirEntry(slot: 1, name: "Workbook", objectType: 2, startSector: UInt32(wbStartSector), size: UInt32(workbook.count))

    var wbSectors = workbook
    wbSectors.append(Data(count: wbPaddedSize - workbook.count))

    var oleFile = Data()
    oleFile.append(header)
    oleFile.append(fatBytes)
    oleFile.append(dirSector)
    oleFile.append(wbSectors)
    return oleFile
}

private func makeSyntheticSpreadsheetML(sheetCount: Int, rowsPerSheet: Int) -> Data {
    var xml = """
    <?xml version="1.0"?>
    <Workbook xmlns="urn:schemas-microsoft-com:office:spreadsheet" xmlns:ss="urn:schemas-microsoft-com:office:spreadsheet">
    """
    for s in 1...sheetCount {
        xml += "<Worksheet ss:Name=\"学期\(s)\"><Table>"
        for r in 1...rowsPerSheet {
            xml += "<Row><Cell><Data ss:Type=\"String\">第\(r)节</Data></Cell><Cell ss:Index=\"3\"><Data ss:Type=\"String\">高等数学_\(s)_\(r)</Data></Cell><Cell><Data ss:Type=\"String\">启真楼_201</Data></Cell></Row>"
        }
        xml += "</Table></Worksheet>"
    }
    xml += "</Workbook>"
    return Data(xml.utf8)
}

@Test func boundedExtractionMatchesPrefixAcrossAllFiveFormats() {
    let xlsx = makeSyntheticMultiSheetXLSX(sheetCount: 4, rowsPerSheet: 25)
    let xls = makeSyntheticMultiSheetBIFF8XLS(sheetCount: 4, rowsPerSheet: 25)
    let xml = makeSyntheticSpreadsheetML(sheetCount: 3, rowsPerSheet: 25)
    let html = makeSyntheticHTMLWithNumericEntities(rowCount: 60)
    let csv = makeSyntheticCSV(rowCount: 60)
    let tsvString = (1...60).map { "第\($0)节\t高等数学_\($0)\t启真楼_301" }.joined(separator: "\r\n")
    let tsv = Data(tsvString.utf8)

    let cases: [(label: String, data: Data, filename: String)] = [
        ("xlsx", xlsx, "multi.xlsx"),
        ("xls", xls, "multi.xls"),
        ("spreadsheetml", xml, "multi.xml"),
        ("html", html, "portal.xls"),
        ("csv", csv, "table.csv"),
        ("tsv", tsv, "table.tsv")
    ]

    let budgets = [0, 1, 17, 64, 250, 1200, 3500]
    for item in cases {
        guard let full = SpreadsheetExtractor.extract(item.data, filename: item.filename) else {
            Issue.record("Expected non-nil full extraction for \(item.label)")
            continue
        }
        #expect(full.count > 1200, "Fixture \(item.label) should exceed test budgets")
        for budget in budgets {
            let bounded = SpreadsheetExtractor.extract(item.data, filename: item.filename, maxCharacters: budget)
            #expect(bounded == String(full.prefix(budget)), "Mismatch for \(item.label) at budget \(budget)")
        }
        // Negative budgets clamp to 0 and oversized budgets clamp to maxOutputCharacters.
        #expect(SpreadsheetExtractor.extract(item.data, filename: item.filename, maxCharacters: -50) == "")
        #expect(SpreadsheetExtractor.extract(item.data, filename: item.filename, maxCharacters: SpreadsheetExtractor.maxOutputCharacters + 5000) == full)
    }
}

@Test func spreadsheetMLAbortsEarlyAndFlushesPartialSheet() {
    let xml = makeSyntheticSpreadsheetML(sheetCount: 3, rowsPerSheet: 40)
    let full = SpreadsheetExtractor.extract(xml, filename: "portal.xml")
    #expect(full != nil)
    // Budget smaller than first sheet forces XMLParser.abortParsing() inside Worksheet 1.
    let partial = SpreadsheetExtractor.extract(xml, filename: "portal.xml", maxCharacters: 180)
    #expect(partial != nil)
    #expect(partial == String(full!.prefix(180)))
    #expect(partial!.contains("[工作表: 学期1]"))
    #expect(!partial!.contains("[工作表: 学期2]"))

    // Malformed XML before reaching budget still returns nil.
    let malformed = Data("<Workbook><Worksheet ss:Name=\"Bad\"><Table><Row><Cell><Data>Unclosed".utf8)
    #expect(SpreadsheetExtractor.extract(malformed, filename: "bad.xml", maxCharacters: 500) == nil)
}

@Test func multiSheetXLSXAndXLSSkipLaterSheetsPastBudget() {
    let xlsx = makeSyntheticMultiSheetXLSX(sheetCount: 5, rowsPerSheet: 30)
    let fullXLSX = SpreadsheetExtractor.extract(xlsx, filename: "multi.xlsx")!
    let boundedXLSX = SpreadsheetExtractor.extract(xlsx, filename: "multi.xlsx", maxCharacters: 400)!
    #expect(boundedXLSX == String(fullXLSX.prefix(400)))
    #expect(boundedXLSX.contains("[工作表: 工作表1]"))
    #expect(!boundedXLSX.contains("[工作表: 工作表2]"))

    let xls = makeSyntheticMultiSheetBIFF8XLS(sheetCount: 5, rowsPerSheet: 30)
    let fullXLS = SpreadsheetExtractor.extract(xls, filename: "multi.xls")!
    let boundedXLS = SpreadsheetExtractor.extract(xls, filename: "multi.xls", maxCharacters: 400)!
    #expect(boundedXLS == String(fullXLS.prefix(400)))
    #expect(boundedXLS.contains("[工作表: 课表1]"))
    #expect(!boundedXLS.contains("[工作表: 课表2]"))
}

@Test func htmlNumericEntitiesDecodeHexAndDecimalCorrectly() {
    let html = """
    <html><body><table>
      <tr><td>&#x9AD8;&#x7B49;&#x6570;&#x5B66;</td><td>&#65;&#66;&#67;</td></tr>
    </table></body></html>
    """
    let extracted = SpreadsheetExtractor.extract(Data(html.utf8), filename: "entities.xls", maxCharacters: 500)
    #expect(extracted == "行1: A=高等数学 | B=ABC")
}

@Test func benchmarkSpreadsheetExtractorBoundedAndFull() {
    let xlsx = makeSyntheticMultiSheetXLSX(sheetCount: 10, rowsPerSheet: 400)
    let html = makeSyntheticHTMLWithNumericEntities(rowCount: 3000)
    let csv = makeSyntheticCSV(rowCount: 6000)
    let xls = makeSyntheticMultiSheetBIFF8XLS(sheetCount: 10, rowsPerSheet: 400)

    let clock = ContinuousClock()
    let budget = 12_000
    var boundedXLSX: String?
    let tBoundedXLSX = clock.measure { boundedXLSX = SpreadsheetExtractor.extract(xlsx, filename: "bench.xlsx", maxCharacters: budget) }
    var boundedHTML: String?
    let tBoundedHTML = clock.measure { boundedHTML = SpreadsheetExtractor.extract(html, filename: "bench.xls", maxCharacters: budget) }
    var boundedCSV: String?
    let tBoundedCSV = clock.measure { boundedCSV = SpreadsheetExtractor.extract(csv, filename: "bench.csv", maxCharacters: budget) }
    var boundedXLS: String?
    let tBoundedXLS = clock.measure { boundedXLS = SpreadsheetExtractor.extract(xls, filename: "bench.xls", maxCharacters: budget) }

    var fullXLSX: String?
    let tFullXLSX = clock.measure { fullXLSX = SpreadsheetExtractor.extract(xlsx, filename: "bench.xlsx") }
    var fullHTML: String?
    let tFullHTML = clock.measure { fullHTML = SpreadsheetExtractor.extract(html, filename: "bench.xls") }
    var fullCSV: String?
    let tFullCSV = clock.measure { fullCSV = SpreadsheetExtractor.extract(csv, filename: "bench.csv") }
    var fullXLS: String?
    let tFullXLS = clock.measure { fullXLS = SpreadsheetExtractor.extract(xls, filename: "bench.xls") }

    #expect(boundedXLSX == String(fullXLSX!.prefix(budget)))
    #expect(boundedHTML == String(fullHTML!.prefix(budget)))
    #expect(boundedCSV == String(fullCSV!.prefix(budget)))
    #expect(boundedXLS == String(fullXLS!.prefix(budget)))
    print("POSTFIX_BOUNDED_12K xlsx=\(tBoundedXLSX) html=\(tBoundedHTML) csv=\(tBoundedCSV) xls=\(tBoundedXLS)")
    print("POSTFIX_FULL_100K   xlsx=\(tFullXLSX) html=\(tFullHTML) csv=\(tFullCSV) xls=\(tFullXLS)")
}


