import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import YIClassCore

enum ImageAttachment {
    static func read(_ data: Data) async throws -> ChatImage {
        try await Task.detached(priority: .userInitiated) {
            guard !data.isEmpty,
                  data.count <= ImageAttachmentBounds.maxByteCount,
                  let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let identifier = CGImageSourceGetType(source) else {
                throw AppFailure("无法读取图片，请选择 20 MB 以下的图片。")
            }
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let declaredWidth = pixelDimension(from: properties?[kCGImagePropertyPixelWidth])
            let declaredHeight = pixelDimension(from: properties?[kCGImagePropertyPixelHeight])
            let validation = ImageAttachmentBounds.validateDimensions(width: declaredWidth, height: declaredHeight)
            guard let conversionMaxPixelSize = ImageAttachmentBounds.conversionMaxPixelSize(for: validation) else {
                throw AppFailure("图片尺寸过大，请缩小后重试。")
            }
            let type = UTType(identifier as String)
            let formats: [(UTType, String)] = [(.jpeg, "image/jpeg"), (.png, "image/png"), (.gif, "image/gif"), (.webP, "image/webp")]
            if case .valid = validation,
               let mime = formats.first(where: { type?.conforms(to: $0.0) == true })?.1 {
                return ChatImage(data: data, mimeType: mime)
            }
            // Convert unsupported formats such as HEIC or TIFF to PNG while preserving validated pixel resolution.
            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: conversionMaxPixelSize
            ]
            let output = NSMutableData()
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary),
                  let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
                throw AppFailure("图片格式无法转换，请使用 JPEG 或 PNG。")
            }
            // Omit source metadata because kCGImageSourceCreateThumbnailWithTransform already applied orientation.
            CGImageDestinationAddImage(destination, image, nil)
            guard CGImageDestinationFinalize(destination), output.length <= ImageAttachmentBounds.maxByteCount else {
                throw AppFailure("转换后的图片超过 20 MB，请使用 JPEG 或 PNG。")
            }
            return ChatImage(data: output as Data, mimeType: "image/png")
        }.value
    }

    private static func pixelDimension(from value: Any?) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite else { return Int.max }
        if doubleValue <= 0 { return 0 }
        if doubleValue >= Double(Int.max) { return Int.max }
        return Int(doubleValue.rounded(.up))
    }

    static func plainText(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?m)^\[x=[^\]]+\]\s*"#, with: "", options: .regularExpression)
    }
}

final class ImageThumbnailLoader: @unchecked Sendable, Equatable {
    static let shared = ImageThumbnailLoader()

    private final class Entry {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    private let cache = NSCache<NSString, Entry>()

    init(totalCostLimit: Int = 32 * 1024 * 1024, countLimit: Int = 64) {
        cache.totalCostLimit = totalCostLimit
        cache.countLimit = countLimit
    }

    static func == (lhs: ImageThumbnailLoader, rhs: ImageThumbnailLoader) -> Bool {
        lhs === rhs
    }

    static func maxPixelSize(forHeight maxHeight: CGFloat, displayScale: CGFloat) -> Int {
        max(1, Int(ceil(maxHeight * max(displayScale, 1))))
    }

    static func cacheKey(for data: Data, maxPixelSize: Int) -> String {
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(hex)-\(max(1, maxPixelSize))"
    }

    static func downsample(data: Data, maxPixelSize: Int) -> CGImage? {
        let clamped = max(1, maxPixelSize)
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: clamped
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    func cachedThumbnail(for data: Data, maxPixelSize: Int) -> CGImage? {
        guard !data.isEmpty else { return nil }
        let key = Self.cacheKey(for: data, maxPixelSize: maxPixelSize) as NSString
        return cache.object(forKey: key)?.image
    }

    func thumbnail(for data: Data, maxPixelSize: Int) async -> CGImage? {
        let clamped = max(1, maxPixelSize)
        guard !data.isEmpty else { return nil }
        let work = Task.detached(priority: .userInitiated) { [self] () -> CGImage? in
            guard !Task.isCancelled else { return nil }
            let key = Self.cacheKey(for: data, maxPixelSize: clamped) as NSString
            if let cached = self.cache.object(forKey: key)?.image {
                return cached
            }
            guard let decoded = Self.downsample(data: data, maxPixelSize: clamped),
                  !Task.isCancelled else {
                return nil
            }
            let cost = max(1, decoded.bytesPerRow * decoded.height)
            self.cache.setObject(Entry(decoded), forKey: key, cost: cost)
            return decoded
        }
        return await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }
}

struct AttachmentThumbnailView: View {
    let image: ChatImage
    let maxHeight: CGFloat
    var loader: ImageThumbnailLoader = .shared
    @Environment(\.displayScale) private var displayScale
    @State private var thumbnail: CGImage?
    @State private var loadedRequest: ThumbnailRequest?

    private struct ThumbnailRequest: Equatable {
        let image: ChatImage
        let maxPixelSize: Int
    }

    private var maxPixelSize: Int {
        ImageThumbnailLoader.maxPixelSize(forHeight: maxHeight, displayScale: displayScale)
    }

    private var request: ThumbnailRequest {
        ThumbnailRequest(image: image, maxPixelSize: maxPixelSize)
    }

    var body: some View {
        let displayed: CGImage? = loadedRequest == request ? thumbnail : nil
        Group {
            if let displayed {
                Image(decorative: displayed, scale: displayScale)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: maxHeight)
            }
        }
        .task(id: request) {
            let current = request
            let decoded = await loader.thumbnail(for: current.image.data, maxPixelSize: current.maxPixelSize)
            guard !Task.isCancelled else { return }
            thumbnail = decoded
            loadedRequest = current
        }
    }
}
