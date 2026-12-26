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

@Test func spreadsheetExtractorHandlesOutOfRangeXMLRowAndColumnIndicesWithoutOverflow() {
    // 1. OOXML .xlsx with Int.max, zero, negative, non-numeric, and maxRowCount rows followed by unindexed rows,
    // plus boundary column BL (64) followed by an unindexed cell and out-of-range cell reference.
    let workbook = """
    <?xml version="1.0" encoding="UTF-8"?>
    <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
      <sheets><sheet name="边界测试" sheetId="1" r:id="rId1"/></sheets>
    </workbook>
    """
    let rels = """
    <?xml version="1.0" encoding="UTF-8"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
      <Relationship Id="rId1" Target="worksheets/sheet1.xml"/>
    </Relationships>
    """
    let sheet1 = """
    <?xml version="1.0" encoding="UTF-8"?>
    <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
      <sheetData>
        <row r="9223372036854775807">
          <c r="A1" t="inlineStr"><is><t>OverflowRow</t></is></c>
        </row>
        <row>
          <c r="A2" t="inlineStr"><is><t>AfterOverflowRow</t></is></c>
        </row>
        <row r="0">
          <c r="A1" t="inlineStr"><is><t>ZeroRow</t></is></c>
        </row>
        <row r="-5">
          <c r="A1" t="inlineStr"><is><t>NegativeRow</t></is></c>
        </row>
        <row r="abc">
          <c r="A1" t="inlineStr"><is><t>NonNumericRow</t></is></c>
        </row>
        <row r="1">
          <c r="A1" t="inlineStr"><is><t>正常课程</t></is></c>
          <c r="BL1" t="inlineStr"><is><t>第64列</t></is></c>
          <c t="inlineStr"><is><t>第65列越界</t></is></c>
          <c r="BM1" t="inlineStr"><is><t>显式越界列</t></is></c>
        </row>
        <row r="1048576">
          <c r="A1048576" t="inlineStr"><is><t>最大有效行</t></is></c>
        </row>
        <row>
          <c r="A1" t="inlineStr"><is><t>超出最大行后未索引</t></is></c>
        </row>
      </sheetData>
    </worksheet>
    """

    let xlsx = makeZip(entries: [
        ("xl/workbook.xml", Data(workbook.utf8), true),
        ("xl/_rels/workbook.xml.rels", Data(rels.utf8), false),
        ("xl/worksheets/sheet1.xml", Data(sheet1.utf8), true)
    ])

    let extractedXLSX = SpreadsheetExtractor.extract(xlsx, filename: "overflow.xlsx")
    #expect(extractedXLSX != nil)
    #expect(extractedXLSX!.contains("[工作表: 边界测试]"))
    #expect(extractedXLSX!.contains("行1: A=正常课程 | BL=第64列"))
    #expect(extractedXLSX!.contains("行1048576: A=最大有效行"))
    #expect(!extractedXLSX!.contains("OverflowRow"))
    #expect(!extractedXLSX!.contains("ZeroRow"))
    #expect(!extractedXLSX!.contains("NegativeRow"))
    #expect(!extractedXLSX!.contains("第65列越界"))
    #expect(!extractedXLSX!.contains("显式越界列"))
    #expect(!extractedXLSX!.contains("超出最大行后未索引"))

    // 2. SpreadsheetML .xls with Int.max, zero, negative, non-numeric, and boundary Row/Cell ss:Index values
    // followed by unindexed Row/Cell elements and subsequent valid cells.
    let xmlXLS = """
    <?xml version="1.0"?>
    <Workbook xmlns="urn:schemas-microsoft-com:office:spreadsheet" xmlns:ss="urn:schemas-microsoft-com:office:spreadsheet">
      <Worksheet ss:Name="边界XML">
        <Table>
          <Row ss:Index="9223372036854775807">
            <Cell><Data ss:Type="String">OverflowRow</Data></Cell>
          </Row>
          <Row>
            <Cell><Data ss:Type="String">AfterOverflowRow</Data></Cell>
          </Row>
          <Row ss:Index="0">
            <Cell><Data ss:Type="String">ZeroRow</Data></Cell>
          </Row>
          <Row ss:Index="-3">
            <Cell><Data ss:Type="String">NegativeRow</Data></Cell>
          </Row>
          <Row ss:Index="1">
            <Cell ss:Index="9223372036854775807"><Data ss:Type="String">OverflowCell</Data></Cell>
            <Cell><Data ss:Type="String">AfterOverflowCell</Data></Cell>
            <Cell ss:Index="0"><Data ss:Type="String">ZeroCell</Data></Cell>
            <Cell ss:Index="-2"><Data ss:Type="String">NegativeCell</Data></Cell>
            <Cell ss:Index="1"><Data ss:Type="String">有效A1</Data></Cell>
            <Cell ss:Index="64"><Data ss:Type="String">有效BL1</Data></Cell>
            <Cell><Data ss:Type="String">越界列65</Data></Cell>
          </Row>
          <Row>
            <Cell><Data ss:Type="String">顺序行2</Data></Cell>
          </Row>
          <Row ss:Index="1048576">
            <Cell><Data ss:Type="String">最大行</Data></Cell>
          </Row>
          <Row>
            <Cell><Data ss:Type="String">超限行</Data></Cell>
          </Row>
        </Table>
      </Worksheet>
    </Workbook>
    """

    let extractedXML = SpreadsheetExtractor.extract(Data(xmlXLS.utf8), filename: "overflow.xls")
    #expect(extractedXML != nil)
    #expect(extractedXML!.contains("[工作表: 边界XML]"))
    #expect(extractedXML!.contains("行1: A=有效A1 | BL=有效BL1"))
    #expect(extractedXML!.contains("行2: A=顺序行2"))
    #expect(extractedXML!.contains("行1048576: A=最大行"))
    #expect(!extractedXML!.contains("OverflowRow"))
    #expect(!extractedXML!.contains("AfterOverflowRow"))
    #expect(!extractedXML!.contains("ZeroRow"))
    #expect(!extractedXML!.contains("NegativeRow"))
    #expect(!extractedXML!.contains("OverflowCell"))
    #expect(!extractedXML!.contains("AfterOverflowCell"))
    #expect(!extractedXML!.contains("ZeroCell"))
    #expect(!extractedXML!.contains("NegativeCell"))
    #expect(!extractedXML!.contains("越界列65"))
    #expect(!extractedXML!.contains("超限行"))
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

    // Verify mutations of this otherwise valid OLE2 workbook are rejected:

    // 1. Duplicate FAT sector ID in header DIFAT ([0, 0]).
    var dupHeaderFAT = oleFile
    dupHeaderFAT.replaceSubrange(80..<84, with: u32(0))
    #expect(SpreadsheetExtractor.extract(dupHeaderFAT, filename: "dup-header.xls") == nil)

    // 2. Duplicate FAT sector ID in a chained DIFAT sector.
    var dupChainedDIFAT = oleFile
    let difatSectorID = UInt32((oleFile.count - sectorSize) / sectorSize)
    var difatSector = Data(count: sectorSize)
    for i in 0..<127 {
        difatSector.replaceSubrange((i * 4)..<(i * 4 + 4), with: u32(0)) // repeats FAT sector 0
    }
    difatSector.replaceSubrange((127 * 4)..<(128 * 4), with: u32(0xFFFFFFFE))
    dupChainedDIFAT.append(difatSector)
    dupChainedDIFAT.replaceSubrange(68..<72, with: u32(difatSectorID))
    dupChainedDIFAT.replaceSubrange(72..<76, with: u32(1))
    #expect(SpreadsheetExtractor.extract(dupChainedDIFAT, filename: "dup-difat.xls") == nil)

    // 3. Out-of-range FAT sector ID exceeding physical file sectors.
    var oobFAT = oleFile
    oobFAT.replaceSubrange(80..<84, with: u32(999))
    #expect(SpreadsheetExtractor.extract(oobFAT, filename: "oob-fat.xls") == nil)

    // 4. Excessive DIFAT sector count exceeding physical/maximum bounds.
    var excessiveDIFAT = oleFile
    excessiveDIFAT.replaceSubrange(72..<76, with: u32(512))
    #expect(SpreadsheetExtractor.extract(excessiveDIFAT, filename: "excessive-difat.xls") == nil)

    // 5. Valid CFBF v4 (sectorShift == 12, 4096-byte sectors) continues to extract.
    let v4SectorSize = 4096
    var v4Header = Data(count: v4SectorSize)
    v4Header.replaceSubrange(0..<8, with: magic)
    v4Header.replaceSubrange(24..<26, with: u16(0x003E))
    v4Header.replaceSubrange(26..<28, with: u16(0x0004))
    v4Header.replaceSubrange(28..<30, with: u16(0xFFFE))
    v4Header.replaceSubrange(30..<32, with: u16(12)) // 4096-byte sectors
    v4Header.replaceSubrange(32..<34, with: u16(6))
    v4Header.replaceSubrange(44..<48, with: u32(1))
    v4Header.replaceSubrange(48..<52, with: u32(1))
    v4Header.replaceSubrange(56..<60, with: u32(4096))
    v4Header.replaceSubrange(60..<64, with: u32(0xFFFFFFFE))
    v4Header.replaceSubrange(64..<68, with: u32(0))
    v4Header.replaceSubrange(68..<72, with: u32(0xFFFFFFFE))
    v4Header.replaceSubrange(72..<76, with: u32(0))
    for i in 0..<109 {
        v4Header.replaceSubrange((76 + i * 4)..<(80 + i * 4), with: u32(i == 0 ? 0 : 0xFFFFFFFF))
    }
    var v4FAT = Data(count: v4SectorSize)
    for i in 0..<(v4SectorSize / 4) {
        let entry: UInt32
        if i == 0 { entry = 0xFFFFFFFD }
        else if i == 1 { entry = 0xFFFFFFFE }
        else if i == 2 { entry = 0xFFFFFFFE }
        else { entry = 0xFFFFFFFF }
        v4FAT.replaceSubrange((i * 4)..<(i * 4 + 4), with: u32(entry))
    }
    var v4Dir = Data(count: v4SectorSize)
    v4Dir.replaceSubrange(0..<dirSector.count, with: dirSector)
    var v4Workbook = Data(count: v4SectorSize)
    v4Workbook.replaceSubrange(0..<workbook.count, with: workbook)
    var v4File = Data()
    v4File.append(v4Header)
    v4File.append(v4FAT)
    v4File.append(v4Dir)
    v4File.append(v4Workbook)
    let v4Extracted = SpreadsheetExtractor.extract(v4File, filename: "v4-课表.xls")
    #expect(v4Extracted != nil)
    #expect(v4Extracted!.contains("动物解剖与组织胚胎学"))
}

@Test func rejectsNonStandardOLE2SectorShiftAndDOSPayload() {
    func u16(_ v: UInt16) -> Data { Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF)]) }
    func u32(_ v: UInt32) -> Data {
        Data([UInt8(v & 0xFF), UInt8((v >> 8) & 0xFF), UInt8((v >> 16) & 0xFF), UInt8((v >> 24) & 0xFF)])
    }

    func makeHeader(
        sectorShift: UInt16,
        firstDIFATSector: UInt32 = 0xFFFFFFFE,
        numDIFATSectors: UInt32 = 0,
        headerFATIDs: [UInt32] = [0]
    ) -> Data {
        let sectorSize = 1 << Int(sectorShift)
        var header = Data(count: max(512, sectorSize))
        let magic: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
        header.replaceSubrange(0..<8, with: magic)
        header.replaceSubrange(24..<26, with: u16(0x003E))
        header.replaceSubrange(26..<28, with: u16(0x0003))
        header.replaceSubrange(28..<30, with: u16(0xFFFE))
        header.replaceSubrange(30..<32, with: u16(sectorShift))
        header.replaceSubrange(32..<34, with: u16(6))
        header.replaceSubrange(44..<48, with: u32(UInt32(headerFATIDs.count)))
        header.replaceSubrange(48..<52, with: u32(1))
        header.replaceSubrange(56..<60, with: u32(4096))
        header.replaceSubrange(60..<64, with: u32(0xFFFFFFFE))
        header.replaceSubrange(64..<68, with: u32(0))
        header.replaceSubrange(68..<72, with: u32(firstDIFATSector))
        header.replaceSubrange(72..<76, with: u32(numDIFATSectors))
        for i in 0..<109 {
            let value: UInt32 = i < headerFATIDs.count ? headerFATIDs[i] : 0xFFFFFFFF
            header.replaceSubrange((76 + i * 4)..<(80 + i * 4), with: u32(value))
        }
        return header
    }

    // Crafted 128 KB payload with sectorShift == 16 (65,536-byte sectors) and 16,383 duplicate FAT IDs
    // in a single 64 KB DIFAT sector that previously attempted a >1.07 GB allocation.
    var shift16File = makeHeader(sectorShift: 16, firstDIFATSector: 0, numDIFATSectors: 1, headerFATIDs: [0])
    var hugeDIFAT = Data(count: 65_536)
    for i in 0..<16_383 {
        hugeDIFAT.replaceSubrange((i * 4)..<(i * 4 + 4), with: u32(0))
    }
    hugeDIFAT.replaceSubrange((16_383 * 4)..<(16_384 * 4), with: u32(0xFFFFFFFE))
    shift16File.append(hugeDIFAT)
    #expect(SpreadsheetExtractor.extract(shift16File, filename: "shift16-dos.xls") == nil)

    for invalidShift: UInt16 in [10, 11, 13, 14, 15] {
        let shiftSize = 1 << Int(invalidShift)
        var invalidShiftFile = makeHeader(sectorShift: invalidShift, headerFATIDs: [0])
        invalidShiftFile.append(Data(count: shiftSize))
        #expect(SpreadsheetExtractor.extract(invalidShiftFile, filename: "shift-\(invalidShift).xls") == nil)
    }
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

@Test func htmlTableScannerHandles100kUnclosedTRAndTDInLinearTime() {
    let clock = ContinuousClock()

    // 100,000 unclosed <tr> tags followed by a valid row
    let unclosedTR = "<table>" + String(repeating: "<tr>", count: 100_000) + "<tr><td>节次</td><td>高等数学</td></tr></table>"
    let trDuration = clock.measure {
        let extracted = SpreadsheetExtractor.extract(Data(unclosedTR.utf8), filename: "unclosed-tr.xls")
        #expect(extracted != nil)
        #expect(extracted!.contains("A=节次 | B=高等数学"))
    }
    #expect(trDuration < .seconds(2))

    // 100,000 unclosed <td> tags inside a <tr>...</tr> block
    let unclosedTD = "<table><tr>" + String(repeating: "<td>课", count: 100_000) + "</tr></table>"
    let tdDuration = clock.measure {
        let extracted = SpreadsheetExtractor.extract(Data(unclosedTD.utf8), filename: "unclosed-td.xls")
        #expect(extracted != nil)
        #expect(extracted!.contains("行1: A=课 | B=课"))
        // Per-row cell cap prevents unbounded columns
        #expect(!extracted!.contains("CM=课"))
    }
    #expect(tdDuration < .seconds(2))
}

@Test func htmlTableScannerBoundsOversizedTablesAndPreservesEdgeCases() {
    let clock = ContinuousClock()

    // Oversized HTML table (> 2 MB and exceeding maxOutputCharacters)
    var oversized = "<html><body><table>"
    oversized.reserveCapacity(2_500_000)
    for idx in 1...12_000 {
        oversized += "<tr><td>第\(idx)节</td><td>高等数学（上）1-16周 致明楼_501 教师\(idx)</td><td>大学英语 1-16周 启真楼_201</td><td>数据结构与算法分析 致明楼_305</td></tr>\n"
    }
    oversized += "</table></body></html>"
    #expect(oversized.utf8.count > 2_000_000)

    let duration = clock.measure {
        let extracted = SpreadsheetExtractor.extract(Data(oversized.utf8), filename: "oversized.xls")
        #expect(extracted != nil)
        #expect(extracted!.count <= SpreadsheetExtractor.maxOutputCharacters)
        #expect(extracted!.contains("行1: A=第1节 | B=高等数学（上）1-16周 致明楼_501 教师1"))
    }
    #expect(duration < .seconds(2))

    // Mixed-case tags, quoted/multiline attributes containing '>' and '<', nested tags,
    // HTML comments, literal '<' in cell text, numeric entities, self-closing cells, and unclosed final row
    let edgeHTML = """
    <HTML><BODY><TABLE>
      <!-- ignore <tr><td>commented</td></tr> -->
      <TR
        class="header"
        data-expr="a > b"
        title='x < y'>
        <TH>节次</TH>
        <TH style="width: 100px"
            data-note="1 > 0">星期一</TH>
        <th/>
        <th>星期三</th>
      </TR>
      <tr class="row">
        <td><span><b>一</b></span></td>
        <td>&#25968;&#x5B66;<BR/>&#X4E00;-16周&nbsp;x < 5 &amp; y &gt; 3&#39;s</td>
        <td></td>
        <td><div><font color="red">大学英语</font></div></td>
      </tr>
      <tr><td>二</td><td>截断末行无闭合
    """
    let extracted = SpreadsheetExtractor.extract(Data(edgeHTML.utf8), filename: "portal.html")
    #expect(extracted != nil)
    #expect(extracted!.contains("行1: A=节次 | B=星期一 | D=星期三"))
    #expect(extracted!.contains("行2: A=一 | B=数学 / 一-16周 x < 5 & y > 3's | D=大学英语"))
    #expect(extracted!.contains("行3: A=二 | B=截断末行无闭合"))
}

@Test func htmlTableScannerPreservesCoursesWithApostrophesUnquotedAttrsAndUnclosedLessThan() {
    let html = """
    <table>
      <tr>
        <td>x<y (don't)</td>
        <td title=Teacher's>高等数学</td>
        <td>a<b</td>
        <td>c<d </td>
      </tr>
      <tr>
        <td>x<y=1 (don't)</td>
        <td>What<? don't know</td>
        <td title=http://example.com/>大学物理</td>
        <td>后续课程不丢失</td>
      </tr>
    </table>
    """
    let extracted = SpreadsheetExtractor.extract(Data(html.utf8), filename: "apostrophe-edge.xls")
    #expect(extracted != nil)
    #expect(extracted!.contains("行1: A=x<y (don't) | B=高等数学 | C=a<b | D=c<d"))
    #expect(extracted!.contains("行2: A=x<y=1 (don't) | B=What<? don't know | C=大学物理 | D=后续课程不丢失"))
}

@Test func decodeTextPrefixHandlesMultibyteBoundariesSlicesAndEncodingConsistency() {
    // 3-byte CJK characters split at non-aligned byte boundary (10 bytes -> 3 chars = 9 bytes)
    let cjk = String(repeating: "课表", count: 500)
    let cjkData = Data(cjk.utf8)
    let prefix = SpreadsheetExtractor.decodeTextPrefix(cjkData, maxBytes: 10)
    #expect(prefix == "课表课")

    // UTF-8 BOM prefix
    var bomData = Data([0xEF, 0xBB, 0xBF])
    bomData.append(cjkData)
    let bomPrefix = SpreadsheetExtractor.decodeTextPrefix(bomData, maxBytes: 10)
    #expect(bomPrefix == "课表课")

    // Non-zero startIndex Data slices (both truncated and non-truncated, with and without BOM) must not trap
    let paddedUTF8 = Data([0x00, 0x01, 0x02, 0x03]) + cjkData
    let utf8Slice = paddedUTF8.dropFirst(4)
    #expect(utf8Slice.startIndex == 4)
    #expect(SpreadsheetExtractor.decodeTextPrefix(utf8Slice, maxBytes: 10) == "课表课")
    #expect(SpreadsheetExtractor.decodeTextPrefix(utf8Slice.prefix(12), maxBytes: 100) == "课表课表")

    let paddedBOM = Data([0xAA, 0xBB]) + bomData
    let bomSlice = paddedBOM.dropFirst(2)
    #expect(bomSlice.startIndex == 2)
    #expect(SpreadsheetExtractor.decodeTextPrefix(bomSlice, maxBytes: 10) == "课表课")
    #expect(SpreadsheetExtractor.decodeTextPrefix(bomSlice.prefix(9), maxBytes: 100) == "课表")

    // UTF-16 with BOM in a non-zero startIndex slice
    let utf16BOM = "课表测试".data(using: .utf16)!
    let paddedUTF16 = Data([0x01, 0x02, 0x03]) + utf16BOM
    let utf16Slice = paddedUTF16.dropFirst(3)
    #expect(utf16Slice.startIndex == 3)
    #expect(SpreadsheetExtractor.decodeTextPrefix(utf16Slice, maxBytes: 6) == "课表")
    #expect(SpreadsheetExtractor.decodeTextPrefix(utf16Slice, maxBytes: 100) == "课表测试")

    // BOM-less UTF-16 (using U+FF0C whose 0xFF byte is invalid in both UTF-8 and GB18030)
    // behaves identically (returns nil) for both <= maxBytes and > maxBytes.
    let bomlessUTF16 = String(repeating: "课表，", count: 20).data(using: .utf16LittleEndian)!
    let smallResult = SpreadsheetExtractor.decodeTextPrefix(bomlessUTF16, maxBytes: bomlessUTF16.count + 16)
    let truncatedResult = SpreadsheetExtractor.decodeTextPrefix(bomlessUTF16, maxBytes: 16)
    #expect(smallResult == nil)
    #expect(truncatedResult == nil)

    #if canImport(CoreFoundation)
    let gb18030 = String.Encoding(
        rawValue: CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        )
    )
    if let gbkData = "高等数学课表".data(using: gb18030) {
        // Each GBK Hanzi is 2 bytes; cutting at 5 bytes must trim the trailing incomplete byte to "高等".
        #expect(SpreadsheetExtractor.decodeTextPrefix(gbkData, maxBytes: 5) == "高等")
        #expect(SpreadsheetExtractor.decodeTextPrefix(gbkData, maxBytes: 64) == "高等数学课表")
    }
    #endif

    // Invalid binary payload returns nil for both <= maxBytes and > maxBytes, including non-zero startIndex slices
    let binary = Data([0x80, 0xFF, 0xFE, 0x00, 0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])
    #expect(SpreadsheetExtractor.decodeTextPrefix(binary, maxBytes: 8) == nil)
    #expect(SpreadsheetExtractor.decodeTextPrefix(binary, maxBytes: 64) == nil)
    let binarySlice = (Data([0x11, 0x22]) + binary).dropFirst(2)
    #expect(binarySlice.startIndex == 2)
    #expect(SpreadsheetExtractor.decodeTextPrefix(binarySlice, maxBytes: 8) == nil)
}

@Test func xlsxLargeSharedStringAndRichTextEnforceCellAndOutputBudgets() {
    let workbook = """
    <?xml version="1.0" encoding="UTF-8"?>
    <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
      <sheets><sheet name="大表" sheetId="1" r:id="rId1"/></sheets>
    </workbook>
    """
    let rels = """
    <?xml version="1.0" encoding="UTF-8"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
      <Relationship Id="rId1" Target="worksheets/sheet1.xml"/>
    </Relationships>
    """
    let hugeShared = String(repeating: "A", count: 20_000)
    let richMiddle = String(repeating: "B", count: SpreadsheetExtractor.maxCellCharacters + 500)
    let sharedStrings = """
    <?xml version="1.0" encoding="UTF-8"?>
    <sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
      <si><t>\(hugeShared)</t></si>
      <si><r><t>PREFIX_</t></r><r><t>\(richMiddle)</t></r><r><t>_TAIL</t></r></si>
    </sst>
    """

    var sheetRows = ""
    // Row 1: rich text string + 80 cells without `r` attribute to verify column count cap
    sheetRows += "<row r=\"1\"><c t=\"s\"><v>1</v></c>"
    for col in 1..<80 {
        sheetRows += "<c t=\"inlineStr\"><is><t>C\(col)</t></is></c>"
    }
    sheetRows += "</row>"
    // Rows 2..26: 25 rows x 20 cells referencing the 20,000-char shared string (10M chars unbounded)
    for row in 2...26 {
        sheetRows += "<row r=\"\(row)\">"
        for _ in 0..<20 {
            sheetRows += "<c t=\"s\"><v>0</v></c>"
        }
        sheetRows += "</row>"
    }
    let sheet1 = """
    <?xml version="1.0" encoding="UTF-8"?>
    <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
      <sheetData>\(sheetRows)</sheetData>
    </worksheet>
    """

    let xlsx = makeZip(entries: [
        ("xl/workbook.xml", Data(workbook.utf8), true),
        ("xl/_rels/workbook.xml.rels", Data(rels.utf8), false),
        ("xl/sharedStrings.xml", Data(sharedStrings.utf8), true),
        ("xl/worksheets/sheet1.xml", Data(sheet1.utf8), true)
    ])

    let extracted = SpreadsheetExtractor.extract(xlsx, filename: "crafted.xlsx")
    #expect(extracted != nil)
    let text = extracted!
    #expect(text.count <= SpreadsheetExtractor.maxOutputCharacters)
    #expect(text.contains("A=PREFIX_BBBB"))
    #expect(!text.contains("_TAIL"))
    #expect(!text.contains("C70"))
    let maxRunA = text.split(whereSeparator: { $0 != "A" }).map(\.count).max() ?? 0
    #expect(maxRunA <= SpreadsheetExtractor.maxCellCharacters)
}

@Test func xlsxDuplicateSheetReferencesAreDeduplicated() {
    var sheetDecls = ""
    for i in 0..<40 {
        sheetDecls += "<sheet name=\"DupSheet\(i)\" sheetId=\"\(i + 1)\" r:id=\"rId1\"/>"
    }
    sheetDecls += "<sheet name=\"SecondSheet\" sheetId=\"99\" r:id=\"rId2\"/>"

    let workbook = """
    <?xml version="1.0" encoding="UTF-8"?>
    <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
      <sheets>\(sheetDecls)</sheets>
    </workbook>
    """
    let rels = """
    <?xml version="1.0" encoding="UTF-8"?>
    <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
      <Relationship Id="rId1" Target="worksheets/sheet1.xml"/>
      <Relationship Id="rId2" Target="worksheets/sheet2.xml"/>
    </Relationships>
    """
    let sheet1 = """
    <?xml version="1.0" encoding="UTF-8"?>
    <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
      <sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>高等数学</t></is></c></row></sheetData>
    </worksheet>
    """
    let sheet2 = """
    <?xml version="1.0" encoding="UTF-8"?>
    <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
      <sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>大学英语</t></is></c></row></sheetData>
    </worksheet>
    """

    let xlsx = makeZip(entries: [
        ("xl/workbook.xml", Data(workbook.utf8), true),
        ("xl/_rels/workbook.xml.rels", Data(rels.utf8), false),
        ("xl/worksheets/sheet1.xml", Data(sheet1.utf8), true),
        ("xl/worksheets/sheet2.xml", Data(sheet2.utf8), true)
    ])

    let extracted = SpreadsheetExtractor.extract(xlsx, filename: "dupsheets.xlsx")
    #expect(extracted != nil)
    let text = extracted!
    #expect(text.contains("[工作表: DupSheet0]"))
    #expect(!text.contains("[工作表: DupSheet1]"))
    #expect(text.contains("[工作表: SecondSheet]"))
    #expect(text.components(separatedBy: "高等数学").count - 1 == 1)
    #expect(text.components(separatedBy: "大学英语").count - 1 == 1)
}

@Test func biff8DuplicateBoundSheetsAndRepeatedLargeLabelSSTEnforceBudgets() {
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
    let globalsPrefix = biffRecord(0x0809, bofGlobal)

    // SST string 0: 10,000 'X' chars split across SST (6,000) + CONTINUE (4,000)
    // SST string 1: "课表对齐校验" placed right after in CONTINUE to verify stream alignment after capping
    let part1Count = 6_000
    let part2Count = 4_000
    var sstPayload = Data()
    sstPayload.append(u32(101))
    sstPayload.append(u32(2))
    sstPayload.append(u16(UInt16(part1Count + part2Count)))
    sstPayload.append(0x00) // Latin-1
    sstPayload.append(Data(repeating: 0x58, count: part1Count))

    var contPayload = Data()
    contPayload.append(0x00) // CONTINUE compression flag: Latin-1
    contPayload.append(Data(repeating: 0x58, count: part2Count))
    contPayload.append(biff8SSTString("课表对齐校验"))

    let sstRec = biffRecord(0x00FC, sstPayload)
    let contRec = biffRecord(0x003C, contPayload)
    let eofRec = biffRecord(0x000A, Data())

    // 20 duplicate BOUNDSHEET records pointing to the same worksheet offset
    let duplicateCount = 20
    func makeBoundSheetBody(name: String, offset: UInt32) -> Data {
        var body = Data()
        body.append(u32(offset))
        body.append(0x00)
        body.append(0x00)
        body.append(UInt8(name.utf16.count))
        body.append(0x01)
        body.append(utf16LE(name))
        return body
    }

    var bsRecordsPlaceholder = Data()
    for i in 0..<duplicateCount {
        bsRecordsPlaceholder.append(biffRecord(0x0085, makeBoundSheetBody(name: "表\(i)", offset: 0)))
    }
    let sheetOffset = UInt32(globalsPrefix.count + bsRecordsPlaceholder.count + sstRec.count + contRec.count + eofRec.count)

    var workbook = Data()
    workbook.append(globalsPrefix)
    for i in 0..<duplicateCount {
        workbook.append(biffRecord(0x0085, makeBoundSheetBody(name: "表\(i)", offset: sheetOffset)))
    }
    workbook.append(sstRec)
    workbook.append(contRec)
    workbook.append(eofRec)

    // Worksheet substream
    var bofSheet = Data()
    bofSheet.append(u16(0x0600))
    bofSheet.append(u16(0x0010))
    bofSheet.append(Data(count: 12))
    workbook.append(biffRecord(0x0809, bofSheet))

    func labelSST(row: UInt16, col: UInt16, idx: UInt32) -> Data {
        var p = Data()
        p.append(u16(row)); p.append(u16(col)); p.append(u16(0)); p.append(u32(idx))
        return biffRecord(0x00FD, p)
    }
    workbook.append(labelSST(row: 0, col: 0, idx: 1))
    for row: UInt16 in 1...50 {
        for col: UInt16 in 0..<2 {
            workbook.append(labelSST(row: row, col: col, idx: 0))
        }
    }
    workbook.append(eofRec)

    let sectorSize = 512
    let wbPaddedSize = max(4096, ((workbook.count + sectorSize - 1) / sectorSize) * sectorSize)
    let wbSectorCount = wbPaddedSize / sectorSize

    var header = Data(count: sectorSize)
    header.replaceSubrange(0..<8, with: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])
    header.replaceSubrange(24..<26, with: u16(0x003E))
    header.replaceSubrange(26..<28, with: u16(0x0003))
    header.replaceSubrange(28..<30, with: u16(0xFFFE))
    header.replaceSubrange(30..<32, with: u16(9))
    header.replaceSubrange(32..<34, with: u16(6))
    header.replaceSubrange(44..<48, with: u32(1))
    header.replaceSubrange(48..<52, with: u32(1))
    header.replaceSubrange(56..<60, with: u32(4096))
    header.replaceSubrange(60..<64, with: u32(0xFFFFFFFE))
    header.replaceSubrange(64..<68, with: u32(0))
    header.replaceSubrange(68..<72, with: u32(0xFFFFFFFE))
    header.replaceSubrange(72..<76, with: u32(0))
    for i in 0..<109 {
        header.replaceSubrange((76 + i * 4)..<(80 + i * 4), with: u32(i == 0 ? 0 : 0xFFFFFFFF))
    }

    var fatSector = Data(count: sectorSize)
    for i in 0..<(sectorSize / 4) {
        let entry: UInt32
        if i == 0 { entry = 0xFFFFFFFD }
        else if i == 1 { entry = 0xFFFFFFFE }
        else if i >= 2 && i < 2 + wbSectorCount - 1 { entry = UInt32(i + 1) }
        else if i == 2 + wbSectorCount - 1 { entry = 0xFFFFFFFE }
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

    let extracted = SpreadsheetExtractor.extract(oleFile, filename: "crafted.xls")
    #expect(extracted != nil)
    let text = extracted!
    #expect(text.count <= SpreadsheetExtractor.maxOutputCharacters)
    #expect(text.contains("[工作表: 表0]"))
    #expect(!text.contains("[工作表: 表1]"))
    #expect(text.contains("A=课表对齐校验"))
    let maxRunX = text.split(whereSeparator: { $0 != "X" }).map(\.count).max() ?? 0
    #expect(maxRunX <= SpreadsheetExtractor.maxCellCharacters)
}

@Test func spreadsheetMLHTMLAndCSVEnforceOutputBudgets() {
    let chunk = String(repeating: "M", count: 3_000)
    var xmlRows = ""
    for _ in 0..<50 {
        xmlRows += "<Row><Cell><Data ss:Type=\"String\">\(chunk)</Data></Cell></Row>"
    }
    let xmlXLS = """
    <?xml version="1.0"?>
    <Workbook xmlns="urn:schemas-microsoft-com:office:spreadsheet" xmlns:ss="urn:schemas-microsoft-com:office:spreadsheet">
      <Worksheet ss:Name="超长表"><Table>\(xmlRows)</Table></Worksheet>
    </Workbook>
    """
    let fromXML = SpreadsheetExtractor.extract(Data(xmlXLS.utf8), filename: "large.xls")
    #expect(fromXML != nil)
    #expect(fromXML!.contains("[工作表: 超长表]"))
    #expect(fromXML!.count <= SpreadsheetExtractor.maxOutputCharacters)

    let htmlChunk = String(repeating: "H", count: 3_000)
    var htmlRows = ""
    for _ in 0..<50 {
        htmlRows += "<tr><td>\(htmlChunk)</td></tr>"
    }
    let html = "<html><body><table>\(htmlRows)</table></body></html>"
    let fromHTML = SpreadsheetExtractor.extract(Data(html.utf8), filename: "large.xls")
    #expect(fromHTML != nil)
    #expect(fromHTML!.contains("行1: A=HHHH"))
    #expect(fromHTML!.count <= SpreadsheetExtractor.maxOutputCharacters)

    let csvChunk = String(repeating: "C", count: 3_000)
    let csv = Array(repeating: csvChunk, count: 50).joined(separator: "\n")
    let fromCSV = SpreadsheetExtractor.extract(Data(csv.utf8), filename: "large.csv")
    #expect(fromCSV != nil)
    #expect(fromCSV!.contains("行1: A=CCCC"))
    #expect(fromCSV!.count <= SpreadsheetExtractor.maxOutputCharacters)
}

@Test func delimitedQuotesPastMaxColumnCountDoNotCorruptSubsequentRows() {
    let first64 = (1...64).map { "C\($0)" }
    // Column 65 is an unquoted field containing a quote (`foo"bar`), followed by a second row.
    // Column 66 is a legitimately quoted field containing a newline to verify quoted overflow still works.
    let row1 = (first64 + ["foo\"bar", "\"ignored\nquoted\""]).joined(separator: ",")
    let row2 = "高等数学,大学英语"
    let csv = "\(row1)\n\(row2)"

    let extracted = SpreadsheetExtractor.extract(Data(csv.utf8), filename: "wide.csv")
    #expect(extracted != nil)
    let text = extracted!
    #expect(text.contains("行1: A=C1"))
    #expect(text.contains("行2: A=高等数学 | B=大学英语"))
}

@Test func cleanCellValueTrimsLeadingWhitespaceBeforeTruncatingToBudget() {
    // Construct a CSV that leaves only a small remaining output budget for the final cell,
    // where that cell starts with leading whitespace before real text.
    let fillerCell = String(repeating: "X", count: SpreadsheetExtractor.maxCellCharacters)
    var rows: [String] = []
    // Each row "行N: A=<4096 Xs>" is ~4105 chars; 24 rows consume ~98,520 chars, leaving ~1,480 chars.
    for _ in 0..<24 {
        rows.append(fillerCell)
    }
    let prefixPadding = String(repeating: " ", count: 1_500)
    rows.append("\(prefixPadding)高等数学")
    let csv = rows.joined(separator: "\n")

    let extracted = SpreadsheetExtractor.extract(Data(csv.utf8), filename: "leading_ws.csv")
    #expect(extracted != nil)
    let text = extracted!
    #expect(text.count <= SpreadsheetExtractor.maxOutputCharacters)
    #expect(text.contains("行25: A=高等数学"))
}


