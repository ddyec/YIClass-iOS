import Foundation
import ImageIO
import CoreGraphics
import YIClassCore
import UniformTypeIdentifiers

@main struct StoreCheck {
    private static func pngCRC32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1)
            }
        }
        return ~crc
    }

    private static func makeOversizedHeaderPNG(width: UInt32, height: UInt32) -> Data {
        func appendChunk(_ type: String, payload: Data, to output: inout Data) {
            var length = UInt32(payload.count).bigEndian
            output.append(Data(bytes: &length, count: 4))
            let typeAndPayload = Data(type.utf8) + payload
            output.append(typeAndPayload)
            var crc = pngCRC32(typeAndPayload).bigEndian
            output.append(Data(bytes: &crc, count: 4))
        }
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        var ihdr = Data()
        var w = width.bigEndian
        var h = height.bigEndian
        ihdr.append(Data(bytes: &w, count: 4))
        ihdr.append(Data(bytes: &h, count: 4))
        ihdr.append(contentsOf: [8, 2, 0, 0, 0])
        appendChunk("IHDR", payload: ihdr, to: &data)
        appendChunk("IEND", payload: Data(), to: &data)
        return data
    }

    @MainActor static func main() async throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP1sAAAAASUVORK5CYII=")!
        let attachment = try await ImageAttachment.read(png)
        precondition(attachment.data == png && attachment.mimeType == "image/png")
        precondition(ImageAttachment.plainText("[x=0.1 y=0.2 w=0.3 h=0.4] 关于调课的通知") == "关于调课的通知")
        print("PASS: original PNG is preserved byte-for-byte and OCR coordinates stay out of display text")
        // Verify oversized PNG headers are rejected before decoding in ImageAttachment, ImageTextRecognition, and ImportSource
        let oversizedAxisPNG = makeOversizedHeaderPNG(width: UInt32(ImageAttachmentBounds.maxPixelDimension + 1), height: 100)
        let oversizedAreaPNG = makeOversizedHeaderPNG(width: 10_000, height: 10_000)
        for oversized in [oversizedAxisPNG, oversizedAreaPNG] {
            precondition(oversized.count < 100)
            do {
                _ = try await ImageAttachment.read(oversized)
                fatalError("Oversized PNG accepted by ImageAttachment.read")
            } catch let error as AppFailure {
                precondition(error.localizedDescription == "图片尺寸过大，请缩小后重试。", "Unexpected error: \(error.localizedDescription)")
            }
            do {
                _ = try await ImageTextRecognition.recognize(oversized)
                fatalError("Oversized PNG accepted by ImageTextRecognition.recognize")
            } catch let error as AppFailure {
                precondition(error.localizedDescription == "图片尺寸过大，请缩小后重试。", "Unexpected error: \(error.localizedDescription)")
            }
            do {
                _ = try await ImportSource.read(oversized, type: .png)
                fatalError("Oversized PNG accepted by ImportSource.read")
            } catch let error as AppFailure {
                precondition(error.localizedDescription == "图片尺寸过大，请缩小后重试。", "Unexpected error: \(error.localizedDescription)")
            }
            do {
                _ = try await ImportSource.read(oversized, type: .png, allowDirectAIFallback: true)
                fatalError("Oversized PNG accepted by ImportSource.read with direct fallback")
            } catch let error as AppFailure {
                precondition(error.localizedDescription == "图片尺寸过大，请缩小后重试。", "Unexpected error: \(error.localizedDescription)")
            }
        }
        do {
            _ = try await ImageTextRecognition.recognize(Data())
            fatalError("Empty data accepted by ImageTextRecognition.recognize")
        } catch is AppFailure { }
        let importedBlankImage = try await ImportSource.read(png, type: .png)
        precondition(importedBlankImage.images == [attachment] && importedBlankImage.text.isEmpty)
        let importedBlankFallback = try await ImportSource.read(png, type: .png, allowDirectAIFallback: true)
        precondition(importedBlankFallback.images == [attachment] && importedBlankFallback.text.isEmpty && importedBlankFallback.autoDeliverToAI)
        print("PASS: oversized PNG headers (>16384px axis and >64M pixels) are rejected before decoding in ImageAttachment, ImageTextRecognition, and ImportSource; valid blank PNG preserves attachment with empty OCR text")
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
        let todo = TodoItem(title: "待办持久化", importance: .high, createdAt: Date(timeIntervalSince1970: 1_700_000_000))
        try store.saveTodo(todo)
        precondition(AppStore(storageURL: file).data.todos == [todo])
        var completed = todo; completed.completedAt = Date(timeIntervalSince1970: 1_700_001_000)
        try store.saveTodo(completed)
        precondition(AppStore(storageURL: file).data.todos.first?.completedAt != nil)
        try store.deleteTodo(todo.id)
        precondition(store.data.todos.isEmpty)
        try store.undo()
        precondition(AppStore(storageURL: file).data.todos == [completed])
        let proposals = try JSONDecoder().decode([AssistantTodo].self, from: Data(#"[{"title":"AI 报告","deadline":"2026-10-23T23:59:00+08:00"}]"#.utf8))
        _ = try store.addTodos(proposals)
        precondition(AppStore(storageURL: file).data.todos.count == 2)
        try store.undo()
        precondition(store.data.todos == [completed])
        print("PASS: manual and AI todos persist across restart, completion, deletion and undo")
        let arranged = TodoPlacement(todoID: completed.id, start: Date(timeIntervalSince1970: 1_800_000_000), end: Date(timeIntervalSince1970: 1_800_003_600))
        try store.saveTodo(completed, placement: arranged, updateSchedule: true)
        let reopenedAgenda = AppStore(storageURL: file)
        precondition(reopenedAgenda.agenda.placement(for: completed.id) == arranged)
        precondition(reopenedAgenda.data.todos == [completed])
        let independent = try JSONCoding.decoder().decode(DayAgendaDocument.self, from: Data(contentsOf: store.agendaURL))
        precondition(independent.todos == [completed] && independent.placements == [arranged])
        try store.deleteTodo(completed.id)
        precondition(store.agenda.placements.isEmpty)
        try store.undo()
        precondition(store.agenda.placement(for: completed.id) == arranged)
        let beforeStale = try Data(contentsOf: store.agendaURL)
        let staleReply = try AssistantReply.parse("{\"message\":\"更新\",\"todoChanges\":[{\"todoID\":\"\(completed.id)\",\"action\":\"complete\"}]}", table: store.table, profile: store.profile)
        do { _ = try store.applyTaskReply(staleReply, expected: DayAgendaDocument()); fatalError("Stale agenda accepted") }
        catch is AppFailure { }
        let afterStale = try Data(contentsOf: store.agendaURL)
        precondition(afterStale == beforeStale)
        print("PASS: independent agenda persists task placements; delete/undo keeps referential integrity; stale AI snapshot is rejected")

        let legacyDirectory = directory.appendingPathComponent("legacy")
        try FileManager.default.createDirectory(at: legacyDirectory, withIntermediateDirectories: true)
        let legacyFile = legacyDirectory.appendingPathComponent("library.json")
        var legacyData = AppData.fresh(); legacyData.todos = [todo]
        try JSONCoding.encoder().encode(legacyData).write(to: legacyFile)
        let migratedStore = AppStore(storageURL: legacyFile)
        precondition(migratedStore.agenda.todos == [todo])
        let stripped = try JSONCoding.decoder().decode(AppData.self, from: Data(contentsOf: legacyFile))
        precondition(stripped.todos.isEmpty)
        try migratedStore.saveTodo(completed)
        let brokenAgenda = Data("broken agenda".utf8)
        try brokenAgenda.write(to: migratedStore.agendaURL)
        let brokenStore = AppStore(storageURL: legacyFile)
        precondition(brokenStore.agendaIssue != nil && !brokenStore.loadFailed)
        do { try brokenStore.saveTodo(todo); fatalError("Corrupt agenda overwritten") }
        catch is AppFailure { }
        let preservedAgenda = try Data(contentsOf: migratedStore.agendaURL)
        precondition(preservedAgenda == brokenAgenda)
        try brokenStore.recoverAgendaBackup()
        precondition(brokenStore.agenda.todos == [todo])
        let structurallyInvalid = DayAgendaDocument(todos: [todo, todo])
        try JSONCoding.encoder().encode(structurallyInvalid).write(to: brokenStore.agendaURL)
        let invalidStore = AppStore(storageURL: legacyFile)
        precondition(invalidStore.agendaIssue != nil && invalidStore.agenda.todos.isEmpty)
        precondition(DayAgendaEngine.items(data: invalidStore.data, agenda: invalidStore.agenda, on: Date()).isEmpty)
        try invalidStore.recoverAgendaBackup()
        print("PASS: legacy todos migrate without ID loss, timetable copy is cleared, corrupt agenda remains untouched, backup restores independently")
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
        var saved = try JSONCoding.decoder().decode(AppData.self, from: Data(contentsOf: file))
        precondition(saved.todos.isEmpty) // Tasks are canonical in day-agenda.json.
        saved.todos = store.data.todos
        let course = saved.timetables.first { $0.id == saved.selectedID }!.courses[0]
        precondition(course.id == english.id && course.location.isEmpty && course.schedules[0].weekPattern == [7,9])
        precondition(saved.timeProfile == profile)
        let reopened = AppStore(storageURL: file)
        precondition(!reopened.loadFailed && reopened.data == saved)
        try store.undo()
        var undone = try JSONCoding.decoder().decode(AppData.self, from: Data(contentsOf: file))
        undone.todos = store.data.todos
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
        let newConversationID = UUID()
        try reopenedHistory.saveConversation(id: newConversationID,
            messages: [ChatMessage(role: "user", content: "新的独立问题")],
            modelHistory: [ChatMessage(role: "user", content: "新的独立问题")], importing: false, importTable: nil)
        try reopenedHistory.saveConversation(id: newConversationID,
            messages: [ChatMessage(role: "user", content: "新的独立问题"), ChatMessage(role: "assistant", content: "新的回答")],
            modelHistory: [ChatMessage(role: "user", content: "新的独立问题")], importing: false, importTable: nil)
        let distinctHistory = AppStore(storageURL: file).conversations
        precondition(distinctHistory.count == 2)
        precondition(distinctHistory.first?.id == newConversationID)
        precondition(distinctHistory.first?.modelHistory.map(\.content) == ["新的独立问题"])
        precondition(distinctHistory.first(where: { $0.id == conversationID })?.messages.first?.content.hasPrefix("按通知调课") == true)
        print("PASS: a new conversation has separate UUID/context, preserves old history across restart and updates only its own record")
        let beforeFirstEdit = reopenedHistory.revisions.last!
        try reopenedHistory.restoreRevision(beforeFirstEdit.id)
        let restoredHistory = AppStore(storageURL: file)
        precondition(restoredHistory.table.courses.isEmpty)
        precondition(restoredHistory.revisions.first?.title == "恢复历史记录")
        try restoredHistory.restoreRevision(restoredHistory.revisions.first!.id)
        let recoveredHistory = AppStore(storageURL: file)
        precondition(recoveredHistory.table.courses.first?.name == "英语" && recoveredHistory.profile == profile)
        precondition(Set(recoveredHistory.conversations.map(\.id)) == [conversationID, newConversationID])
        let validLibraryBytes = try Data(contentsOf: file)
        try Data("temporarily unreadable".utf8).write(to: file)
        let transientlyFailed = AppStore(storageURL: file)
        precondition(transientlyFailed.loadFailed)
        try validLibraryBytes.write(to: file)
        transientlyFailed.reloadIfNeeded()
        precondition(!transientlyFailed.loadFailed && transientlyFailed.table.courses.first?.name == "英语")
        // Verify EXIF, GPS, TIFF, IPTC metadata are stripped and orientation is baked from JPEG attachments (PR #25)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        if let ctx = CGContext(data: nil, width: 16, height: 8, bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
           let cgImg = ctx.makeImage() {
            let jpegOut = NSMutableData()
            if let dest = CGImageDestinationCreateWithData(jpegOut, UTType.jpeg.identifier as CFString, 1, nil) {
                let meta: [CFString: Any] = [
                    kCGImagePropertyOrientation: 6,
                    kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 36.65, kCGImagePropertyGPSLongitude: 101.77],
                    kCGImagePropertyExifDictionary: [
                        kCGImagePropertyExifDateTimeOriginal: "2026:09:01 08:30:00",
                        kCGImagePropertyExifUserComment: "secret-exif"
                    ],
                    kCGImagePropertyTIFFDictionary: [
                        kCGImagePropertyTIFFMake: "Apple",
                        kCGImagePropertyTIFFModel: "iPhone 17 Pro"
                    ],
                    kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCaptionAbstract: "private-caption"]
                ]
                CGImageDestinationAddImage(dest, cgImg, meta as CFDictionary)
                precondition(CGImageDestinationFinalize(dest))
                let stripped = try await ImageAttachment.read(jpegOut as Data)
                precondition(stripped.mimeType == "image/jpeg" && stripped.data != (jpegOut as Data))
                let src = CGImageSourceCreateWithData(stripped.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)!
                let props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [String: Any]) ?? [:]
                precondition(props[kCGImagePropertyGPSDictionary as String] == nil, "GPS metadata must be stripped")
                precondition(props[kCGImagePropertyIPTCDictionary as String] == nil, "IPTC metadata must be stripped")
                precondition(props[kCGImagePropertyMakerAppleDictionary as String] == nil, "MakerApple metadata must be stripped")
                let benignExifKeys: Set<String> = [
                    kCGImagePropertyExifColorSpace as String,
                    kCGImagePropertyExifPixelXDimension as String,
                    kCGImagePropertyExifPixelYDimension as String,
                    kCGImagePropertyExifVersion as String,
                    kCGImagePropertyExifComponentsConfiguration as String,
                    "FlashpixVersion"
                ]
                if let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any] {
                    precondition(exif[kCGImagePropertyExifUserComment as String] == nil && exif[kCGImagePropertyExifDateTimeOriginal as String] == nil,
                                 "Sensitive EXIF metadata survived stripping: \(exif)")
                    precondition(Set(exif.keys).isSubset(of: benignExifKeys), "Unexpected EXIF metadata survived stripping: \(exif)")
                }
                if let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
                    precondition(tiff[kCGImagePropertyTIFFMake as String] == nil && tiff[kCGImagePropertyTIFFModel as String] == nil,
                                 "Sensitive TIFF metadata survived stripping: \(tiff)")
                }
                for secret in ["secret-exif", "iPhone 17 Pro", "private-caption", "2026:09:01 08:30:00"] {
                    precondition(stripped.data.range(of: Data(secret.utf8)) == nil, "Secret metadata string survived in encoded bytes: \(secret)")
                }
                let outWidth = (props[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue
                let outHeight = (props[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue
                precondition(outWidth == 8 && outHeight == 16, "Orientation 6 should bake 16x8 into 8x16, got \(String(describing: outWidth))x\(String(describing: outHeight))")
                print("PASS: JPEG GPS, EXIF, TIFF, IPTC metadata are stripped and orientation is baked before upload")
            }
        }
        // Verify legacy oversized-metadata library loads and saves without breaking existing users (PR #23)
        let legacyMetaDir = directory.appendingPathComponent("legacy-meta")
        try FileManager.default.createDirectory(at: legacyMetaDir, withIntermediateDirectories: true)
        let legacyMetaFile = legacyMetaDir.appendingPathComponent("library.json")
        let legacyCourse = Course(name: "旧课", location: String(repeating: "楼", count: Course.maxLocationLength + 20),
                                  schedules: [CourseSchedule(weekday: 1, periods: [1], weekPattern: [1])])
        let legacyTable = Timetable(name: "旧课表", courses: [legacyCourse])
        let legacyMetaData = AppData(timetables: [legacyTable], selectedID: legacyTable.id)
        try JSONCoding.encoder().encode(legacyMetaData).write(to: legacyMetaFile)
        let legacyMetaStore = AppStore(storageURL: legacyMetaFile)
        precondition(!legacyMetaStore.loadFailed && legacyMetaStore.table.courses.count == 1)
        do {
            try legacyMetaStore.saveCourse(Course(name: "超长地点新课", location: String(repeating: "楼", count: Course.maxLocationLength + 5),
                                                  schedules: [CourseSchedule(weekday: 2, periods: [1], weekPattern: [1])]), tableID: legacyTable.id)
            fatalError("Oversized metadata accepted on manual edit")
        } catch is AppFailure { }
        print("PASS: legacy oversized metadata loads cleanly while new edits enforce metadata bounds")
        print("PASS: conversations persist across reopen without original image storage; historical restore preserves current state and can be reversed after restart")
        print("PASS: actual AppStore direct AI edit → atomic library.json save → reopen → undo → stale edit rejected without file mutation; empty location and global time preserved")
        print("PASS: AppStore.reloadIfNeeded recovers cleanly when library.json becomes readable again without forcing backup rollback")
    }
}
