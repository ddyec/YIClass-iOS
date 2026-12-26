import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import YIClassCore
#if canImport(CryptoKit)
import CryptoKit
#endif
#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
#endif

enum ImageAttachment {
    private static let sensitiveMetadataKeys: [String] = [
        kCGImagePropertyGPSDictionary as String,
        kCGImagePropertyExifDictionary as String,
        kCGImagePropertyExifAuxDictionary as String,
        kCGImagePropertyTIFFDictionary as String,
        kCGImagePropertyIPTCDictionary as String,
        kCGImagePropertyMakerAppleDictionary as String,
        kCGImagePropertyMakerCanonDictionary as String,
        kCGImagePropertyMakerNikonDictionary as String,
        kCGImagePropertyMakerMinoltaDictionary as String,
        kCGImagePropertyMakerFujiDictionary as String,
        kCGImagePropertyMakerOlympusDictionary as String,
        kCGImagePropertyMakerPentaxDictionary as String,
        kCGImageProperty8BIMDictionary as String,
        kCGImagePropertyDNGDictionary as String,
        kCGImagePropertyCIFFDictionary as String
    ]

    struct ValidatedImageSource {
        let source: CGImageSource
        let typeIdentifier: CFString
        let properties: [String: Any]
        let validation: ImageAttachmentBounds.DimensionValidation
        let conversionMaxPixelSize: Int
    }

    static func validatedImageSource(
        from data: Data,
        unreadableMessage: String = "无法读取图片，请选择 20 MB 以下的图片。"
    ) throws -> ValidatedImageSource {
        try Task.checkCancellation()
        guard ImageAttachmentBounds.isValidByteCount(data.count),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source) else {
            throw AppFailure(unreadableMessage)
        }
        try Task.checkCancellation()
        let properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]) ?? [:]
        let declaredWidth = pixelDimension(from: properties[kCGImagePropertyPixelWidth as String])
        let declaredHeight = pixelDimension(from: properties[kCGImagePropertyPixelHeight as String])
        let validation = ImageAttachmentBounds.validateDimensions(width: declaredWidth, height: declaredHeight)
        guard let conversionMaxPixelSize = ImageAttachmentBounds.conversionMaxPixelSize(for: validation) else {
            throw AppFailure("图片尺寸过大，请缩小后重试。")
        }
        return ValidatedImageSource(
            source: source,
            typeIdentifier: identifier,
            properties: properties,
            validation: validation,
            conversionMaxPixelSize: conversionMaxPixelSize
        )
    }

    static func read(_ data: Data) async throws -> ChatImage {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) {
            try readSynchronously(data)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    static func readSynchronously(_ data: Data) throws -> ChatImage {
        let validated = try validatedImageSource(from: data)
        let type = UTType(validated.typeIdentifier as String)
        let orientation = imageOrientation(from: validated.properties)
        let passThroughFormats: [(UTType, String)] = [
            (.jpeg, "image/jpeg"),
            (.png, "image/png"),
            (.gif, "image/gif"),
            (.webP, "image/webp")
        ]
        // Pass through clean, upright supported images with validated dimensions verbatim
        // to avoid unnecessary lossy re-encoding or format conversion.
        if case .valid = validated.validation,
           orientation == 1,
           !hasSensitiveMetadata(in: validated.properties),
           let mime = passThroughFormats.first(where: { type?.conforms(to: $0.0) == true })?.1 {
            try Task.checkCancellation()
            return ChatImage(data: data, mimeType: mime)
        }
        try Task.checkCancellation()
        guard let image = decodeOrientedImage(
            from: validated.source,
            validation: validated.validation,
            maxPixelSize: validated.conversionMaxPixelSize,
            orientation: orientation
        ) else {
            throw AppFailure("图片格式无法转换，请使用 JPEG 或 PNG。")
        }
        // Re-encode without EXIF, GPS, TIFF, IPTC, or camera maker metadata
        // while keeping validated pixel resolution and baked-in visual orientation.
        try Task.checkCancellation()
        if type?.conforms(to: .jpeg) == true {
            var producedOutput = false
            for quality in [CGFloat(0.92), CGFloat(0.85)] {
                try Task.checkCancellation()
                if let encoded = encodeStripped(image, as: .jpeg, quality: quality) {
                    producedOutput = true
                    if encoded.count <= ImageAttachmentBounds.maxByteCount {
                        return ChatImage(data: encoded, mimeType: "image/jpeg")
                    }
                }
            }
            throw AppFailure(producedOutput ? "转换后的图片超过 20 MB，请使用 JPEG 或 PNG。" : "图片格式无法转换，请使用 JPEG 或 PNG。")
        }
        try Task.checkCancellation()
        guard let encoded = encodeStripped(image, as: .png) else {
            throw AppFailure("图片格式无法转换，请使用 JPEG 或 PNG。")
        }
        guard encoded.count <= ImageAttachmentBounds.maxByteCount else {
            throw AppFailure("转换后的图片超过 20 MB，请使用 JPEG 或 PNG。")
        }
        return ChatImage(data: encoded, mimeType: "image/png")
    }

    static func isRecognizedImageData(_ data: Data) -> Bool {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let identifier = CGImageSourceGetType(source),
              let type = UTType(identifier as String) else {
            return false
        }
        return type.conforms(to: .image)
    }

    static func makeThumbnailCGImage(for data: Data, maxPixelSize: Int) -> CGImage? {
        guard ImageAttachmentBounds.isValidByteCount(data.count),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) != nil else {
            return nil
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
        let declaredWidth = pixelDimension(from: properties?[kCGImagePropertyPixelWidth as String])
        let declaredHeight = pixelDimension(from: properties?[kCGImagePropertyPixelHeight as String])
        let validation = ImageAttachmentBounds.validateDimensions(width: declaredWidth, height: declaredHeight)
        guard let boundedPixelSize = ImageAttachmentBounds.thumbnailMaxPixelSize(
            for: validation,
            requestedMaxPixelSize: maxPixelSize,
            byteCount: data.count
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: boundedPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func pixelDimension(from value: Any?) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite else { return Int.max }
        if doubleValue <= 0 { return 0 }
        if doubleValue >= Double(Int.max) { return Int.max }
        return Int(doubleValue.rounded(.up))
    }

    private static func imageOrientation(from properties: [String: Any]) -> UInt32 {
        let tiff = properties[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        let raw = (properties[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value
            ?? (tiff?[kCGImagePropertyTIFFOrientation as String] as? NSNumber)?.uint32Value
            ?? 1
        return (1...8).contains(raw) ? raw : 1
    }

    private static func hasSensitiveMetadata(in properties: [String: Any]) -> Bool {
        if sensitiveMetadataKeys.contains(where: { properties[$0] != nil }) {
            return true
        }
        return properties.keys.contains { $0.hasPrefix("{Maker") }
    }

    private static func decodeOrientedImage(
        from source: CGImageSource,
        validation: ImageAttachmentBounds.DimensionValidation,
        maxPixelSize: Int,
        orientation: UInt32
    ) -> CGImage? {
        if case .valid = validation, orientation == 1 {
            return CGImageSourceCreateImageAtIndex(source, 0, nil)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func encodeStripped(_ image: CGImage, as type: UTType, quality: CGFloat? = nil) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else {
            return nil
        }
        var properties: [CFString: Any] = [:]
        if let quality {
            properties[kCGImageDestinationLossyCompressionQuality] = quality
        }
        CGImageDestinationAddImage(destination, image, properties.isEmpty ? nil : properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return output as Data
    }

    static func plainText(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?m)^\[x=[^\]]+\]\s*"#, with: "", options: .regularExpression)
    }
}

#if canImport(SwiftUI) && canImport(UIKit)
final class ImageThumbnailLoader: @unchecked Sendable {
    static let shared = ImageThumbnailLoader()
    private let cache = NSCache<NSString, UIImage>()

    init() {
        cache.countLimit = 48
        cache.totalCostLimit = 24 * 1024 * 1024
    }

    func thumbnail(for data: Data, maxPixelSize: Int) async -> UIImage? {
        guard ImageAttachmentBounds.isValidByteCount(data.count) else {
            return nil
        }
        let pixelSize = max(32, maxPixelSize)
        return await Task.detached(priority: .userInitiated) { [cache] in
            guard !Task.isCancelled else { return nil }
            let key = Self.cacheKey(for: data, maxPixelSize: pixelSize) as NSString
            if let hit = cache.object(forKey: key) {
                return hit
            }
            guard let cgImage = ImageAttachment.makeThumbnailCGImage(for: data, maxPixelSize: pixelSize) else {
                return nil
            }
            let image = UIImage(cgImage: cgImage)
            let cost = cgImage.bytesPerRow * cgImage.height
            cache.setObject(image, forKey: key, cost: cost)
            return image
        }.value
    }

    private static func cacheKey(for data: Data, maxPixelSize: Int) -> String {
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(maxPixelSize)-\(data.count)-\(hex)"
    }
}

struct AttachmentThumbnailView: View {
    let image: ChatImage
    let maxHeight: CGFloat
    var cornerRadius: CGFloat = 10
    @Environment(\.displayScale) private var displayScale
    @State private var thumbnail: UIImage?

    private var targetPixelSize: Int {
        Int((max(maxHeight, 120) * max(displayScale, 2) * 1.5).rounded(.up))
    }

    var body: some View {
        Group {
            if let thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: maxHeight)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.quaternary)
                    .frame(width: min(maxHeight * 1.1, 120), height: maxHeight)
                    .overlay { ProgressView().controlSize(.small) }
            }
        }
        .task(id: "\(image.data.count)-\(image.mimeType)-\(targetPixelSize)") {
            thumbnail = await ImageThumbnailLoader.shared.thumbnail(for: image.data, maxPixelSize: targetPixelSize)
        }
    }
}
#endif
