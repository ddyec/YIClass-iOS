import Foundation

/// Thread-safe cache for App Group containers that acquires `NSLock` only for
/// in-memory reads and writes, running `loader()` completely outside the lock
/// so disk reads and `containermanagerd` XPC lookups never block other threads.
public final class SharedContainerCache: @unchecked Sendable {
    public typealias Entry = (identifier: String, url: URL)

    private let lock = NSLock()
    private var cached: [Entry]?
    private let loader: @Sendable () -> [Entry]

    public init(loader: @escaping @Sendable () -> [Entry]) {
        self.loader = loader
    }

    public func containers() -> [Entry] {
        lock.lock()
        if let cached {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let resolved = loader()

        lock.lock()
        if let cached {
            lock.unlock()
            return cached
        }
        cached = resolved
        lock.unlock()
        return resolved
    }

    internal var isLockAvailable: Bool {
        if lock.try() {
            lock.unlock()
            return true
        }
        return false
    }
}

/// Dedicated background actor that serializes Live Activity bridge JSON
/// encoding and App Group file writes off `@MainActor`.
public actor WideLessonBridgeWriter<Record: Sendable> {
    private let writeHandler: @Sendable ([Record]) throws -> Void

    public init(writeHandler: @escaping @Sendable ([Record]) throws -> Void) {
        self.writeHandler = writeHandler
    }

    public func write(_ records: [Record]) throws {
        try writeHandler(records)
    }
}

public struct WideLessonBridgeSyncResult: Equatable, Sendable {
    public let changed: Bool
    public let errorMessage: String?

    public init(changed: Bool, errorMessage: String?) {
        self.changed = changed
        self.errorMessage = errorMessage
    }
}

/// MainActor-isolated coordinator that tracks `lastWrittenRecords` and
/// offloads actual encoding and file I/O to `WideLessonBridgeWriter`.
@MainActor
public final class WideLessonBridgeSync<Record: Equatable & Sendable> {
    public private(set) var lastWrittenRecords: [Record]?
    private let writer: WideLessonBridgeWriter<Record>

    public init(writer: WideLessonBridgeWriter<Record>) {
        self.writer = writer
    }

    public func sync(_ records: [Record]) async -> WideLessonBridgeSyncResult {
        guard lastWrittenRecords != records else {
            return WideLessonBridgeSyncResult(changed: false, errorMessage: nil)
        }
        do {
            try await writer.write(records)
            lastWrittenRecords = records
            return WideLessonBridgeSyncResult(changed: true, errorMessage: nil)
        } catch {
            lastWrittenRecords = nil
            return WideLessonBridgeSyncResult(changed: true, errorMessage: error.localizedDescription)
        }
    }
}
