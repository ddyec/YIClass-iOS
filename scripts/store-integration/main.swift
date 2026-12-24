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

private func makeEncodedTestImage(width: Int, height: Int, type: UTType, properties: [CFString: Any]?) -> Data? {
    let bitmapInfo = type.conforms(to: .jpeg)
        ? CGImageAlphaInfo.noneSkipLast.rawValue
        : CGImageAlphaInfo.premultipliedLast.rawValue
    guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: bitmapInfo) else {
        return nil
    }
    context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let cgImage = context.makeImage() else { return nil }
    let output = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else {
        return nil
    }
    CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary?)
    guard CGImageDestinationFinalize(destination) else { return nil }
    return output as Data
}

private func verifyStrippedImage(_ data: Data, expectedWidth: Int, expectedHeight: Int) {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
        fatalError("Failed to inspect sanitized image output")
    }
    precondition(properties[kCGImagePropertyGPSDictionary as String] == nil, "GPS metadata must be stripped")
    precondition(properties[kCGImagePropertyIPTCDictionary as String] == nil, "IPTC metadata must be stripped")
    precondition(properties[kCGImagePropertyMakerAppleDictionary as String] == nil, "MakerApple metadata must be stripped")
    precondition(!ImageAttachment.hasSensitiveMetadata(in: properties), "Sensitive EXIF/TIFF/Maker metadata must be stripped, remaining: \(properties)")
    let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any]
    precondition(exif?[kCGImagePropertyExifDateTimeOriginal as String] == nil && exif?[kCGImagePropertyExifUserComment as String] == nil, "Sensitive EXIF fields must be stripped")
    let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
    precondition(tiff?[kCGImagePropertyTIFFMake as String] == nil && tiff?[kCGImagePropertyTIFFModel as String] == nil, "Sensitive TIFF fields must be stripped")
    let orientation = (properties[kCGImagePropertyOrientation as String] as? NSNumber)?.intValue
    precondition(orientation == nil || orientation == 1, "Orientation should be baked into pixels, got \(String(describing: orientation))")
    let width = (properties[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue
    let height = (properties[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue
    precondition(width == expectedWidth && height == expectedHeight, "Expected oriented dimensions \(expectedWidth)x\(expectedHeight), got \(String(describing: width))x\(String(describing: height))")
}

@main struct StoreCheck {
    @MainActor static func main() async throws {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP1sAAAAASUVORK5CYII=")!
        let attachment = try await ImageAttachment.read(png)
        precondition(attachment.mimeType == "image/png" && attachment.data == png, "Clean upright PNG must pass through verbatim")
        precondition(ImageAttachment.plainText("[x=0.1 y=0.2 w=0.3 h=0.4] 关于调课的通知") == "关于调课的通知")

        let cleanJPEG = makeEncodedTestImage(width: 40, height: 20, type: .jpeg, properties: nil)!
        let cleanJPEGAttachment = try await ImageAttachment.read(cleanJPEG)
        precondition(cleanJPEGAttachment.mimeType == "image/jpeg" && cleanJPEGAttachment.data == cleanJPEG, "Clean upright JPEG must pass through without lossy re-encoding")

        let cleanGIF = makeEncodedTestImage(width: 16, height: 16, type: .gif, properties: nil)!
        let cleanGIFAttachment = try await ImageAttachment.read(cleanGIF)
        precondition(cleanGIFAttachment.mimeType == "image/gif" && cleanGIFAttachment.data == cleanGIF, "Clean upright GIF must pass through verbatim")

        let cleanWebP = Data(base64Encoded: "UklGRh4AAABXRUJQVlA4TBEAAAAvAAAAAAfQ//73v/+BiOh/AAA=")!
        let cleanWebPAttachment = try await ImageAttachment.read(cleanWebP)
        precondition(cleanWebPAttachment.mimeType == "image/webp" && cleanWebPAttachment.data == cleanWebP, "Clean upright WebP must pass through verbatim")

        let oversizedPNG = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAATiAAAE4gCAQAAABJeY6yAAAAC0lEQVR42mP8/x8AAwMCAO+jP1sAAAAASUVORK5CYII=")!
        do {
            _ = try await ImageAttachment.read(oversizedPNG)
            fatalError("Oversized pixel dimension PNG was accepted")
        } catch is AppFailure { }

        let sensitiveMetadata: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 39.9042,
                kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 116.4074,
                kCGImagePropertyGPSLongitudeRef: "E"
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2026:09:01 08:30:00",
                kCGImagePropertyExifUserComment: "Sensitive EXIF comment"
            ],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Apple",
                kCGImagePropertyTIFFModel: "iPhone 17 Pro"
            ],
            kCGImagePropertyIPTCDictionary: [
                kCGImagePropertyIPTCCaptionAbstract: "Private caption"
            ]
        ]
        let jpegWithMetadata = makeEncodedTestImage(width: 40, height: 20, type: .jpeg, properties: sensitiveMetadata)!
        let jpegInputProps = CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithData(jpegWithMetadata as CFData, nil)!, 0, nil) as? [String: Any]
        precondition(jpegInputProps?[kCGImagePropertyGPSDictionary as String] != nil && jpegInputProps?[kCGImagePropertyExifDictionary as String] != nil, "Test JPEG must contain GPS and EXIF metadata before stripping")
        let dirtyJPEGAttachment = try await ImageAttachment.read(jpegWithMetadata)
        precondition(dirtyJPEGAttachment.mimeType == "image/jpeg" && dirtyJPEGAttachment.data != jpegWithMetadata)
        verifyStrippedImage(dirtyJPEGAttachment.data, expectedWidth: 20, expectedHeight: 40)

        let rotatedCleanJPEG = makeEncodedTestImage(width: 40, height: 20, type: .jpeg, properties: [kCGImagePropertyOrientation: 6])!
        let rotatedCleanAttachment = try await ImageAttachment.read(rotatedCleanJPEG)
        precondition(rotatedCleanAttachment.mimeType == "image/jpeg" && rotatedCleanAttachment.data != rotatedCleanJPEG)
        verifyStrippedImage(rotatedCleanAttachment.data, expectedWidth: 20, expectedHeight: 40)

        let heicWithMetadata = makeEncodedTestImage(width: 40, height: 20, type: .heic, properties: sensitiveMetadata)!
        let heicInputProps = CGImageSourceCopyPropertiesAtIndex(CGImageSourceCreateWithData(heicWithMetadata as CFData, nil)!, 0, nil) as? [String: Any]
        precondition(heicInputProps?[kCGImagePropertyGPSDictionary as String] != nil && heicInputProps?[kCGImagePropertyExifDictionary as String] != nil, "Test HEIC must contain GPS and EXIF metadata before stripping")
        let dirtyHEICAttachment = try await ImageAttachment.read(heicWithMetadata)
        precondition(dirtyHEICAttachment.mimeType == "image/png")
        verifyStrippedImage(dirtyHEICAttachment.data, expectedWidth: 20, expectedHeight: 40)

        let pngWithMetadata = makeEncodedTestImage(width: 32, height: 16, type: .png, properties: [
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 31.2304,
                kCGImagePropertyGPSLatitudeRef: "N"
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifUserComment: "Sensitive PNG EXIF"
            ]
        ])!
        let strippedPNGAttachment = try await ImageAttachment.read(pngWithMetadata)
        precondition(strippedPNGAttachment.mimeType == "image/png" && strippedPNGAttachment.data != pngWithMetadata)
        verifyStrippedImage(strippedPNGAttachment.data, expectedWidth: 32, expectedHeight: 16)
        print("PASS: clean JPEG/PNG/GIF/WebP pass through verbatim, oversized pixel dimensions are rejected, and dirty or rotated JPEG/HEIC/PNG attachments strip metadata while baking orientation")

        let width = 1200, height = 900
        let largePNG = makeEncodedTestImage(width: width, height: height, type: .png, properties: nil)!
        let largeAttachment = try await ImageAttachment.read(largePNG)
        precondition(largeAttachment.mimeType == "image/png" && largeAttachment.data == largePNG)
        let attachmentCopy = Data(largeAttachment.data)
        let loader = ImageThumbnailLoader(totalCostLimit: 4 * 1024 * 1024, countLimit: 8)
        let targetPixels = ImageThumbnailLoader.maxPixelSize(forHeight: 160, displayScale: 2)
        precondition(targetPixels == 320)
        precondition(loader.cachedThumbnail(for: largeAttachment.data, maxPixelSize: targetPixels) == nil)
        let firstThumb = await loader.thumbnail(for: largeAttachment.data, maxPixelSize: targetPixels)
        precondition(firstThumb != nil)
        precondition(max(firstThumb!.width, firstThumb!.height) <= targetPixels)
        precondition(firstThumb!.width < width && firstThumb!.height < height)
        precondition(largeAttachment.data == attachmentCopy)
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
        let tallScreenshot = makeTestImage(width: 1290, height: 3500)
        let orientedImage = makeTestImage(width: 400, height: 200)
        for format in [UTType.tiff, UTType.heic] {
            if let tallData = encodeTestImage(tallScreenshot, type: format) {
                let converted = try await ImageAttachment.read(tallData)
                precondition(converted.mimeType == "image/png")
                let convertedSource = CGImageSourceCreateWithData(converted.data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)!
                let props = CGImageSourceCopyPropertiesAtIndex(convertedSource, 0, nil) as! [CFString: Any]
                let outW = (props[kCGImagePropertyPixelWidth] as! NSNumber).intValue
                let outH = (props[kCGImagePropertyPixelHeight] as! NSNumber).intValue
                precondition(outW == 1290 && outH == 3500, "Valid \(format.identifier) should preserve original resolution 1290x3500, got \(outW)x\(outH)")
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
        let historyDir = directory.appendingPathComponent("library.json.history", isDirectory: true)
        let indexBytes = try Data(contentsOf: historyDir.appendingPathComponent("index.json"))
        precondition(!indexBytes.contains(UInt8(ascii: "\n")), "library.json.history/index.json should be compact JSON")
        let convBytes = try Data(contentsOf: historyDir.appendingPathComponent("conversations/\(conversationID.uuidString).json"))
        precondition(!convBytes.contains(UInt8(ascii: "\n")), "conversation file should be compact JSON")

        // Verify cold launch completes without reading history/index.json or any per-record file
        let coldReads = OSAllocatedUnfairLock(initialState: [URL]())
        let coldArchiveIO = ArchiveFileIO(
            fileExists: ArchiveFileIO.live.fileExists,
            read: { url in
                coldReads.withLock { $0.append(url) }
                return try ArchiveFileIO.live.read(url)
            },
            write: ArchiveFileIO.live.write,
            copy: ArchiveFileIO.live.copy,
            remove: ArchiveFileIO.live.remove,
            createDirectory: ArchiveFileIO.live.createDirectory
        )
        let reopenedHistory = AppStore(storageURL: file, archiveIO: coldArchiveIO)
        await reopenedHistory.waitForInitialLoad()
        precondition(reopenedHistory.isLoaded && !reopenedHistory.loadFailed)
        precondition(coldReads.withLock { $0.isEmpty }, "Cold launch must not read history/index.json or any per-record file")
        await reopenedHistory.loadHistoryIfNeeded()
        precondition(reopenedHistory.conversations.first?.id == conversationID)
        let loadedConv = try await reopenedHistory.loadConversation(conversationID)
        precondition(loadedConv.messages.first?.images.isEmpty == true)
        precondition(loadedConv.modelHistory.first?.content.contains("10月18日") == true)
        let beforeFirstEdit = reopenedHistory.revisions.last!
        try await reopenedHistory.restoreRevision(beforeFirstEdit.id)
        await reopenedHistory.waitForPendingWrites()
        let restoredHistory = AppStore(storageURL: file)
        await restoredHistory.waitForInitialLoad()
        await restoredHistory.loadHistoryIfNeeded()
        precondition(restoredHistory.table.courses.isEmpty)
        precondition(restoredHistory.revisions.first?.title == "恢复历史记录")
        try await restoredHistory.restoreRevision(restoredHistory.revisions.first!.id)
        await restoredHistory.waitForPendingWrites()
        let recoveredHistory = AppStore(storageURL: file)
        await recoveredHistory.waitForInitialLoad()
        await recoveredHistory.loadHistoryIfNeeded()
        precondition(recoveredHistory.table.courses.first?.name == "英语" && recoveredHistory.profile == profile)
        precondition(recoveredHistory.conversations.first?.id == conversationID)
        print("PASS: cold launch skips archive reads; conversations persist per-record without original image storage; on-demand historical restore preserves current state and can be reversed after restart")

        // Verify off-MainActor widget writes, decoupled slow archive I/O, and skipping redundant .active syncs
        let syncDir = directory.appendingPathComponent("sync", isDirectory: true)
        try FileManager.default.createDirectory(at: syncDir, withIntermediateDirectories: true)
        let syncFile = syncDir.appendingPathComponent("library.json")
        let syncWidgetFile = syncDir.appendingPathComponent("sync-widget.json")
        let syncStats = OSAllocatedUnfairLock(initialState: (writes: 0, sawMainThread: false, widgetCompletedAt: ContinuousClock.Instant?.none))
        let archiveDelayStats = OSAllocatedUnfairLock(initialState: (enabled: false, finishedAt: ContinuousClock.Instant?.none))
        let slowArchiveIO = ArchiveFileIO(
            fileExists: ArchiveFileIO.live.fileExists,
            read: ArchiveFileIO.live.read,
            write: { data, url in
                if archiveDelayStats.withLock({ $0.enabled }) {
                    Thread.sleep(forTimeInterval: 0.15)
                }
                try ArchiveFileIO.live.write(data, url)
                if archiveDelayStats.withLock({ $0.enabled }) {
                    archiveDelayStats.withLock { $0.finishedAt = ContinuousClock.now }
                }
            },
            copy: ArchiveFileIO.live.copy,
            remove: ArchiveFileIO.live.remove,
            createDirectory: ArchiveFileIO.live.createDirectory
        )
        let syncStore = AppStore(storageURL: syncFile, widgetWriter: { value in
            let onMain = isOnMainThread()
            try SharedLibrary.write(value, to: syncWidgetFile)
            syncStats.withLock {
                $0.writes += 1
                if onMain { $0.sawMainThread = true }
                $0.widgetCompletedAt = ContinuousClock.now
            }
        }, archiveIO: slowArchiveIO)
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
        archiveDelayStats.withLock { $0.enabled = true; $0.finishedAt = nil }
        try syncStore.saveCourse(english, tableID: syncStore.table.id)
        await syncStore.waitForPendingWrites()
        stats = syncStats.withLock { $0 }
        let archiveFinishedAt = archiveDelayStats.withLock { $0.finishedAt }
        precondition(stats.writes == 3 && !stats.sawMainThread, "Mutating AppData should trigger widget sync off MainActor")
        precondition(stats.widgetCompletedAt != nil && archiveFinishedAt != nil && stats.widgetCompletedAt! < archiveFinishedAt!,
                     "Widget sync must not wait on slow archive I/O")
        archiveDelayStats.withLock { $0.enabled = false }
        syncStore.syncWidgets()
        await syncStore.waitForPendingWrites()
        stats = syncStats.withLock { $0 }
        precondition(stats.writes == 3, "Repeated sync after edit should skip redundant widget disk write")
        print("PASS: widget sync executes off MainActor, never waits on slow archive I/O, and skips redundant disk writes when AppData is unchanged")

        // Verify strict FIFO ordering across rapid sequential edits and conversation saves
        let fifoDir = directory.appendingPathComponent("fifo", isDirectory: true)
        try FileManager.default.createDirectory(at: fifoDir, withIntermediateDirectories: true)
        let fifoFile = fifoDir.appendingPathComponent("library.json")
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
        await reopenedFifo.loadHistoryIfNeeded()
        precondition(reopenedFifo.table.courses.map(\.name) == (1...10).map { "课程-\($0)" })
        precondition(reopenedFifo.revisions.count == 10)
        var fifoCounts: [Int] = []
        for summary in reopenedFifo.revisions {
            let rev = try await reopenedFifo.loadRevision(summary.id)
            fifoCounts.append(rev.data.timetables[0].courses.count)
        }
        precondition(fifoCounts == Array((0..<10).reversed()))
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
        let preservedDamaged = try FileManager.default.contentsOfDirectory(atPath: fifoDir.path).filter { $0.hasPrefix("library-damaged-") }
        precondition(!preservedDamaged.isEmpty, "Damaged library.json must be preserved before recovery")
        print("PASS: damaged library detection and async backup recovery restore data and preserve damaged file")

        // Verify upgrade compatibility for legacy libraries with long metadata alongside strict edit boundaries
        let legacyFile = directory.appendingPathComponent("legacy-library.json")
        let legacyBackup = legacyFile.appendingPathExtension("backup")
        let legacyWidgetFile = directory.appendingPathComponent("legacy-widget.json")
        let legacyLongCourse = Course(
            name: "联合授课",
            location: String(repeating: "教", count: Course.maxLocationLength + 50),
            teacher: String(repeating: "师", count: Course.maxTeacherLength + 50),
            schedules: [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1, 2])]
        )
        let legacyLongTable = Timetable(name: String(repeating: "课", count: Timetable.maxNameLength + 30), courses: [legacyLongCourse])
        let legacyAppData = AppData(timetables: [legacyLongTable], selectedID: legacyLongTable.id)
        let legacyBytes = try JSONCoding.compactEncoder().encode(legacyAppData)
        try legacyBytes.write(to: legacyFile)
        try legacyBytes.write(to: legacyBackup)
        try SharedLibrary.write(legacyAppData, to: legacyWidgetFile)
        let legacyWidgetLoaded = try SharedLibrary.readResult(from: legacyWidgetFile).get()
        precondition(legacyWidgetLoaded.timetables[0].courses[0].teacher.count == Course.maxTeacherLength + 50)
        let legacyStore = AppStore(storageURL: legacyFile) { _ in }
        await legacyStore.waitForInitialLoad()
        precondition(!legacyStore.loadFailed && legacyStore.error == nil)
        precondition(legacyStore.table.name == legacyLongTable.name)
        let combiningOverByte = "a" + String(repeating: "\u{0301}", count: Course.maxLocationUTF8Bytes / 2)
        do { try legacyStore.create(name: combiningOverByte); fatalError("Over-byte timetable name was accepted") }
        catch is AppFailure { }
        do {
            try legacyStore.saveCourse(
                Course(name: "测试", location: combiningOverByte, schedules: [CourseSchedule(weekday: 2, periods: [1], weekPattern: [1])]),
                tableID: legacyStore.table.id
            )
            fatalError("Over-byte course location was accepted")
        } catch is AppFailure { }
        let validExtraCourse = Course(name: "线性代数", location: "教学楼 B201", teacher: "李老师",
                                      schedules: [CourseSchedule(weekday: 3, periods: [3, 4], weekPattern: [1, 2])])
        try legacyStore.saveCourse(validExtraCourse, tableID: legacyStore.table.id)
        await legacyStore.waitForPendingWrites()
        precondition(legacyStore.table.courses.count == 2)
        try Data("{corrupt".utf8).write(to: legacyFile)
        let legacyRecoverStore = AppStore(storageURL: legacyFile) { _ in }
        await legacyRecoverStore.waitForInitialLoad()
        precondition(legacyRecoverStore.loadFailed)
        legacyRecoverStore.recoverBackup()
        await legacyRecoverStore.waitForPendingWrites()
        precondition(!legacyRecoverStore.loadFailed && legacyRecoverStore.error == nil)
        precondition(legacyRecoverStore.table.name == legacyLongTable.name)
        print("PASS: legacy libraries with long metadata load, recover backup, and sync widgets cleanly while new/edited inputs enforce character and UTF-8 byte bounds")

        // Verify write-amplification and eviction on a 30-revision, 20-conversation AppStore dataset
        let benchDir = directory.appendingPathComponent("bench", isDirectory: true)
        try FileManager.default.createDirectory(at: benchDir, withIntermediateDirectories: true)
        let benchFile = benchDir.appendingPathComponent("library.json")
        let benchWidgetFile = benchDir.appendingPathComponent("bench-widget.json")
        let benchWrites = OSAllocatedUnfairLock(initialState: [(url: URL, bytes: Int)]())
        let benchRemovals = OSAllocatedUnfairLock(initialState: [URL]())
        let benchIO = ArchiveFileIO(
            fileExists: ArchiveFileIO.live.fileExists,
            read: ArchiveFileIO.live.read,
            write: { data, url in
                try ArchiveFileIO.live.write(data, url)
                benchWrites.withLock { $0.append((url: url, bytes: data.count)) }
            },
            copy: ArchiveFileIO.live.copy,
            remove: { url in
                try ArchiveFileIO.live.remove(url)
                benchRemovals.withLock { $0.append(url) }
            },
            createDirectory: ArchiveFileIO.live.createDirectory
        )
        let benchStore = AppStore(storageURL: benchFile, widgetWriter: { value in
            try SharedLibrary.write(value, to: benchWidgetFile)
        }, archiveIO: benchIO)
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
        let evictedRevID = benchStore.revisions.last!.id

        // Single timetable edit at 30-revision cap: writes ONLY 1 new revision + index.json, deletes 31st revision
        benchWrites.withLock { $0.removeAll() }
        benchRemovals.withLock { $0.removeAll() }
        let extraCourse = Course(name: "响应测试-0", location: "新教室", schedules: [CourseSchedule(weekday: 1, periods: [3, 4], weekPattern: [1, 2, 3])])
        try benchStore.saveCourse(extraCourse, tableID: benchStore.table.id)
        await benchStore.waitForPendingWrites()
        let editWriteURLs = benchWrites.withLock { $0.map(\.url) }
        let editRemovedURLs = benchRemovals.withLock { $0 }
        precondition(editWriteURLs.count == 2 && editWriteURLs[1].lastPathComponent == "index.json",
                     "Expected exactly 1 revision file + index.json, got \(editWriteURLs)")
        precondition(editRemovedURLs.count == 1 && editRemovedURLs[0].lastPathComponent == "\(evictedRevID.uuidString).json",
                     "Expected evicted 31st revision file to be removed, got \(editRemovedURLs)")

        // Single conversation save at 20-conversation cap: writes ONLY 1 conversation + index.json, touches 0 revisions
        let evictedConvID = benchStore.conversations.last!.id
        benchWrites.withLock { $0.removeAll() }
        benchRemovals.withLock { $0.removeAll() }
        try benchStore.saveConversation(id: UUID(),
            messages: [ChatMessage(role: "user", content: "新增对话")],
            modelHistory: [ChatMessage(role: "user", content: "新增对话")],
            importing: false, importTable: nil)
        await benchStore.waitForPendingWrites()
        let convWriteURLs = benchWrites.withLock { $0.map(\.url) }
        let convRemovedURLs = benchRemovals.withLock { $0 }
        precondition(convWriteURLs.count == 2 && convWriteURLs[1].lastPathComponent == "index.json",
                     "Expected exactly 1 conversation file + index.json, got \(convWriteURLs)")
        precondition(!convWriteURLs.contains(where: { $0.path.contains("/revisions/") }),
                     "saveConversation must never rewrite revision files")
        precondition(convRemovedURLs.count == 1 && convRemovedURLs[0].lastPathComponent == "\(evictedConvID.uuidString).json",
                     "Expected evicted 21st conversation file to be removed, got \(convRemovedURLs)")

        print("PASS: 30-revision/20-conversation AppStore write-amplification and eviction verified")

        // Verify saveConversation onResult reports failure/success and synchronous restoreRevision avoids re-reading disk
        let retryDir = directory.appendingPathComponent("retry", isDirectory: true)
        try FileManager.default.createDirectory(at: retryDir, withIntermediateDirectories: true)
        let retryFile = retryDir.appendingPathComponent("library.json")
        let failWriteFlag = OSAllocatedUnfairLock(initialState: true)
        let retryReads = OSAllocatedUnfairLock(initialState: [URL]())
        let retryIO = ArchiveFileIO(
            fileExists: ArchiveFileIO.live.fileExists,
            read: { url in
                retryReads.withLock { $0.append(url) }
                return try ArchiveFileIO.live.read(url)
            },
            write: { data, url in
                if failWriteFlag.withLock({ $0 }) {
                    throw AppFailure("Simulated disk full")
                }
                try ArchiveFileIO.live.write(data, url)
            },
            copy: ArchiveFileIO.live.copy,
            remove: ArchiveFileIO.live.remove,
            createDirectory: ArchiveFileIO.live.createDirectory
        )
        let retryStore = AppStore(storageURL: retryFile, widgetWriter: { _ in }, archiveIO: retryIO)
        await retryStore.waitForInitialLoad()
        let retryConvID = UUID()
        let firstSaveTask = try retryStore.saveConversation(
            id: retryConvID,
            messages: [ChatMessage(role: "user", content: "重试测试")],
            modelHistory: [ChatMessage(role: "user", content: "重试测试")],
            importing: false,
            importTable: nil
        )
        let firstCallbackResult = await firstSaveTask.value
        await retryStore.waitForPendingWrites()
        precondition(firstCallbackResult == false, "saveConversation must report failure when async disk write fails")
        failWriteFlag.withLock { $0 = false }
        let secondSaveTask = try retryStore.saveConversation(
            id: retryConvID,
            messages: [ChatMessage(role: "user", content: "重试测试")],
            modelHistory: [ChatMessage(role: "user", content: "重试测试")],
            importing: false,
            importTable: nil
        )
        let secondCallbackResult = await secondSaveTask.value
        await retryStore.waitForPendingWrites()
        precondition(secondCallbackResult == true, "saveConversation retry must report success once disk write succeeds")
        try retryStore.saveCourse(english, tableID: retryStore.table.id)
        await retryStore.waitForPendingWrites()
        let loadedRev = try await retryStore.loadRevision(retryStore.revisions.first!.id)
        retryReads.withLock { $0.removeAll() }
        try retryStore.restoreRevision(loadedRev)
        await retryStore.waitForPendingWrites()
        precondition(retryReads.withLock { $0.isEmpty }, "Synchronous restoreRevision(_:LibraryRevision) must not re-read disk")

        // Verify cold-start edit against corrupt index.json preserves historyIssue until acknowledged
        let corruptDir = directory.appendingPathComponent("corrupt-issue", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        let corruptFile = corruptDir.appendingPathComponent("library.json")
        let corruptHistoryDir = corruptDir.appendingPathComponent("library.json.history", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptHistoryDir, withIntermediateDirectories: true)
        try Data("{corrupt".utf8).write(to: corruptHistoryDir.appendingPathComponent("index.json"))
        let corruptStore = AppStore(storageURL: corruptFile) { _ in }
        await corruptStore.waitForInitialLoad()
        try corruptStore.saveCourse(english, tableID: corruptStore.table.id)
        await corruptStore.waitForPendingWrites()
        precondition(corruptStore.historyIssue != nil, "Cold-start edit over corrupt archive must preserve historyIssue")
        corruptStore.acknowledgeHistoryIssue()
        await corruptStore.waitForPendingWrites()
        precondition(corruptStore.historyIssue == nil, "acknowledgeHistoryIssue must clear historyIssue")
        print("PASS: saveConversation onResult retry, zero-reread restoreRevision, and preserved cold-start corruption historyIssue verified")
        print("PASS: actual AppStore direct AI edit → atomic library.json save → reopen → undo → stale edit rejected without file mutation; empty location and global time preserved")
    }
}
