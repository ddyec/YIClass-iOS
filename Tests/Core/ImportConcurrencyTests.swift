import Foundation
import Testing
@testable import YIClassCore

private final class ConcurrencyTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var active = 0
    private var maxActive = 0
    private var rendered = 0
    private var completed = 0
    private var maxRenderedInFlight = 0
    private var renderedIndices: [Int] = []

    func recordRender(index: Int) {
        lock.lock()
        rendered += 1
        renderedIndices.append(index)
        let inFlight = rendered - completed
        if inFlight > maxRenderedInFlight { maxRenderedInFlight = inFlight }
        lock.unlock()
    }

    func enterOCR() {
        lock.lock()
        active += 1
        if active > maxActive { maxActive = active }
        lock.unlock()
    }

    func exitOCR() {
        lock.lock()
        active -= 1
        completed += 1
        lock.unlock()
    }

    func snapshot() -> (maxActive: Int, maxRenderedInFlight: Int, renderedIndices: [Int]) {
        lock.lock()
        defer { lock.unlock() }
        return (maxActive, maxRenderedInFlight, renderedIndices)
    }
}

@Test func mixedEmbeddedAndScannedPDFPreservesPageOrderAndBoundsConcurrency() async throws {
    let tracker = ConcurrencyTracker()
    let kinds: [PDFPageContent] = [
        .needsOCR,              // page 1 (slowest OCR)
        .text("嵌入式文本-2"),   // page 2
        .needsOCR,              // page 3
        .skip,                  // page 4 (nil page)
        .needsOCR,              // page 5
        .needsOCR,              // page 6
        .text("嵌入式文本-7"),   // page 7
        .needsOCR               // page 8 (fastest OCR)
    ]

    let result = try await ImportConcurrency.extractPDFPages(
        pageCount: kinds.count,
        maxConcurrentOCR: 3,
        inspectPage: { kinds[$0] },
        renderPage: { index -> Int in
            tracker.recordRender(index: index)
            return index
        },
        recognize: { pageIndex in
            tracker.enterOCR()
            defer { tracker.exitOCR() }
            // Finish later pages faster to verify output order does not depend on completion order.
            let delayMs = UInt64((kinds.count - pageIndex) * 15)
            try await Task.sleep(for: .milliseconds(delayMs))
            return "OCR-\(pageIndex + 1)"
        }
    )

    let expected = [
        "第 1 页：\nOCR-1",
        "第 2 页：\n嵌入式文本-2",
        "第 3 页：\nOCR-3",
        "第 5 页：\nOCR-5",
        "第 6 页：\nOCR-6",
        "第 7 页：\n嵌入式文本-7",
        "第 8 页：\nOCR-8"
    ].joined(separator: "\n")

    #expect(result == expected)
    let stats = tracker.snapshot()
    #expect(stats.maxActive <= 3)
    #expect(stats.maxRenderedInFlight <= 3)
    #expect(stats.renderedIndices == [0, 2, 4, 5, 7])
}

@Test func pdfPageExtractionPropagatesRenderFailure() async {
    let tracker = ConcurrencyTracker()
    do {
        _ = try await ImportConcurrency.extractPDFPages(
            pageCount: 4,
            maxConcurrentOCR: 2,
            inspectPage: { _ in .needsOCR },
            renderPage: { index -> Int in
                if index == 1 { throw AppFailure("PDF 页面无法读取。") }
                tracker.recordRender(index: index)
                return index
            },
            recognize: { pageIndex in
                tracker.enterOCR()
                defer { tracker.exitOCR() }
                try await Task.sleep(for: .milliseconds(200))
                return "OCR-\(pageIndex + 1)"
            }
        )
        Issue.record("Expected AppFailure to be thrown when page rendering fails")
    } catch let failure as AppFailure {
        #expect(failure.message == "PDF 页面无法读取。")
        let stats = tracker.snapshot()
        #expect(stats.renderedIndices == [0])
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test func pdfPageExtractionPropagatesOCRFailure() async {
    do {
        _ = try await ImportConcurrency.extractPDFPages(
            pageCount: 5,
            maxConcurrentOCR: 2,
            inspectPage: { _ in .needsOCR },
            renderPage: { $0 },
            recognize: { pageIndex in
                if pageIndex == 1 {
                    throw AppFailure("没有识别到文字，请选择更清晰的课表截图。")
                }
                try await Task.sleep(for: .milliseconds(200))
                return "OCR-\(pageIndex + 1)"
            }
        )
        Issue.record("Expected AppFailure to be thrown when OCR fails")
    } catch let failure as AppFailure {
        #expect(failure.message == "没有识别到文字，请选择更清晰的课表截图。")
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test func pdfPageExtractionStopsRenderingOnCancellation() async {
    let tracker = ConcurrencyTracker()
    let task = Task {
        try await ImportConcurrency.extractPDFPages(
            pageCount: 10,
            maxConcurrentOCR: 2,
            inspectPage: { _ in .needsOCR },
            renderPage: { index -> Int in
                tracker.recordRender(index: index)
                return index
            },
            recognize: { pageIndex in
                tracker.enterOCR()
                defer { tracker.exitOCR() }
                try await Task.sleep(for: .seconds(5))
                return "OCR-\(pageIndex + 1)"
            }
        )
    }

    try? await Task.sleep(for: .milliseconds(50))
    task.cancel()

    do {
        _ = try await task.value
        Issue.record("Expected CancellationError")
    } catch is CancellationError {
        let stats = tracker.snapshot()
        #expect(stats.renderedIndices.count <= 2)
    } catch {
        Issue.record("Expected CancellationError, got \(error)")
    }
}

private final class LimitTestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var inspected: [Int] = []
    private var rendered: [Int] = []
    private var completedOCR: [Int] = []
    private var cancelledOCR: [Int] = []

    func recordInspect(_ index: Int) {
        lock.lock()
        inspected.append(index)
        lock.unlock()
    }

    func recordRender(_ index: Int) {
        lock.lock()
        rendered.append(index)
        lock.unlock()
    }

    func recordCompletedOCR(_ index: Int) {
        lock.lock()
        completedOCR.append(index)
        lock.unlock()
    }

    func recordCancelledOCR(_ index: Int) {
        lock.lock()
        cancelledOCR.append(index)
        lock.unlock()
    }

    func snapshot() -> (inspected: [Int], rendered: [Int], completedOCR: [Int], cancelledOCR: [Int]) {
        lock.lock()
        defer { lock.unlock() }
        return (inspected, rendered, completedOCR, cancelledOCR)
    }
}

@Test func pdfPageExtractionSucceedsWhenTotalOutputEqualsMaxCharacters() async throws {
    let kinds: [PDFPageContent] = [
        .text("嵌入式-1"),
        .skip,
        .needsOCR,
        .text("嵌入式-4")
    ]
    let expected = [
        "第 1 页：\n嵌入式-1",
        "第 3 页：\nOCR-3",
        "第 4 页：\n嵌入式-4"
    ].joined(separator: "\n")

    let result = try await ImportConcurrency.extractPDFPages(
        pageCount: kinds.count,
        maxConcurrentOCR: 2,
        maxCharacters: expected.count,
        inspectPage: { kinds[$0] },
        renderPage: { $0 },
        recognize: { pageIndex in "OCR-\(pageIndex + 1)" }
    )
    #expect(result == expected)

    do {
        _ = try await ImportConcurrency.extractPDFPages(
            pageCount: kinds.count,
            maxConcurrentOCR: 2,
            maxCharacters: expected.count - 1,
            inspectPage: { kinds[$0] },
            renderPage: { $0 },
            recognize: { pageIndex in "OCR-\(pageIndex + 1)" }
        )
        Issue.record("Expected PDFExtractionError.characterLimitExceeded when output exceeds cap by 1 character")
    } catch PDFExtractionError.characterLimitExceeded {
        // Expected
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test func pdfPageExtractionFailsFastWhenEmbeddedTextExceedsCapAndCancelsInFlightOCR() async {
    let recorder = LimitTestRecorder()
    let kinds: [PDFPageContent] = [
        .needsOCR,
        .text(String(repeating: "A", count: 40)),
        .needsOCR,
        .text("never-reached")
    ]

    do {
        _ = try await ImportConcurrency.extractPDFPages(
            pageCount: kinds.count,
            maxConcurrentOCR: 2,
            maxCharacters: 30,
            inspectPage: { index in
                recorder.recordInspect(index)
                return kinds[index]
            },
            renderPage: { index -> Int in
                recorder.recordRender(index)
                return index
            },
            recognize: { pageIndex in
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch is CancellationError {
                    recorder.recordCancelledOCR(pageIndex)
                    throw CancellationError()
                }
                recorder.recordCompletedOCR(pageIndex)
                return "OCR-\(pageIndex + 1)"
            }
        )
        Issue.record("Expected PDFExtractionError.characterLimitExceeded for oversized embedded text")
    } catch PDFExtractionError.characterLimitExceeded {
        let stats = recorder.snapshot()
        #expect(stats.inspected == [0, 1])
        #expect(stats.rendered == [0])
        #expect(stats.completedOCR.isEmpty)
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test func pdfPageExtractionFailsFastWhenOCRResultExceedsCapAndCancelsInFlightOCR() async {
    let recorder = LimitTestRecorder()

    do {
        _ = try await ImportConcurrency.extractPDFPages(
            pageCount: 5,
            maxConcurrentOCR: 2,
            maxCharacters: 25,
            inspectPage: { index in
                recorder.recordInspect(index)
                return .needsOCR
            },
            renderPage: { index -> Int in
                recorder.recordRender(index)
                return index
            },
            recognize: { pageIndex in
                if pageIndex == 1 {
                    try await Task.sleep(for: .milliseconds(30))
                    recorder.recordCompletedOCR(pageIndex)
                    return String(repeating: "B", count: 30)
                }
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch is CancellationError {
                    recorder.recordCancelledOCR(pageIndex)
                    throw CancellationError()
                }
                recorder.recordCompletedOCR(pageIndex)
                return "OCR-\(pageIndex + 1)"
            }
        )
        Issue.record("Expected PDFExtractionError.characterLimitExceeded for oversized OCR output")
    } catch PDFExtractionError.characterLimitExceeded {
        let stats = recorder.snapshot()
        #expect(stats.rendered == [0, 1])
        #expect(stats.completedOCR == [1])
        #expect(!stats.completedOCR.contains(0))
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}
