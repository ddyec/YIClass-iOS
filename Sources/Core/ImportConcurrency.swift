import Dispatch
import Foundation
import Synchronization

public enum PDFPageContent: Sendable, Equatable {
    case skip
    case text(String)
    case needsOCR
}

public final class BlockingIOCancellation: Sendable {
    private struct State: Sendable {
        var isCancelled = false
        var cancelHandler: (@Sendable () -> Void)?
    }

    private let state = Mutex(State())

    public init() {}

    public var isCancelled: Bool {
        state.withLock { $0.isCancelled }
    }

    public func checkCancellation() throws {
        if isCancelled {
            throw CancellationError()
        }
    }

    public func registerCancelHandler(_ handler: @escaping @Sendable () -> Void) throws {
        let alreadyCancelled = state.withLock { state -> Bool in
            if state.isCancelled {
                return true
            }
            state.cancelHandler = handler
            return false
        }
        if alreadyCancelled {
            throw CancellationError()
        }
    }

    public func clearCancelHandler() {
        state.withLock { state in
            state.cancelHandler = nil
        }
    }

    public func cancel() {
        let handler: (@Sendable () -> Void)? = state.withLock { state in
            state.isCancelled = true
            let current = state.cancelHandler
            state.cancelHandler = nil
            return current
        }
        handler?()
    }
}

private final class SingleResumeContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?

    init(_ continuation: CheckedContinuation<T, any Error>) {
        self.continuation = continuation
    }

    func resume(with result: Result<T, any Error>) {
        let pending: CheckedContinuation<T, any Error>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        pending?.resume(with: result)
    }
}

public enum PDFExtractionError: Error, Sendable, Equatable {
    case characterLimitExceeded
}

private struct PageAccumulator: Sendable {
    private var pages: [String?]
    private let maxCharacters: Int?
    private var accumulatedCharacters = 0
    private var storedPageCount = 0

    init(pageCount: Int, maxCharacters: Int?) {
        self.pages = Array(repeating: nil, count: pageCount)
        self.maxCharacters = maxCharacters
    }

    mutating func record(_ content: String, at index: Int) -> Bool {
        let header = "第 \(index + 1) 页：\n"
        let separatorCount = storedPageCount > 0 ? 1 : 0
        if let maxCharacters {
            let remaining = maxCharacters - accumulatedCharacters - separatorCount
            guard remaining >= header.count, content.count <= remaining - header.count else {
                return false
            }
        }
        let formatted = header + content
        accumulatedCharacters += separatorCount + formatted.count
        storedPageCount += 1
        pages[index] = formatted
        return true
    }

    func joined() -> String {
        pages.compactMap { $0 }.joined(separator: "\n")
    }
}

public enum ImportConcurrency {
    public static let blockingIOQueue = DispatchQueue(
        label: "com.ddyec.YIClass.import-io",
        qos: .userInitiated,
        attributes: .concurrent
    )

    public static func runBlockingIO<T: Sendable>(
        on queue: DispatchQueue = blockingIOQueue,
        operation: @escaping @Sendable (BlockingIOCancellation) throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let cancellation = BlockingIOCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let singleContinuation = SingleResumeContinuation(continuation)
                if cancellation.isCancelled {
                    singleContinuation.resume(with: .failure(CancellationError()))
                    return
                }
                queue.async {
                    if cancellation.isCancelled {
                        singleContinuation.resume(with: .failure(CancellationError()))
                        return
                    }
                    do {
                        let value = try operation(cancellation)
                        singleContinuation.resume(with: .success(value))
                    } catch {
                        if cancellation.isCancelled {
                            singleContinuation.resume(with: .failure(CancellationError()))
                        } else {
                            singleContinuation.resume(with: .failure(error))
                        }
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    public static func readChunks(
        maximumBytes: Int,
        chunkSize: Int = 65_536,
        isCancelled: () -> Bool,
        readChunk: (Int) throws -> Data?
    ) throws -> Data {
        var bytes = Data()
        let effectiveChunkSize = max(1, chunkSize)
        while true {
            if isCancelled() {
                throw CancellationError()
            }
            let remainingAllowance = maximumBytes + 1 - bytes.count
            guard remainingAllowance > 0 else {
                throw AppFailure("文件不能超过 \(maximumBytes / 1_000_000) MB。")
            }
            guard let chunk = try readChunk(min(effectiveChunkSize, remainingAllowance)), !chunk.isEmpty else {
                break
            }
            if isCancelled() {
                throw CancellationError()
            }
            bytes.append(chunk)
            guard bytes.count <= maximumBytes else {
                throw AppFailure("文件不能超过 \(maximumBytes / 1_000_000) MB。")
            }
        }
        if isCancelled() {
            throw CancellationError()
        }
        guard !bytes.isEmpty else {
            throw AppFailure("所选文件为空，请重新选择。")
        }
        return bytes
    }

    public static func extractPDFPages<Image: Sendable>(
        pageCount: Int,
        maxConcurrentOCR: Int = 3,
        maxCharacters: Int? = nil,
        inspectPage: (Int) -> PDFPageContent,
        renderPage: (Int) throws -> Image,
        recognize: @escaping @Sendable (Image) async throws -> String
    ) async throws -> String {
        guard pageCount > 0 else { return "" }
        let concurrencyLimit = max(1, maxConcurrentOCR)
        var accumulator = PageAccumulator(pageCount: pageCount, maxCharacters: maxCharacters)
        var inFlight = 0

        try await withThrowingTaskGroup(of: (Int, String).self) { group in
            for index in 0..<pageCount {
                try Task.checkCancellation()
                switch inspectPage(index) {
                case .skip:
                    continue
                case .text(let content):
                    guard accumulator.record(content, at: index) else {
                        group.cancelAll()
                        throw PDFExtractionError.characterLimitExceeded
                    }
                    continue
                case .needsOCR:
                    break
                }
                if inFlight >= concurrencyLimit {
                    if let (doneIndex, recognized) = try await group.next() {
                        inFlight -= 1
                        guard accumulator.record(recognized, at: doneIndex) else {
                            group.cancelAll()
                            throw PDFExtractionError.characterLimitExceeded
                        }
                    }
                }
                try Task.checkCancellation()
                let image = try renderPage(index)
                inFlight += 1
                group.addTask {
                    try Task.checkCancellation()
                    let recognized = try await recognize(image)
                    return (index, recognized)
                }
            }
            for try await (doneIndex, recognized) in group {
                guard accumulator.record(recognized, at: doneIndex) else {
                    group.cancelAll()
                    throw PDFExtractionError.characterLimitExceeded
                }
            }
        }
        return accumulator.joined()
    }
}
