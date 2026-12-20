import Foundation
import ImageIO
import UniformTypeIdentifiers
import YIClassCore

enum ImageAttachment {
    static let maxInputBytes = 20_000_000
    static let maxPixelDimension = 2048
    static let compactPassThroughBytes = 1_500_000
    static let jpegCompressionQuality = 0.8

    static func read(_ data: Data) async throws -> ChatImage {
        try await Task.detached(priority: .userInitiated) {
            guard data.count <= maxInputBytes, let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let identifier = CGImageSourceGetType(source) else { throw AppFailure("无法读取图片，请选择 20 MB 以下的图片。") }
            let type = UTType(identifier as String)
            let formats: [(UTType, String)] = [(.jpeg, "image/jpeg"), (.png, "image/png"), (.gif, "image/gif"), (.webP, "image/webp")]
            let supportedMime = formats.first(where: { type?.conforms(to: $0.0) == true })?.1
            let sourceProperties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let width = (sourceProperties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
            let height = (sourceProperties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
            let maxSide = max(width, height)
            let fitsDimensions = maxSide > 0 && maxSide <= maxPixelDimension
            if let mime = supportedMime, fitsDimensions, data.count <= compactPassThroughBytes {
                return ChatImage(data: data, mimeType: mime)
            }
            // Downscale oversized images and transcode unsupported formats such as HEIC to stripped JPEG.
            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelDimension
            ]
            let output = NSMutableData()
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary),
                  let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw AppFailure("图片格式无法转换，请使用 JPEG 或 PNG。")
            }
            let destinationProperties: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: jpegCompressionQuality
            ]
            CGImageDestinationAddImage(destination, image, destinationProperties as CFDictionary)
            guard CGImageDestinationFinalize(destination), output.length <= maxInputBytes else { throw AppFailure("转换后的图片超过 20 MB，请使用 JPEG 或 PNG。") }
            if let mime = supportedMime, fitsDimensions, output.length >= data.count {
                return ChatImage(data: data, mimeType: mime)
            }
            return ChatImage(data: output as Data, mimeType: "image/jpeg")
        }.value
    }
    static func plainText(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?m)^\[x=[^\]]+\]\s*"#, with: "", options: .regularExpression)
    }
}
