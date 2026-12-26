import Foundation

public enum PDFPageContent: Sendable, Equatable {
    case skip
    case text(String)
    case needsOCR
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
