import Foundation
import CoreGraphics
import ImageIO
import YIClassCore
import UniformTypeIdentifiers

@main struct StoreCheck {
    @MainActor static func main() async throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP1sAAAAASUVORK5CYII=")!
        let attachment = try await ImageAttachment.read(png)
        precondition(attachment.data == png && attachment.mimeType == "image/png")
        precondition(ImageAttachment.plainText("[x=0.1 y=0.2 w=0.3 h=0.4] 关于调课的通知") == "关于调课的通知")
        print("PASS: original PNG is preserved byte-for-byte and OCR coordinates stay out of display text")
        let width = 2400, height = 1600
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        pixels.withUnsafeMutableBufferPointer { buf in
            for y in 0..<height {
                let row = y * width * 4
                let gBase = (y * 200) / height
                for x in 0..<width {
                    let idx = row + x * 4
                    let grain = Int((UInt32(truncatingIfNeeded: x) &* 2654435761 ^ UInt32(truncatingIfNeeded: y) &* 2246822519) >> 24) & 31
                    buf[idx] = UInt8(((x * 200) / width) + grain)
                    buf[idx + 1] = UInt8(gBase + (grain >> 1))
                    buf[idx + 2] = UInt8(120 + grain)
                }
            }
        }
        let cgImage = pixels.withUnsafeMutableBytes { ptr -> CGImage in
            let context = CGContext(data: ptr.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            return context.makeImage()!
        }
        let oversizedPNG = NSMutableData()
        let pngDest = CGImageDestinationCreateWithData(oversizedPNG, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(pngDest, cgImage, nil)
        precondition(CGImageDestinationFinalize(pngDest))
        let compressed = try await ImageAttachment.read(oversizedPNG as Data)
        precondition(compressed.mimeType == "image/jpeg")
        precondition(compressed.data.count < oversizedPNG.length)
        let compressedSource = CGImageSourceCreateWithData(compressed.data as CFData, nil)!
        let compressedProps = CGImageSourceCopyPropertiesAtIndex(compressedSource, 0, nil) as! [CFString: Any]
        let outWidth = (compressedProps[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let outHeight = (compressedProps[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        precondition(max(outWidth, outHeight) <= ImageAttachment.maxPixelDimension)
        let heicBuffer = NSMutableData()
        if let heicDest = CGImageDestinationCreateWithData(heicBuffer, UTType.heic.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(heicDest, cgImage, nil)
            if CGImageDestinationFinalize(heicDest) {
                let fromHEIC = try await ImageAttachment.read(heicBuffer as Data)
                precondition(fromHEIC.mimeType == "image/jpeg")
                precondition(fromHEIC.data.count < oversizedPNG.length)
            }
        }
        print("PASS: oversized and HEIC images downscale to <= \(ImageAttachment.maxPixelDimension)px JPEG (\(oversizedPNG.length)B PNG -> \(compressed.data.count)B JPEG)")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("yi-store-test-\(UUID())")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let pdfBytes = try Data(contentsOf: URL(fileURLWithPath: "Tests/Fixtures/timetable-grid.pdf"))
        let providerCopy = directory.appendingPathComponent("provider-document.bin")
        try pdfBytes.write(to: providerCopy)
        let imported = try await DocumentFileReader.read(providerCopy, maximumBytes: 20_000_000)
        precondition(imported.data == pdfBytes && imported.type == .pdf)
        do { _ = try await DocumentFileReader.read(providerCopy, maximumBytes: 10); fatalError("Oversize file accepted") }
        catch is AppFailure { }
        let empty = directory.appendingPathComponent("empty.pdf")
        try Data().write(to: empty)
        do { _ = try await DocumentFileReader.read(empty, maximumBytes: 20_000_000); fatalError("Empty file accepted") }
        catch is AppFailure { }
        print("PASS: coordinated document read preserves PDF bytes, detects PDF with generic extension, rejects empty and oversized files")
        let file = directory.appendingPathComponent("library.json")
        let store = AppStore(storageURL: file)
        let english = Course(name: "英语", location: "", teacher: "", schedules: [CourseSchedule(weekday: 4, periods: [1,2], weekPattern: [7,8,9])])
        try store.saveCourse(english, tableID: store.table.id)
        var profile = store.profile; try profile.moveStart(0, to: 510)
        try store.updateProfile(profile)
        let snapshot = PlanSnapshot(table: store.table, profile: store.profile)
        let response: [String: Any] = ["message": "已取消今天这次英语课", "applyDirectly": true, "questions": [],
            "plans": [["title": "取消今天", "explanation": "保留其他周", "courses": [["id": english.id.uuidString,
                "name": "英语", "location": "", "teacher": "", "schedules": [["weekday": 4, "periods": [1,2], "weekPattern": [7,9]]]]]]]]
        let json = try JSONSerialization.data(withJSONObject: response)
        let reply = try AssistantReply.parse(String(decoding: json, as: UTF8.self), table: store.table, profile: store.profile)
        precondition(reply.applyDirectly == true)
        try store.apply(reply.plans[0], snapshot: snapshot)
        let saved = try JSONCoding.decoder().decode(AppData.self, from: Data(contentsOf: file))
        let course = saved.timetables.first { $0.id == saved.selectedID }!.courses[0]
        precondition(course.id == english.id && course.location.isEmpty && course.schedules[0].weekPattern == [7,9])
        precondition(saved.timeProfile == profile)
        let reopened = AppStore(storageURL: file)
        precondition(!reopened.loadFailed && reopened.data == saved)
        try store.undo()
        let undone = try JSONCoding.decoder().decode(AppData.self, from: Data(contentsOf: file))
        precondition(undone.timetables[0].courses[0].schedules[0].weekPattern == [7,8,9])
        precondition(undone.timeProfile == profile)
        let currentBytes = try Data(contentsOf: file)
        do { try store.apply(reply.plans[0], snapshot: PlanSnapshot(table: Timetable(), profile: .standard)); fatalError("Stale plan was accepted") }
        catch is AppFailure { }
        let afterRejectedEdit = try Data(contentsOf: file)
        precondition(afterRejectedEdit == currentBytes)
        let profileXML = try PropertyListSerialization.data(fromPropertyList: ["Entitlements": ["com.apple.security.application-groups": ["group.signer.shared", "group.signer.extra", "group.*", "group.signer.shared"]]], format: .xml, options: 0)
        let signedProfile = Data([0x30, 0x82, 0x00, 0x00]) + profileXML + Data([0x00, 0xFF])
        let discovered = SharedGroup.candidates(configured: "group.com.ddyec.YIClassNative", profile: signedProfile)
        precondition(discovered == ["group.com.ddyec.YIClassNative", "group.signer.extra", "group.signer.shared"])
        precondition(SharedGroup.candidates(configured: "$(UNEXPANDED)", profile: Data("bad profile".utf8)) == [SharedGroup.defaultIdentifier])
        precondition(SharedGroup.candidates(configured: nil, profile: nil) == [SharedGroup.defaultIdentifier])
        print("PASS: legacy provisioned App Group discovery extracts signer-replaced groups, deduplicates candidates, rejects wildcards, tolerates missing/malformed profiles")
        let sharedFile = directory.appendingPathComponent("widget-library.json")
        if case .success = SharedLibrary.readResult(from: nil) { fatalError("Missing group was accepted") }
        if case .success = SharedLibrary.readResult(from: sharedFile) { fatalError("Missing snapshot was accepted") }
        try Data("broken".utf8).write(to: sharedFile)
        if case .success = SharedLibrary.readResult(from: sharedFile) { fatalError("Corrupt snapshot was accepted") }
        try SharedLibrary.write(store.data, to: sharedFile)
        let widgetData = try SharedLibrary.readResult(from: sharedFile).get()
        precondition(widgetData == undone) // Compare persisted data; JSON date precision is lower than in-memory Date.
        precondition(widgetData.selectedID == store.table.id && widgetData.timeProfile == profile)
        print("PASS: production widget snapshot write/read preserves selected timetable and global times; missing permission, missing file and corrupt snapshot report failure")
        let conversationID = UUID()
        try store.saveConversation(id: conversationID,
            messages: [ChatMessage(role: "user", content: "按通知调课", images: [attachment])],
            modelHistory: [ChatMessage(role: "user", content: "原排9月28日调整至10月18日", images: [attachment])], importing: false, importTable: nil)
        let reopenedHistory = AppStore(storageURL: file)
        precondition(reopenedHistory.conversations.first?.id == conversationID)
        precondition(reopenedHistory.conversations.first?.messages.first?.images.isEmpty == true)
        precondition(reopenedHistory.conversations.first?.modelHistory.first?.content.contains("10月18日") == true)
        let beforeFirstEdit = reopenedHistory.revisions.last!
        try reopenedHistory.restoreRevision(beforeFirstEdit.id)
        let restoredHistory = AppStore(storageURL: file)
        precondition(restoredHistory.table.courses.isEmpty)
        precondition(restoredHistory.revisions.first?.title == "恢复历史记录")
        try restoredHistory.restoreRevision(restoredHistory.revisions.first!.id)
        let recoveredHistory = AppStore(storageURL: file)
        precondition(recoveredHistory.table.courses.first?.name == "英语" && recoveredHistory.profile == profile)
        precondition(recoveredHistory.conversations.first?.id == conversationID)
        print("PASS: conversations persist across reopen without original image storage; historical restore preserves current state and can be reversed after restart")
        print("PASS: actual AppStore direct AI edit → atomic library.json save → reopen → undo → stale edit rejected without file mutation; empty location and global time preserved")
    }
}
