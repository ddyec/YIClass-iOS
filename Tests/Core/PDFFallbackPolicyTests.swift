import Foundation
import Testing
@testable import YIClassCore

@Test func pdfFallbackSkipsEagerRenderingWhenPreferRawFileIsTrue() {
    let pdfFile = ChatFile(filename: "timetable.pdf", mimeType: "application/pdf", data: Data("%PDF-1.4\n".utf8))
    var renderCalls = 0

    let attachments = PDFFallbackPolicy.resolveDirectAIFallbackAttachments(
        pdfFile: pdfFile,
        preferRawFile: true,
        renderPageImages: {
            renderCalls += 1
            return [ChatImage(data: Data([0xFF, 0xD8, 0xFF]), mimeType: "image/jpeg")]
        }
    )

    #expect(renderCalls == 0)
    #expect(attachments.files == [pdfFile])
    #expect(attachments.images.isEmpty)
    #expect(attachments.fallbackImages.isEmpty)
}

@Test func pdfFallbackEagerlyRendersWhenPreferRawFileIsFalse() {
    let pdfFile = ChatFile(filename: "timetable.pdf", mimeType: "application/pdf", data: Data("%PDF-1.4\n".utf8))
    let rendered = [
        ChatImage(data: Data([0xFF, 0xD8, 0x01]), mimeType: "image/jpeg"),
        ChatImage(data: Data([0xFF, 0xD8, 0x02]), mimeType: "image/jpeg")
    ]
    var renderCalls = 0

    let attachments = PDFFallbackPolicy.resolveDirectAIFallbackAttachments(
        pdfFile: pdfFile,
        preferRawFile: false,
        renderPageImages: {
            renderCalls += 1
            return rendered
        }
    )

    #expect(renderCalls == 1)
    #expect(attachments.images == rendered)
    #expect(attachments.files.isEmpty)
    #expect(attachments.fallbackImages.isEmpty)
}

@Test func pdfFallbackFallsBackToRawPDFWhenPreferRawFileIsFalseAndRenderIsEmpty() {
    let pdfFile = ChatFile(filename: "broken.pdf", mimeType: "application/pdf", data: Data("not-a-pdf".utf8))
    var renderCalls = 0

    let attachments = PDFFallbackPolicy.resolveDirectAIFallbackAttachments(
        pdfFile: pdfFile,
        preferRawFile: false,
        renderPageImages: {
            renderCalls += 1
            return []
        }
    )

    #expect(renderCalls == 1)
    #expect(attachments.images.isEmpty)
    #expect(attachments.files == [pdfFile])
    #expect(attachments.fallbackImages.isEmpty)
}

@Test func pdfFileDetectionMatchesMimeHeaderAndExtension() {
    let byMime = ChatFile(filename: "doc.bin", mimeType: "application/pdf", data: Data([0x00]))
    let byHeader = ChatFile(filename: "doc.bin", mimeType: "application/octet-stream", data: Data("%PDF-1.7".utf8))
    let byExtension = ChatFile(filename: "Schedule.PDF", mimeType: "application/octet-stream", data: Data([0x00]))
    let spreadsheet = ChatFile(filename: "schedule.xlsx", mimeType: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", data: Data("PK".utf8))

    #expect(PDFFallbackPolicy.isPDFFile(byMime) == true)
    #expect(PDFFallbackPolicy.isPDFFile(byHeader) == true)
    #expect(PDFFallbackPolicy.isPDFFile(byExtension) == true)
    #expect(PDFFallbackPolicy.isPDFFile(spreadsheet) == false)

    #expect(PDFFallbackPolicy.hasPDFFile(in: [spreadsheet]) == false)
    #expect(PDFFallbackPolicy.hasPDFFile(in: [spreadsheet, byHeader]) == true)
}

@Test func fileRejectionFallbackPredicateHandlesHTTP400And422AndImageOnlyPDF() {
    // Image-only PDF without extracted text or pre-rendered fallback images still qualifies on HTTP 400 / 422.
    #expect(PDFFallbackPolicy.shouldAttemptFileRejectionFallback(
        hasDeliveredFiles: true,
        hasFallbackImages: false,
        hasExtractedAttachmentText: false,
        hasPDFFile: true,
        failureMessage: "接口返回 HTTP 400：file part unsupported"
    ) == true)
    #expect(PDFFallbackPolicy.shouldAttemptFileRejectionFallback(
        hasDeliveredFiles: true,
        hasFallbackImages: false,
        hasExtractedAttachmentText: false,
        hasPDFFile: true,
        failureMessage: "接口返回 HTTP 422：unprocessable file"
    ) == true)

    // Non-400/422 errors do not trigger fallback.
    #expect(PDFFallbackPolicy.shouldAttemptFileRejectionFallback(
        hasDeliveredFiles: true,
        hasFallbackImages: false,
        hasExtractedAttachmentText: true,
        hasPDFFile: true,
        failureMessage: "接口返回 HTTP 500：internal server error"
    ) == false)

    // Non-PDF without fallback images and without extracted text does not trigger fallback.
    #expect(PDFFallbackPolicy.shouldAttemptFileRejectionFallback(
        hasDeliveredFiles: true,
        hasFallbackImages: false,
        hasExtractedAttachmentText: false,
        hasPDFFile: false,
        failureMessage: "接口返回 HTTP 400"
    ) == false)

    // Non-PDF with extracted text still retries on HTTP 400.
    #expect(PDFFallbackPolicy.shouldAttemptFileRejectionFallback(
        hasDeliveredFiles: true,
        hasFallbackImages: false,
        hasExtractedAttachmentText: true,
        hasPDFFile: false,
        failureMessage: "接口返回 HTTP 400"
    ) == true)

    // No delivered files never retries.
    #expect(PDFFallbackPolicy.shouldAttemptFileRejectionFallback(
        hasDeliveredFiles: false,
        hasFallbackImages: true,
        hasExtractedAttachmentText: true,
        hasPDFFile: true,
        failureMessage: "接口返回 HTTP 400"
    ) == false)
}

@Test func lazyFallbackResolutionAndHistoryUpdate() {
    #expect(PDFFallbackPolicy.shouldRenderLazyFallbackImages(existingFallbackImageCount: 0, hasPDFFile: true) == true)
    #expect(PDFFallbackPolicy.shouldRenderLazyFallbackImages(existingFallbackImageCount: 2, hasPDFFile: true) == false)
    #expect(PDFFallbackPolicy.shouldRenderLazyFallbackImages(existingFallbackImageCount: 0, hasPDFFile: false) == false)

    // Unreadable PDF with no extracted text must not retry with empty attachments.
    #expect(PDFFallbackPolicy.canRetryAfterFallbackResolution(resolvedImageCount: 0, hasExtractedAttachmentText: false) == false)
    // Unreadable PDF with extracted text may still retry with text.
    #expect(PDFFallbackPolicy.canRetryAfterFallbackResolution(resolvedImageCount: 0, hasExtractedAttachmentText: true) == true)
    // Rendered images allow retry even without extracted text.
    #expect(PDFFallbackPolicy.canRetryAfterFallbackResolution(resolvedImageCount: 3, hasExtractedAttachmentText: false) == true)

    let pdfFile = ChatFile(filename: "timetable.pdf", mimeType: "application/pdf", data: Data("%PDF-1.4\n".utf8))
    let lazyImage = ChatImage(data: Data([0xFF, 0xD8, 0xFF, 0xE0]), mimeType: "image/jpeg")
    let prompt = AssistantSafetyPolicy.directFileRecognitionPrompt(
        filename: "timetable.pdf",
        extractedText: "",
        modifyingCurrent: false,
        hasImages: false,
        hasFiles: true
    )
    #expect(!prompt.contains(AssistantSafetyPolicy.untrustedAttachmentStart))

    let history = [
        ChatMessage(role: "user", content: prompt, images: [], files: [pdfFile])
    ]
    let retryHistory = PDFFallbackPolicy.fallbackRetryHistory(from: history, resolvedFallbackImages: [lazyImage])
    #expect(retryHistory.count == 1)
    #expect(retryHistory[0].files.isEmpty)
    #expect(retryHistory[0].images == [lazyImage])
}
