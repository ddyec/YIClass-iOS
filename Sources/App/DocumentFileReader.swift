import Foundation
import UniformTypeIdentifiers
import YIClassCore

struct ImportedDocument: Sendable {
    let data: Data
    let type: UTType?
}

private final class CoordinatorCancelBox: @unchecked Sendable {
    private let coordinator: NSFileCoordinator

    init(_ coordinator: NSFileCoordinator) {
        self.coordinator = coordinator
    }

    func cancel() {
        coordinator.cancel()
    }
}

enum DocumentFileReader {
    // File providers may need to materialize a document. Never block the picker/UI thread
    // or Swift's cooperative thread pool.
    static func read(_ url: URL, maximumBytes: Int) async throws -> ImportedDocument {
        try await ImportConcurrency.runBlockingIO { cancellation in
            try cancellation.checkCancellation()
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            try cancellation.checkCancellation()

            let coordinator = NSFileCoordinator()
            let cancelBox = CoordinatorCancelBox(coordinator)
            try cancellation.registerCancelHandler {
                cancelBox.cancel()
            }
            defer { cancellation.clearCancelHandler() }

            var coordinationError: NSError?
            var result: Result<ImportedDocument, any Error>?
            coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { readableURL in
                result = Result {
                    try cancellation.checkCancellation()
                    let values = try readableURL.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey])
                    if let size = values.fileSize, size > maximumBytes {
                        throw AppFailure("文件不能超过 \(maximumBytes / 1_000_000) MB。")
                    }
                    let handle = try FileHandle(forReadingFrom: readableURL)
                    defer { try? handle.close() }
                    let bytes = try ImportConcurrency.readChunks(
                        maximumBytes: maximumBytes,
                        isCancelled: { cancellation.isCancelled },
                        readChunk: { count in try handle.read(upToCount: count) }
                    )
                    try cancellation.checkCancellation()
                    let type: UTType?
                    if bytes.starts(with: Data("%PDF-".utf8)) {
                        type = .pdf
                    } else {
                        type = values.contentType ?? UTType(filenameExtension: readableURL.pathExtension)
                    }
                    return ImportedDocument(data: bytes, type: type)
                }
            }
            if let coordinationError {
                if cancellation.isCancelled
                    || (coordinationError.domain == NSCocoaErrorDomain && coordinationError.code == NSUserCancelledError) {
                    throw CancellationError()
                }
                throw AppFailure("无法读取所选文件：\(coordinationError.localizedDescription)")
            }
            if cancellation.isCancelled {
                throw CancellationError()
            }
            guard let result else {
                throw AppFailure("文件尚不可用，请下载到本机后重试。")
            }
            return try result.get()
        }
    }
}
