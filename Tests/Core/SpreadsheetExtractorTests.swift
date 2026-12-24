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
