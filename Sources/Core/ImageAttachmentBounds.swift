import Foundation

public enum ImageAttachmentBounds {
    public static let maxByteCount = 20_000_000
    public static let maxPixelDimension = 16_384
    public static let maxTotalPixels = 64_000_000
    public static let fallbackMaxPixelSize = 3_000
    public static let maxOCRPixelSize = 3_000

    public enum DimensionValidation: Equatable, Sendable {
        case valid(width: Int, height: Int)
        case missingOrZero
        case exceedsLimit
    }

    public static func validateDimensions(width: Int?, height: Int?) -> DimensionValidation {
        if let width, width > maxPixelDimension { return .exceedsLimit }
        if let height, height > maxPixelDimension { return .exceedsLimit }
        guard let width, let height, width > 0, height > 0 else {
            return .missingOrZero
        }
        let (totalPixels, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, totalPixels <= maxTotalPixels else {
            return .exceedsLimit
        }
        return .valid(width: width, height: height)
    }

    public static func conversionMaxPixelSize(for validation: DimensionValidation) -> Int? {
        switch validation {
        case let .valid(width, height):
            return max(width, height)
        case .missingOrZero:
            return fallbackMaxPixelSize
        case .exceedsLimit:
            return nil
        }
    }

    public static func ocrMaxPixelSize(for validation: DimensionValidation) -> Int? {
        guard let conversionSize = conversionMaxPixelSize(for: validation) else {
            return nil
        }
        return min(conversionSize, maxOCRPixelSize)
    }
}
