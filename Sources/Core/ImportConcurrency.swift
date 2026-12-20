import Foundation

public enum PDFPageContent: Sendable, Equatable {
    case skip
    case text(String)
    case needsOCR
}

public enum ImportConcurrency {
    public static func extractPDFPages<Image: Sendable>(
        pageCount: Int,
        maxConcurrentOCR: Int = 3,
        inspectPage: (Int) -> PDFPageContent,
        renderPage: (Int) throws -> Image,
        recognize: @escaping @Sendable (Image) async throws -> String
    ) async throws -> String {
        guard pageCount > 0 else { return "" }
        let concurrencyLimit = max(1, maxConcurrentOCR)
        var pages = Array<String?>(repeating: nil, count: pageCount)
        var inFlight = 0

        try await withThrowingTaskGroup(of: (Int, String).self) { group in
            for index in 0..<pageCount {
                try Task.checkCancellation()
                switch inspectPage(index) {
                case .skip:
                    continue
                case .text(let content):
                    pages[index] = "第 \(index + 1) 页：\n" + content
                    continue
                case .needsOCR:
                    break
                }
                if inFlight >= concurrencyLimit {
                    if let (doneIndex, recognized) = try await group.next() {
                        pages[doneIndex] = "第 \(doneIndex + 1) 页：\n" + recognized
                        inFlight -= 1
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
                pages[doneIndex] = "第 \(doneIndex + 1) 页：\n" + recognized
            }
        }
        return pages.compactMap { $0 }.joined(separator: "\n")
    }
}
