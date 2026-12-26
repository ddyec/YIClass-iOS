import Foundation
import Testing
@testable import YIClassCore

@Test func validImageDimensionsAcceptNormalTallScreenshotsAndHighResPhotos() {
    #expect(ImageAttachmentBounds.validateDimensions(width: 1, height: 1) == .valid(width: 1, height: 1))
    #expect(ImageAttachmentBounds.validateDimensions(width: 1290, height: 12_000) == .valid(width: 1290, height: 12_000))
    #expect(ImageAttachmentBounds.validateDimensions(width: 8064, height: 6048) == .valid(width: 8064, height: 6048))
    #expect(ImageAttachmentBounds.validateDimensions(width: 8000, height: 8000) == .valid(width: 8000, height: 8000))
    #expect(ImageAttachmentBounds.validateDimensions(width: 16_384, height: 3906) == .valid(width: 16_384, height: 3906))
}

@Test func oversizedImageDimensionsAreRejected() {
    #expect(ImageAttachmentBounds.validateDimensions(width: 16_385, height: 100) == .exceedsLimit)
    #expect(ImageAttachmentBounds.validateDimensions(width: 100, height: 16_385) == .exceedsLimit)
    #expect(ImageAttachmentBounds.validateDimensions(width: 20_000, height: nil) == .exceedsLimit)
    #expect(ImageAttachmentBounds.validateDimensions(width: nil, height: 20_000) == .exceedsLimit)
    #expect(ImageAttachmentBounds.validateDimensions(width: 10_000, height: 10_000) == .exceedsLimit)
    #expect(ImageAttachmentBounds.validateDimensions(width: 8001, height: 8000) == .exceedsLimit)
    #expect(ImageAttachmentBounds.validateDimensions(width: Int.max, height: Int.max) == .exceedsLimit)
}

@Test func missingOrZeroImageDimensionsReportMissingOrZero() {
    #expect(ImageAttachmentBounds.validateDimensions(width: nil, height: nil) == .missingOrZero)
    #expect(ImageAttachmentBounds.validateDimensions(width: 400, height: nil) == .missingOrZero)
    #expect(ImageAttachmentBounds.validateDimensions(width: nil, height: 300) == .missingOrZero)
    #expect(ImageAttachmentBounds.validateDimensions(width: 0, height: 300) == .missingOrZero)
    #expect(ImageAttachmentBounds.validateDimensions(width: 400, height: 0) == .missingOrZero)
    #expect(ImageAttachmentBounds.validateDimensions(width: -10, height: 300) == .missingOrZero)
}

@Test func conversionMaxPixelSizePreservesValidatedDimensionsAndFallsBackWhenMissing() {
    #expect(ImageAttachmentBounds.conversionMaxPixelSize(for: .valid(width: 4032, height: 3024)) == 4032)
    #expect(ImageAttachmentBounds.conversionMaxPixelSize(for: .valid(width: 8064, height: 6048)) == 8064)
    #expect(ImageAttachmentBounds.conversionMaxPixelSize(for: .valid(width: 1290, height: 6000)) == 6000)
    #expect(ImageAttachmentBounds.conversionMaxPixelSize(for: .valid(width: 1290, height: 12_000)) == 12_000)
    #expect(ImageAttachmentBounds.conversionMaxPixelSize(for: .missingOrZero) == ImageAttachmentBounds.fallbackMaxPixelSize)
    #expect(ImageAttachmentBounds.conversionMaxPixelSize(for: .exceedsLimit) == nil)
}

@Test func ocrMaxPixelSizeBoundsValidAndFallbackDimensionsAndRejectsOversized() {
    #expect(ImageAttachmentBounds.ocrMaxPixelSize(for: .valid(width: 800, height: 600)) == 800)
    #expect(ImageAttachmentBounds.ocrMaxPixelSize(for: .valid(width: 3000, height: 2000)) == 3_000)
    #expect(ImageAttachmentBounds.ocrMaxPixelSize(for: .valid(width: 4032, height: 3024)) == ImageAttachmentBounds.maxOCRPixelSize)
    #expect(ImageAttachmentBounds.ocrMaxPixelSize(for: .valid(width: 1290, height: 12_000)) == ImageAttachmentBounds.maxOCRPixelSize)
    #expect(ImageAttachmentBounds.ocrMaxPixelSize(for: .missingOrZero) == ImageAttachmentBounds.maxOCRPixelSize)
    #expect(ImageAttachmentBounds.ocrMaxPixelSize(for: .exceedsLimit) == nil)
}
