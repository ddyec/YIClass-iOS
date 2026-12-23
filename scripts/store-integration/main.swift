import CoreGraphics
import Foundation
import ImageIO
import os
import YIClassCore
import UniformTypeIdentifiers

private func isOnMainThread() -> Bool {
    Thread.isMainThread
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.lock(); value += 1; lock.unlock() }
    func get() -> Int { lock.lock(); defer { lock.unlock() }; return value }
}

@main struct StoreCheck {
    @MainActor static func main() async throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP1sAAAAASUVORK5CYII=")!
        let attachment = try await ImageAttachment.read(png)
        precondition(attachment.data == png && attachment.mimeType == "image/png")
        precondition(ImageAttachment.plainText("[x=0.1 y=0.2 w=0.3 h=0.4] 关于调课的通知") == "关于调课的通知")
        print("PASS: original PNG is preserved byte-for-byte and OCR coordinates stay out of display text")
        let width = 1200, height = 900
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let largeOutput = NSMutableData()
        let destination = CGImageDestinationCreateWithData(largeOutput, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        precondition(CGImageDestinationFinalize(destination))
        let largePNG = largeOutput as Data
        let originalCopy = Data(largePNG)
        let largeAttachment = try await ImageAttachment.read(largePNG)
        precondition(largeAttachment.data == originalCopy)
        let loader = ImageThumbnailLoader(totalCostLimit: 4 * 1024 * 1024, countLimit: 8)
        let targetPixels = ImageThumbnailLoader.maxPixelSize(forHeight: 160, displayScale: 2)
        precondition(targetPixels == 320)
        precondition(loader.cachedThumbnail(for: largeAttachment.data, maxPixelSize: targetPixels) == nil)
        let firstThumb = await loader.thumbnail(for: largeAttachment.data, maxPixelSize: targetPixels)
        precondition(firstThumb != nil)
        precondition(max(firstThumb!.width, firstThumb!.height) <= targetPixels)
        precondition(firstThumb!.width < width && firstThumb!.height < height)
        precondition(largeAttachment.data == originalCopy)
        let cachedThumb = loader.cachedThumbnail(for: largeAttachment.data, maxPixelSize: targetPixels)
        precondition(cachedThumb != nil && cachedThumb === firstThumb)
        let secondThumb = await loader.thumbnail(for: largeAttachment.data, maxPixelSize: targetPixels)
        precondition(secondThumb != nil && secondThumb === firstThumb)
        let reviewPixels = ImageThumbnailLoader.maxPixelSize(forHeight: 220, displayScale: 2)
        let reviewThumb = await loader.thumbnail(for: largeAttachment.data, maxPixelSize: reviewPixels)
        precondition(reviewThumb != nil && max(reviewThumb!.width, reviewThumb!.height) <= reviewPixels && reviewThumb !== firstThumb)
        let corrupt = Data("not-an-image".utf8)
        let corruptThumb = await loader.thumbnail(for: corrupt, maxPixelSize: targetPixels)
        precondition(corruptThumb == nil)
        precondition(loader.cachedThumbnail(for: corrupt, maxPixelSize: targetPixels) == nil)
        let emptyThumb = await loader.thumbnail(for: Data(), maxPixelSize: targetPixels)
        precondition(emptyThumb == nil)
        print("PASS: thumbnails downsample off-main-thread to bounded dimensions, reuse cache, keep ChatImage.data intact, and reject corrupt data")

        // Verify ImageAttachment.read pass-through formats, bounded HEIC/TIFF conversion, orientation transforms, oversized rejection, and corrupt payloads
        func makeTestImage(width: Int, height: Int) -> CGImage {
            let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(red: 0.85, green: 0.2, blue: 0.2, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
            ctx.setFillColor(red: 0.1, green: 0.3, blue: 0.85, alpha: 1)
            ctx.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
            return ctx.makeImage()!
        }
        func encodeTestImage(_ image: CGImage, type: UTType, properties: [CFString: Any]? = nil) -> Data? {
            let out = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dest, image, properties as CFDictionary?)
            guard CGImageDestinationFinalize(dest) else { return nil }
            return out as Data
        }
        func makeCraftedOversizedTIFF(width: UInt32, height: UInt32) -> Data {
            var data = Data()
            func appendU16(_ v: UInt16) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
            func appendU32(_ v: UInt32) { var le = v.littleEndian; withUnsafeBytes(of: &le) { data.append(contentsOf: $0) } }
            func appendEntry(tag: UInt16, type: UInt16, count: UInt32, value: UInt32) {
                appendU16(tag); appendU16(type); appendU32(count); appendU32(value)
            }
            data.append(contentsOf: [0x49, 0x49]) // Little-endian TIFF
            appendU16(42)
            appendU32(8) // IFD offset
            appendU16(9) // Entry count
            appendEntry(tag: 256, type: 4, count: 1, value: width)  // ImageWidth
            appendEntry(tag: 257, type: 4, count: 1, value: height) // ImageLength
            appendEntry(tag: 258, type: 3, count: 1, value: 8)      // BitsPerSample
            appendEntry(tag: 259, type: 3, count: 1, value: 1)      // Compression: none
            appendEntry(tag: 262, type: 3, count: 1, value: 1)      // PhotometricInterpretation
            appendEntry(tag: 273, type: 4, count: 1, value: 128)    // StripOffsets
            appendEntry(tag: 277, type: 3, count: 1, value: 1)      // SamplesPerPixel
            appendEntry(tag: 278, type: 4, count: 1, value: height) // RowsPerStrip
            appendEntry(tag: 279, type: 4, count: 1, value: 16)     // StripByteCounts
            appendU32(0) // Next IFD offset
            while data.count < 128 { data.append(0) }
            data.append(Data(repeating: 0, count: 16))
            return data
        }

        // Pass-through JPEG, GIF, WebP
        let smallImage = makeTestImage(width: 120, height: 80)
        let jpegData = encodeTestImage(smallImage, type: .jpeg)!
        let jpegAttachment = try await ImageAttachment.read(jpegData)
        precondition(jpegAttachment.data == jpegData && jpegAttachment.mimeType == "image/jpeg")
        let gifData = encodeTestImage(smallImage, type: .gif)!
        let gifAttachment = try await ImageAttachment.read(gifData)
        precondition(gifAttachment.data == gifData && gifAttachment.mimeType == "image/gif")
        let webpData = Data(base64Encoded: "UklGRhwAAABXRUJQVlA4TA8AAAAvAAAAAAcQ/Y/+ByKi/wEA")!
        let webpAttachment = try await ImageAttachment.read(webpData)
        precondition(webpAttachment.data == webpData && webpAttachment.mimeType == "image/webp")

        // Valid TIFF and HEIC conversion preserves full resolution (>3000px tall screenshot not downscaled) and bakes EXIF orientation (6 -> rotated upright, no orientation tag)
        let tallScreenshot = makeTestImage(width: 1290, height: 4000)
        let orientedImage = makeTestImage(width: 400, height: 200)
        for format in [UTType.tiff, UTType.heic] {
            if let tallData = encodeTestImage(tallScreenshot, type: format) {
                let converted = try await ImageAttachment.read(tallData)
                precondition(converted.mimeType == "image/png")
                let convertedSource = CGImageSourceCreateWithData(converted.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)!
                let props = CGImageSourceCopyPropertiesAtIndex(convertedSource, 0, nil) as! [CFString: Any]
                let outW = (props[kCGImagePropertyPixelWidth] as! NSNumber).intValue
                let outH = (props[kCGImagePropertyPixelHeight] as! NSNumber).intValue
                precondition(outW == 1290 && outH == 4000, "Valid \(format.identifier) should preserve original resolution 1290x4000, got \(outW)x\(outH)")
            } else {
                precondition(format != .tiff, "TIFF encoding must be supported on macOS")
            }
            if let orientedData = encodeTestImage(orientedImage, type: format, properties: [kCGImagePropertyOrientation: 6]) {
                let converted = try await ImageAttachment.read(orientedData)
                precondition(converted.mimeType == "image/png")
                let convertedSource = CGImageSourceCreateWithData(converted.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)!
                let props = CGImageSourceCopyPropertiesAtIndex(convertedSource, 0, nil) as! [CFString: Any]
                let outW = (props[kCGImagePropertyPixelWidth] as! NSNumber).intValue
                let outH = (props[kCGImagePropertyPixelHeight] as! NSNumber).intValue
                precondition(outW == 200 && outH == 400, "EXIF orientation 6 should rotate 400x200 to 200x400, got \(outW)x\(outH)")
                let outOrientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue
                precondition(outOrientation == nil || outOrientation == 1, "Converted PNG must not retain EXIF orientation \(String(describing: outOrientation))")
                let tiffProps = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
                let tiffOrientation = (tiffProps?[kCGImagePropertyTIFFOrientation] as? NSNumber)?.intValue
                precondition(tiffOrientation == nil || tiffOrientation == 1, "Converted PNG must not retain TIFF orientation \(String(describing: tiffOrientation))")
            }
        }

        // Oversized crafted TIFF headers rejected before decoding
        let bombDimensionTIFF = makeCraftedOversizedTIFF(width: 20_000, height: 20_000)
        do { _ = try await ImageAttachment.read(bombDimensionTIFF); fatalError("Oversized dimension TIFF accepted") }
        catch is AppFailure { }
        let bombTotalPixelsTIFF = makeCraftedOversizedTIFF(width: 10_000, height: 10_000)
        do { _ = try await ImageAttachment.read(bombTotalPixelsTIFF); fatalError("Oversized total-pixel TIFF accepted") }
        catch is AppFailure { }

        // Corrupt payloads rejected cleanly
        let truncatedPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00])
        let truncatedTIFF = Data([0x49, 0x49, 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00])
        for invalid in [Data(), corrupt, truncatedPNG, truncatedTIFF] {
            do { _ = try await ImageAttachment.read(invalid); fatalError("Corrupt image payload accepted") }
            catch is AppFailure { }
        }
        print("PASS: ImageAttachment.read preserves JPEG/PNG/GIF/WebP, preserves validated TIFF/HEIC resolution, applies EXIF orientation without double rotation, rejects oversized headers and corrupt payloads")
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
        await store.waitForInitialLoad()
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
        await store.waitForPendingWrites()
        let savedBytes = try Data(contentsOf: file)
        precondition(!savedBytes.contains(UInt8(ascii: "\n")), "library.json should be compact JSON")
        let saved = try JSONCoding.decoder().decode(AppData.self, from: savedBytes)
        let course = saved.timetables.first { $0.id == saved.selectedID }!.courses[0]
        precondition(course.id == english.id && course.location.isEmpty && course.schedules[0].weekPattern == [7,9])
        precondition(saved.timeProfile == profile)
        let gated = AppStore(storageURL: file)
        precondition(!gated.isLoaded)
        do { try gated.saveCourse(english, tableID: gated.table.id); fatalError("Mutation before initial load was accepted") }
        catch is AppFailure { }
        do {
            try gated.saveConversation(id: UUID(), messages: [ChatMessage(role: "user", content: "测试")], modelHistory: [], importing: false, importTable: nil)
            fatalError("Conversation save before initial load was accepted")
        } catch is AppFailure { }
        await gated.waitForInitialLoad()
        precondition(gated.isLoaded && !gated.loadFailed && gated.data == saved)
        print("PASS: initial async load gates mutations until disk data is loaded")
        try store.undo()
        await store.waitForPendingWrites()
        let undone = try JSONCoding.decoder().decode(AppData.self, from: Data(contentsOf: file))
        precondition(undone.timetables[0].courses[0].schedules[0].weekPattern == [7,8,9])
        precondition(undone.timeProfile == profile)
        let currentBytes = try Data(contentsOf: file)
        do { try store.apply(reply.plans[0], snapshot: PlanSnapshot(table: Timetable(), profile: .standard)); fatalError("Stale plan was accepted") }
        catch is AppFailure { }
        await store.waitForPendingWrites()
        let afterRejectedEdit = try Data(contentsOf: file)
        precondition(afterRejectedEdit == currentBytes)
        let profileXML = try PropertyListSerialization.data(fromPropertyList: ["Entitlements": ["com.apple.security.application-groups": ["group.signer.shared", "group.signer.extra", "group.*", "group.signer.shared"]]], format: .xml, options: 0)
        let signedProfile = Data([0x30, 0x82, 0x00, 0x00]) + profileXML + Data([0x00, 0xFF])
        let discovered = SharedGroup.candidates(configured: "group.com.ddyec.YIClassNative", profile: signedProfile)
        precondition(discovered == ["group.com.ddyec.YIClassNative", "group.signer.extra", "group.signer.shared"])
        precondition(SharedGroup.candidates(configured: "$(UNEXPANDED)", profile: Data("bad profile".utf8)) == [SharedGroup.defaultIdentifier])
        precondition(SharedGroup.candidates(configured: nil, profile: nil) == [SharedGroup.defaultIdentifier])
        let profileLoads = AtomicCounter()
        let containerLookups = AtomicCounter()
        let containerCache = SharedGroup.ContainerCache {
            SharedGroup.resolveContainers(
                configured: "group.com.ddyec.YIClassNative",
                loadProfile: {
                    profileLoads.increment()
                    return signedProfile
                },
                containerURL: { identifier in
                    containerLookups.increment()
                    return directory.appendingPathComponent(identifier)
                }
            )
        }
        let firstContainers = containerCache.containers()
        for _ in 0..<10 {
            let repeated = containerCache.containers()
            precondition(repeated.map(\.identifier) == firstContainers.map(\.identifier))
            precondition(repeated.map(\.url) == firstContainers.map(\.url))
        }
        precondition(profileLoads.get() == 1, "SharedGroup re-parsed embedded.mobileprovision \(profileLoads.get()) times")
        precondition(containerLookups.get() == discovered.count, "SharedGroup re-queried container URLs \(containerLookups.get()) times")
        print("PASS: legacy provisioned App Group discovery extracts signer-replaced groups, deduplicates candidates, rejects wildcards, tolerates missing/malformed profiles, and caches containers once per process")
        let sharedFile = directory.appendingPathComponent("widget-library.json")
        if case .success = SharedLibrary.readResult(from: nil) { fatalError("Missing group was accepted") }
        if case .success = SharedLibrary.readResult(from: sharedFile) { fatalError("Missing snapshot was accepted") }
        try Data("broken".utf8).write(to: sharedFile)
        if case .success = SharedLibrary.readResult(from: sharedFile) { fatalError("Corrupt snapshot was accepted") }
        let sharedFile2 = directory.appendingPathComponent("widget-library-2.json")
        let sharedFile3 = directory.appendingPathComponent("widget-library-3.json")
        var encodeCount = 0
        try SharedLibrary.write(store.data, to: [sharedFile, sharedFile2, sharedFile3]) { value in
            encodeCount += 1
            return try JSONCoding.compactEncoder().encode(value)
        }
        precondition(encodeCount == 1, "SharedLibrary.write should encode AppData once across all containers")
        let widgetBytes1 = try Data(contentsOf: sharedFile)
        let widgetBytes2 = try Data(contentsOf: sharedFile2)
        let widgetBytes3 = try Data(contentsOf: sharedFile3)
        precondition(widgetBytes1 == widgetBytes2 && widgetBytes2 == widgetBytes3)
        precondition(!widgetBytes1.contains(UInt8(ascii: "\n")), "widget-library.json should be compact JSON")
        let widgetData = try SharedLibrary.readResult(from: sharedFile).get()
        precondition(widgetData == undone) // Compare persisted data; JSON date precision is lower than in-memory Date.
        precondition(widgetData.selectedID == store.table.id && widgetData.timeProfile == profile)
        print("PASS: production widget snapshot encodes once across containers in compact JSON; missing permission, missing file and corrupt snapshot report failure")
        var primaryReadCount = 0
        let singleReadResult = SharedLibrary.readResult(candidates: [sharedFile]) { file in
            primaryReadCount += 1
            return SharedLibrary.readResult(from: file)
        }
        precondition(primaryReadCount == 1, "SharedLibrary.readResult read primary file \(primaryReadCount) times instead of 1")
        precondition((try? singleReadResult.get()) == undone)
        let corruptNewerFile = directory.appendingPathComponent("widget-library-corrupt.json")
        try Data("corrupt".utf8).write(to: corruptNewerFile)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: corruptNewerFile.path)
        var fallbackReadFiles: [URL?] = []
        let fallbackResult = SharedLibrary.readResult(candidates: [sharedFile, corruptNewerFile]) { file in
            fallbackReadFiles.append(file)
            return SharedLibrary.readResult(from: file)
        }
        precondition(fallbackReadFiles == [corruptNewerFile, sharedFile], "Unexpected candidate inspection order: \(fallbackReadFiles)")
        precondition((try? fallbackResult.get()) == undone)
        if case .failure(let emptyError) = SharedLibrary.readResult(candidates: []) {
            precondition(emptyError.message == "小组件共享权限不可用，请检查重签时的 App Group。")
        } else { fatalError("Empty candidate list succeeded") }
        let missingFile = directory.appendingPathComponent("missing-widget-library.json")
        if case .failure(let missingError) = SharedLibrary.readResult(candidates: [missingFile]) {
            precondition(missingError.message == "尚未同步课表，请打开应用并在设置中同步小组件。")
        } else { fatalError("Missing candidate file succeeded") }
        if case .failure(let corruptError) = SharedLibrary.readResult(candidates: [corruptNewerFile]) {
            precondition(corruptError.message == "共享课表读取失败，请解锁并打开应用重新同步。")
        } else { fatalError("Corrupt candidate file succeeded") }
        var benchmarkCalendar = Calendar(identifier: .gregorian)
        benchmarkCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let benchMonday = benchmarkCalendar.date(from: DateComponents(year: 2026, month: 9, day: 7))!
        let benchNow = benchmarkCalendar.date(bySettingHour: 7, minute: 30, second: 0, of: benchMonday)!
        let benchHorizon = benchmarkCalendar.date(byAdding: .day, value: 1, to: benchNow)!
        let benchCourse = Course(name: "高等数学", location: "理教101", teacher: "张老师",
                                 schedules: [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1])])
        let benchTable = Timetable(startDate: benchMonday, courses: [benchCourse])
        let benchData = AppData(timetables: [benchTable], selectedID: benchTable.id)
        let benchWidgetLibraryFile = directory.appendingPathComponent("bench-widget-library.json")
        try SharedLibrary.write(benchData, to: benchWidgetLibraryFile)
        var benchDates = WidgetSchedule.displayTimelineDates(data: benchData, from: benchNow, until: benchHorizon, calendar: benchmarkCalendar)
        let benchWindows = WideLessonPlanner.windows(data: benchData, at: benchNow, calendar: benchmarkCalendar)
        benchDates += benchWindows.flatMap { [$0.visibleFrom, $0.end] }.filter { $0 > benchNow && $0 < benchHorizon }
        benchDates = Array(Set(benchDates)).sorted()
        precondition(benchDates.count >= 20, "Expected 5-minute progress ticks across the 24-hour horizon")
        var hoistedReads = 0
        let hoistedStart = Date()
        let hoistedData = try SharedLibrary.readResult(candidates: [benchWidgetLibraryFile]) { file in
            hoistedReads += 1
            return SharedLibrary.readResult(from: file)
        }.get()
        var hoistedCovered = 0
        for date in benchDates {
            let schedule = WidgetSchedule.daySchedule(data: hoistedData, at: date, calendar: benchmarkCalendar)
            if schedule.lessons.count == 1, benchWindows.contains(where: { $0.covers(schedule.lessons[0], tableID: hoistedData.selectedID, at: date) }) {
                hoistedCovered += 1
            }
        }
        let hoistedMs = Date().timeIntervalSince(hoistedStart) * 1000
        precondition(hoistedReads == 1 && hoistedCovered > 0)
        print("PASS: production widget snapshot write/read preserves selected timetable and global times; single-read candidate inspection, error messages, and hoisted 24h timeline (\(benchDates.count) entries, \(hoistedReads) file read, \(String(format: "%.2f", hoistedMs)) ms) verified")
        let conversationID = UUID()
        try store.saveConversation(id: conversationID,
            messages: [ChatMessage(role: "user", content: "按通知调课", images: [attachment])],
            modelHistory: [ChatMessage(role: "user", content: "原排9月28日调整至10月18日", images: [attachment])], importing: false, importTable: nil)
        await store.waitForPendingWrites()
        let historyBytes = try Data(contentsOf: file.appendingPathExtension("history.json"))
        precondition(!historyBytes.contains(UInt8(ascii: "\n")), "library.json.history.json should be compact JSON")
        let reopenedHistory = AppStore(storageURL: file)
        await reopenedHistory.waitForInitialLoad()
        precondition(reopenedHistory.conversations.first?.id == conversationID)
        precondition(reopenedHistory.conversations.first?.messages.first?.images.isEmpty == true)
        precondition(reopenedHistory.conversations.first?.modelHistory.first?.content.contains("10月18日") == true)
        let beforeFirstEdit = reopenedHistory.revisions.last!
        try reopenedHistory.restoreRevision(beforeFirstEdit.id)
        await reopenedHistory.waitForPendingWrites()
        let restoredHistory = AppStore(storageURL: file)
        await restoredHistory.waitForInitialLoad()
        precondition(restoredHistory.table.courses.isEmpty)
        precondition(restoredHistory.revisions.first?.title == "恢复历史记录")
        try restoredHistory.restoreRevision(restoredHistory.revisions.first!.id)
        await restoredHistory.waitForPendingWrites()
        let recoveredHistory = AppStore(storageURL: file)
        await recoveredHistory.waitForInitialLoad()
        precondition(recoveredHistory.table.courses.first?.name == "英语" && recoveredHistory.profile == profile)
        precondition(recoveredHistory.conversations.first?.id == conversationID)
        print("PASS: conversations persist across reopen without original image storage; historical restore preserves current state and can be reversed after restart")

        // Verify off-MainActor widget writes and skipping redundant .active syncs
        let syncFile = directory.appendingPathComponent("sync-library.json")
        let syncWidgetFile = directory.appendingPathComponent("sync-widget.json")
        let syncStats = OSAllocatedUnfairLock(initialState: (writes: 0, sawMainThread: false))
        let syncStore = AppStore(storageURL: syncFile) { value in
            let onMain = isOnMainThread()
            syncStats.withLock {
                $0.writes += 1
                if onMain { $0.sawMainThread = true }
            }
            try SharedLibrary.write(value, to: syncWidgetFile)
        }
        await syncStore.waitForInitialLoad()
        var stats = syncStats.withLock { $0 }
        precondition(stats.writes == 1 && !stats.sawMainThread, "Initial widget sync should run off MainActor")
        syncStore.syncWidgets()
        await syncStore.waitForPendingWrites()
        stats = syncStats.withLock { $0 }
        precondition(stats.writes == 1, "Unchanged .active sync should skip redundant widget disk write")
        syncStore.syncWidgets(force: true)
        await syncStore.waitForPendingWrites()
        stats = syncStats.withLock { $0 }
        precondition(stats.writes == 2 && !stats.sawMainThread, "Forced widget sync should write off MainActor")
        try syncStore.saveCourse(english, tableID: syncStore.table.id)
        await syncStore.waitForPendingWrites()
        stats = syncStats.withLock { $0 }
        precondition(stats.writes == 3 && !stats.sawMainThread, "Mutating AppData should trigger widget sync off MainActor")
        syncStore.syncWidgets()
        await syncStore.waitForPendingWrites()
        stats = syncStats.withLock { $0 }
        precondition(stats.writes == 3, "Repeated sync after edit should skip redundant widget disk write")
        print("PASS: widget sync executes off MainActor and skips redundant disk writes when AppData is unchanged")

        // Verify strict FIFO ordering across rapid sequential edits and conversation saves
        let fifoFile = directory.appendingPathComponent("fifo-library.json")
        let fifoStore = AppStore(storageURL: fifoFile) { _ in }
        await fifoStore.waitForInitialLoad()
        for index in 1...10 {
            let item = Course(name: "课程-\(index)", location: "教室 \(index)", schedules: [CourseSchedule(weekday: ((index - 1) % 5) + 1, periods: [1, 2], weekPattern: Array(1...16))])
            try fifoStore.saveCourse(item, tableID: fifoStore.table.id)
        }
        for index in 1...5 {
            try fifoStore.saveConversation(id: UUID(),
                messages: [ChatMessage(role: "user", content: "对话-\(index)")],
                modelHistory: [ChatMessage(role: "user", content: "上下文-\(index)")],
                importing: false, importTable: nil)
        }
        await fifoStore.waitForPendingWrites()
        let reopenedFifo = AppStore(storageURL: fifoFile) { _ in }
        await reopenedFifo.waitForInitialLoad()
        precondition(reopenedFifo.table.courses.map(\.name) == (1...10).map { "课程-\($0)" })
        precondition(reopenedFifo.revisions.count == 10)
        precondition(reopenedFifo.revisions.map { $0.data.timetables[0].courses.count } == Array((0..<10).reversed()))
        precondition(reopenedFifo.conversations.count == 5 && reopenedFifo.conversations.first?.title == "对话-5")
        print("PASS: rapid sequential edits and conversation saves persist in strict FIFO order without race conditions")

        // Verify damaged file detection and async backup recovery
        try Data("{corrupt json".utf8).write(to: fifoFile)
        let damagedStore = AppStore(storageURL: fifoFile) { _ in }
        await damagedStore.waitForInitialLoad()
        precondition(damagedStore.loadFailed && damagedStore.error != nil)
        damagedStore.recoverBackup()
        await damagedStore.waitForPendingWrites()
        precondition(!damagedStore.loadFailed && damagedStore.error == nil)
        precondition(damagedStore.table.courses.count == 9)
        let preservedDamaged = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("library-damaged-") }
        precondition(!preservedDamaged.isEmpty, "Damaged library.json must be preserved before recovery")
        print("PASS: damaged library detection and async backup recovery restore data and preserve damaged file")

        // Benchmark before-and-after main-thread latency and byte size on a 30-revision, 20-conversation dataset
        let benchFile = directory.appendingPathComponent("bench-library.json")
        let benchWidgetFile = directory.appendingPathComponent("bench-widget.json")
        let benchStore = AppStore(storageURL: benchFile) { value in
            try SharedLibrary.write(value, to: benchWidgetFile)
        }
        await benchStore.waitForInitialLoad()
        for rev in 1...30 {
            let item = Course(name: "基准课程-\(rev)", location: "教学楼 A\(100 + rev)", teacher: "教师 \(rev)",
                schedules: [CourseSchedule(weekday: ((rev - 1) % 5) + 1, periods: [1, 2], weekPattern: Array(1...20))])
            try benchStore.saveCourse(item, tableID: benchStore.table.id)
        }
        for conv in 1...20 {
            let msgs = (1...10).map { ChatMessage(role: $0 % 2 == 1 ? "user" : "assistant", content: "第 \(conv) 组对话消息 \($0)：请帮我调整本周课程安排并保留原有教室信息。") }
            try benchStore.saveConversation(id: UUID(), messages: msgs, modelHistory: msgs, importing: false, importTable: nil)
        }
        await benchStore.waitForPendingWrites()
        let benchHistoryFile = benchFile.appendingPathExtension("history.json")
        let compactLibBytes = try Data(contentsOf: benchFile)
        let compactHistoryBytes = try Data(contentsOf: benchHistoryFile)
        let prettyLibBytes = try JSONCoding.encoder().encode(benchStore.data)
        let prettyHistoryBytes = try JSONCoding.encoder().encode(benchStore.archive)
        precondition(compactLibBytes.count < prettyLibBytes.count, "Compact library.json must be smaller than pretty-printed")
        precondition(compactHistoryBytes.count < prettyHistoryBytes.count, "Compact history.json must be smaller than pretty-printed")

        let clock = ContinuousClock()
        let baselineFile = directory.appendingPathComponent("baseline-library.json")
        let baselineBackup = baselineFile.appendingPathExtension("backup")
        let baselineHistory = baselineFile.appendingPathExtension("history.json")
        let baselineWidget = directory.appendingPathComponent("baseline-widget.json")
        let baselineDuration = try clock.measure {
            for _ in 0..<5 {
                let encodedData = try JSONCoding.encoder().encode(benchStore.data)
                try encodedData.write(to: baselineBackup, options: [.atomic, .completeFileProtection])
                try JSONCoding.encoder().encode(benchStore.archive).write(to: baselineHistory, options: [.atomic, .completeFileProtection])
                try encodedData.write(to: baselineFile, options: [.atomic, .completeFileProtection])
                try JSONCoding.encoder().encode(benchStore.data).write(to: baselineWidget, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        }
        let asyncMainThreadDuration = try clock.measure {
            for index in 0..<5 {
                let extra = Course(name: "响应测试-\(index)", location: "新教室", schedules: [CourseSchedule(weekday: 1, periods: [3, 4], weekPattern: [1, 2, 3])])
                try benchStore.saveCourse(extra, tableID: benchStore.table.id)
            }
        }
        await benchStore.waitForPendingWrites()
        precondition(asyncMainThreadDuration < baselineDuration, "Async MainActor mutation latency should beat synchronous disk I/O baseline")
        print("PASS: 30-revision/20-conversation benchmark — library.json \(prettyLibBytes.count)B -> \(compactLibBytes.count)B, history.json \(prettyHistoryBytes.count)B -> \(compactHistoryBytes.count)B, 5-edit MainActor time \(baselineDuration) -> \(asyncMainThreadDuration)")
        print("PASS: actual AppStore direct AI edit → atomic library.json save → reopen → undo → stale edit rejected without file mutation; empty location and global time preserved")
    }
}
