import Foundation

public struct PDFDirectAIFallbackAttachments: Equatable, Sendable {
    public let images: [ChatImage]
    public let files: [ChatFile]
    public let fallbackImages: [ChatImage]

    public init(images: [ChatImage], files: [ChatFile], fallbackImages: [ChatImage]) {
        self.images = images
        self.files = files
        self.fallbackImages = fallbackImages
    }
}

public enum PDFFallbackPolicy {
    public static func resolveDirectAIFallbackAttachments(
        pdfFile: ChatFile,
        preferRawFile: Bool,
        renderPageImages: () -> [ChatImage]
    ) -> PDFDirectAIFallbackAttachments {
        if preferRawFile {
            return PDFDirectAIFallbackAttachments(images: [], files: [pdfFile], fallbackImages: [])
        }
        let pageImages = renderPageImages()
        if !pageImages.isEmpty {
            return PDFDirectAIFallbackAttachments(images: pageImages, files: [], fallbackImages: [])
        }
        return PDFDirectAIFallbackAttachments(images: [], files: [pdfFile], fallbackImages: [])
    }

    public static func isPDFFile(_ file: ChatFile) -> Bool {
        file.mimeType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "application/pdf"
            || file.data.starts(with: Data("%PDF-".utf8))
            || (file.filename as NSString).pathExtension.lowercased() == "pdf"
    }

    public static func hasPDFFile(in files: [ChatFile]) -> Bool {
        files.contains(where: isPDFFile)
    }

    public static func isFileRejectionFailure(_ message: String) -> Bool {
        message.contains("HTTP 400") || message.contains("HTTP 422")
    }

    public static func shouldAttemptFileRejectionFallback(
        hasDeliveredFiles: Bool,
        hasFallbackImages: Bool,
        hasExtractedAttachmentText: Bool,
        hasPDFFile: Bool,
        failureMessage: String
    ) -> Bool {
        hasDeliveredFiles
            && (hasFallbackImages || hasExtractedAttachmentText || hasPDFFile)
            && isFileRejectionFailure(failureMessage)
    }

    public static func shouldRenderLazyFallbackImages(
        existingFallbackImageCount: Int,
        hasPDFFile: Bool
    ) -> Bool {
        existingFallbackImageCount == 0 && hasPDFFile
    }

    public static func canRetryAfterFallbackResolution(
        resolvedImageCount: Int,
        hasExtractedAttachmentText: Bool
    ) -> Bool {
        resolvedImageCount > 0 || hasExtractedAttachmentText
    }

    public static func fallbackRetryHistory(
        from history: [ChatMessage],
        resolvedFallbackImages: [ChatImage]
    ) -> [ChatMessage] {
        var updated = history
        if var last = updated.last, last.role == "user" {
            last.files = []
            if !resolvedFallbackImages.isEmpty {
                last.images = resolvedFallbackImages
            }
            updated[updated.count - 1] = last
        }
        return updated
    }
}
