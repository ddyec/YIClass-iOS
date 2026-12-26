import Dispatch
import Foundation
import Synchronization
import Testing
@testable import YIClassCore

private actor ResponsiveProbeActor {
    private var counter = 0

    func ping() -> Int {
        counter += 1
        return counter
    }
}

private final class LockedBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.withLock { body(&value) }
    }
}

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

@Test func blockedFileCoordinationCancelsHookAndDoesNotStarveCooperativePool() async throws {
    let workerCount = max(2, ProcessInfo.processInfo.activeProcessorCount)
    let started = DispatchSemaphore(value: 0)
    let cancelHookCount = LockedBox(0)
    let releaseSemaphores = (0..<workerCount).map { _ in DispatchSemaphore(value: 0) }
    let probe = ResponsiveProbeActor()

    let readTasks = (0..<workerCount).map { index in
        let gate = releaseSemaphores[index]
        return Task {
            try await ImportConcurrency.runBlockingIO { cancellation -> Data in
                try cancellation.registerCancelHandler {
                    cancelHookCount.withLock { $0 += 1 }
                    gate.signal()
                }
                defer { cancellation.clearCancelHandler() }
                started.signal()
                _ = gate.wait(timeout: .now() + .seconds(5))
                if cancellation.isCancelled {
                    throw CancellationError()
                }
                return Data("done".utf8)
            }
        }
    }

    // Wait until all N blocking reads are actively stalled on the dedicated queue.
    for _ in 0..<workerCount {
        #expect(started.wait(timeout: .now() + .seconds(2)) == .success)
    }

    // Verify Swift's cooperative pool remains responsive while all N reads are stalled.
    let actorStart = ContinuousClock.now
    let pingResult = await probe.ping()
    let actorElapsed = ContinuousClock.now - actorStart
    #expect(pingResult == 1)
    #expect(actorElapsed < .milliseconds(250))

    // Cancel all stalled reads and verify cancel hooks fire and tasks exit quickly.
    let cancelStart = ContinuousClock.now
    for task in readTasks {
        task.cancel()
    }
    for task in readTasks {
        do {
            _ = try await task.value
            Issue.record("Expected CancellationError for cancelled blocking read")
        } catch is CancellationError {
            // Expected
        } catch {
            Issue.record("Expected CancellationError, got \(error)")
        }
    }
    let cancelElapsed = ContinuousClock.now - cancelStart
    #expect(cancelHookCount.withLock { $0 } == workerCount)
    #expect(cancelElapsed < .milliseconds(250))
}

@Test func chunkedReadCancellationAbortsEarlyAndRunsCleanupHooks() async {
    let firstChunkRead = DispatchSemaphore(value: 0)
    let allowNextChunk = DispatchSemaphore(value: 0)
    let state = LockedBox((chunksRead: 0, handleClosed: false, securityScopeStopped: false))

    let task = Task {
        try await ImportConcurrency.runBlockingIO { cancellation -> Data in
            try cancellation.checkCancellation()
            let acquiredSecurityScope = true
            defer {
                if acquiredSecurityScope {
                    state.withLock { $0.securityScopeStopped = true }
                }
            }
            defer {
                state.withLock { $0.handleClosed = true }
            }
            let totalChunks = 64
            let chunkPayload = Data(repeating: 0x41, count: 65_536)
            return try ImportConcurrency.readChunks(
                maximumBytes: 10_000_000,
                chunkSize: 65_536,
                isCancelled: { cancellation.isCancelled },
                readChunk: { _ in
                    let current = state.withLock { s -> Int in
                        s.chunksRead += 1
                        return s.chunksRead
                    }
                    if current == 1 {
                        firstChunkRead.signal()
                        _ = allowNextChunk.wait(timeout: .now() + .seconds(2))
                    }
                    return current <= totalChunks ? chunkPayload : nil
                }
            )
        }
    }

    #expect(firstChunkRead.wait(timeout: .now() + .seconds(2)) == .success)
    let cancelStart = ContinuousClock.now
    task.cancel()
    allowNextChunk.signal()

    do {
        _ = try await task.value
        Issue.record("Expected CancellationError")
    } catch is CancellationError {
        let elapsed = ContinuousClock.now - cancelStart
        #expect(elapsed < .milliseconds(200))
    } catch {
        Issue.record("Expected CancellationError, got \(error)")
    }

    let finalState = state.withLock { $0 }
    #expect(finalState.chunksRead < 64)
    #expect(finalState.handleClosed)
    #expect(finalState.securityScopeStopped)
}

@Test func preCancelledBlockingIOSkipsSecurityScopedAccess() async {
    let enteredOperation = LockedBox(false)
    let task = Task {
        try? await Task.sleep(for: .milliseconds(20))
        return try await ImportConcurrency.runBlockingIO { _ -> Int in
            enteredOperation.withLock { $0 = true }
            return 42
        }
    }
    task.cancel()

    do {
        _ = try await task.value
        Issue.record("Expected CancellationError")
    } catch is CancellationError {
        #expect(!enteredOperation.withLock { $0 })
    } catch {
        Issue.record("Expected CancellationError, got \(error)")
    }
}

@Test func chunkedReadEnforcesSizeLimitAndEmptyFileErrors() throws {
    // Empty file
    do {
        _ = try ImportConcurrency.readChunks(
            maximumBytes: 1_000_000,
            isCancelled: { false },
            readChunk: { _ in nil }
        )
        Issue.record("Expected AppFailure for empty file")
    } catch let failure as AppFailure {
        #expect(failure.message == "所选文件为空，请重新选择。")
    }

    // Oversize file
    let delivered = LockedBox(0)
    do {
        _ = try ImportConcurrency.readChunks(
            maximumBytes: 1_000_000,
            chunkSize: 600_000,
            isCancelled: { false },
            readChunk: { maxCount in
                let count = delivered.withLock { c -> Int in
                    c += 1
                    return c
                }
                return count <= 3 ? Data(repeating: 0x55, count: maxCount) : nil
            }
        )
        Issue.record("Expected AppFailure for oversized file")
    } catch let failure as AppFailure {
        #expect(failure.message == "文件不能超过 1 MB。")
    }
}

@Test func detachedImagePipelineCancellationSkipsReEncoding() async {
    // 1. Pre-cancelled task skips both decode and encode.
    let preStages = LockedBox((decoded: false, encoded: false))
    let preTask = Task {
        try? await Task.sleep(for: .milliseconds(20))
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            preStages.withLock { $0.decoded = true }
            try Task.checkCancellation()
            preStages.withLock { $0.encoded = true }
            return Data([0xFF, 0xD8])
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }
    preTask.cancel()
    do {
        _ = try await preTask.value
        Issue.record("Expected CancellationError for pre-cancelled image pipeline")
    } catch is CancellationError {
        let stages = preStages.withLock { $0 }
        #expect(!stages.decoded)
        #expect(!stages.encoded)
    } catch {
        Issue.record("Expected CancellationError, got \(error)")
    }

    // 2. Mid-flight cancellation during decode skips re-encoding.
    let decodeStarted = DispatchSemaphore(value: 0)
    let decodeGate = DispatchSemaphore(value: 0)
    let midStages = LockedBox((decoded: false, encoded: false))
    let midTask = Task {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            midStages.withLock { $0.decoded = true }
            decodeStarted.signal()
            _ = decodeGate.wait(timeout: .now() + .seconds(2))
            try Task.checkCancellation()
            midStages.withLock { $0.encoded = true }
            return Data([0xFF, 0xD8])
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    #expect(decodeStarted.wait(timeout: .now() + .seconds(2)) == .success)
    midTask.cancel()
    decodeGate.signal()

    do {
        _ = try await midTask.value
        Issue.record("Expected CancellationError for mid-flight cancelled image pipeline")
    } catch is CancellationError {
        let stages = midStages.withLock { $0 }
        #expect(stages.decoded)
        #expect(!stages.encoded)
    } catch {
        Issue.record("Expected CancellationError, got \(error)")
    }
}
