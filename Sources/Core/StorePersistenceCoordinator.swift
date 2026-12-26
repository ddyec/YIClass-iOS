import Foundation

/// Serializes AppStore disk persistence and widget synchronization off `@MainActor`,
/// coalescing rapid burst edits while preserving backup safety, ordering, and durability.
public actor StorePersistenceCoordinator {
    public enum DocumentKind: Hashable, Sendable {
        case library
        case agenda
        case history
        case widget
    }

    public enum Event: Sendable, Equatable {
        case libraryFailed(String)
        case agendaFailed(String)
        case historySucceeded
        case historyFailed(String)
        case widgetSucceeded(Date)
        case widgetFailed(String)
    }

    public struct Configuration: Sendable {
        public var libraryURL: URL
        public var libraryBackupURL: URL
        public var agendaURL: URL
        public var agendaBackupURL: URL
        public var historyURL: URL
        public var persistenceCoalesceDelay: Duration
        public var widgetCoalesceDelay: Duration
        public var writeFile: @Sendable (Data, URL) throws -> Void
        public var readFile: @Sendable (URL) throws -> Data
        public var fileExists: @Sendable (URL) -> Bool
        public var copyFile: @Sendable (URL, URL) throws -> Void
        public var createDirectory: @Sendable (URL) throws -> Void
        public var syncWidget: (@Sendable (AppData) throws -> Void)?
        public var onEvent: (@Sendable (Event) async -> Void)?

        public init(
            libraryURL: URL,
            libraryBackupURL: URL? = nil,
            agendaURL: URL? = nil,
            agendaBackupURL: URL? = nil,
            historyURL: URL? = nil,
            persistenceCoalesceDelay: Duration = .milliseconds(100),
            widgetCoalesceDelay: Duration = .milliseconds(200),
            writeFile: @escaping @Sendable (Data, URL) throws -> Void = Configuration.defaultWriteFile,
            readFile: @escaping @Sendable (URL) throws -> Data = { try Data(contentsOf: $0) },
            fileExists: @escaping @Sendable (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) },
            copyFile: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) },
            createDirectory: @escaping @Sendable (URL) throws -> Void = {
                try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: true)
            },
            syncWidget: (@Sendable (AppData) throws -> Void)? = nil,
            onEvent: (@Sendable (Event) async -> Void)? = nil
        ) {
            let resolvedAgendaURL = agendaURL ?? libraryURL.deletingLastPathComponent().appendingPathComponent("day-agenda.json")
            self.libraryURL = libraryURL
            self.libraryBackupURL = libraryBackupURL ?? libraryURL.appendingPathExtension("backup")
            self.agendaURL = resolvedAgendaURL
            self.agendaBackupURL = agendaBackupURL ?? resolvedAgendaURL.appendingPathExtension("backup")
            self.historyURL = historyURL ?? libraryURL.appendingPathExtension("history.json")
            self.persistenceCoalesceDelay = persistenceCoalesceDelay
            self.widgetCoalesceDelay = widgetCoalesceDelay
            self.writeFile = writeFile
            self.readFile = readFile
            self.fileExists = fileExists
            self.copyFile = copyFile
            self.createDirectory = createDirectory
            self.syncWidget = syncWidget
            self.onEvent = onEvent
        }

        public static let defaultWriteOptions: Data.WritingOptions = {
            #if os(iOS) || os(macOS)
            [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            #else
            [.atomic]
            #endif
        }()

        public static func defaultWriteFile(_ data: Data, to url: URL) throws {
            try data.write(to: url, options: defaultWriteOptions)
        }
    }

    private struct PendingHistory: Sendable {
        let generation: UInt64
        let encodeVerified: @Sendable () throws -> Data
        let preserveDamaged: Bool
    }

    private struct PendingWidget: Sendable {
        let generation: UInt64
        let snapshot: AppData
        let immediate: Bool
    }

    private final class Mailbox: @unchecked Sendable {
        private let lock = NSLock()
        private var libraryGeneration: UInt64 = 0
        private var agendaGeneration: UInt64 = 0
        private var historyGeneration: UInt64 = 0
        private var widgetGeneration: UInt64 = 0

        private var pendingLibrary: (generation: UInt64, data: AppData)?
        private var pendingAgenda: (generation: UInt64, document: DayAgendaDocument)?
        private var pendingHistory: PendingHistory?
        private var pendingWidget: PendingWidget?

        private var persistenceWakeScheduled = false
        private var widgetWakeScheduled = false
        private var persistenceSleepTask: Task<Void, Never>?
        private var widgetSleepTask: Task<Void, Never>?
        private var flushRequested = false
        private var eventHandler: (@Sendable (Event) async -> Void)?

        init(eventHandler: (@Sendable (Event) async -> Void)?) {
            self.eventHandler = eventHandler
        }

        func setEventHandler(_ handler: (@Sendable (Event) async -> Void)?) {
            lock.lock()
            eventHandler = handler
            lock.unlock()
        }

        func currentEventHandler() -> (@Sendable (Event) async -> Void)? {
            lock.lock()
            defer { lock.unlock() }
            return eventHandler
        }

        func enqueueLibrary(_ data: AppData) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            libraryGeneration &+= 1
            pendingLibrary = (libraryGeneration, data)
            if persistenceWakeScheduled { return false }
            persistenceWakeScheduled = true
            return true
        }

        func enqueueAgenda(_ document: DayAgendaDocument) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            agendaGeneration &+= 1
            pendingAgenda = (agendaGeneration, document)
            if persistenceWakeScheduled { return false }
            persistenceWakeScheduled = true
            return true
        }

        func enqueueHistory(encodeVerified: @escaping @Sendable () throws -> Data, preserveDamaged: Bool) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            historyGeneration &+= 1
            let mergedPreserveDamaged = (pendingHistory?.preserveDamaged ?? false) || preserveDamaged
            pendingHistory = PendingHistory(
                generation: historyGeneration,
                encodeVerified: encodeVerified,
                preserveDamaged: mergedPreserveDamaged
            )
            if persistenceWakeScheduled { return false }
            persistenceWakeScheduled = true
            return true
        }

        func enqueueWidget(_ snapshot: AppData, immediate: Bool) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            widgetGeneration &+= 1
            let mergedImmediate = (pendingWidget?.immediate ?? false) || immediate
            pendingWidget = PendingWidget(
                generation: widgetGeneration,
                snapshot: snapshot,
                immediate: mergedImmediate
            )
            if mergedImmediate {
                widgetSleepTask?.cancel()
            }
            if widgetWakeScheduled { return false }
            widgetWakeScheduled = true
            return true
        }

        func setPersistenceSleepTask(_ task: Task<Void, Never>?) {
            lock.lock()
            persistenceSleepTask = task
            let shouldCancel = flushRequested
            lock.unlock()
            if shouldCancel {
                task?.cancel()
            }
        }

        func setWidgetSleepTask(_ task: Task<Void, Never>?) {
            lock.lock()
            widgetSleepTask = task
            let shouldCancel = flushRequested || (pendingWidget?.immediate ?? false)
            lock.unlock()
            if shouldCancel {
                task?.cancel()
            }
        }

        func beginFlush() {
            lock.lock()
            flushRequested = true
            let pSleep = persistenceSleepTask
            let wSleep = widgetSleepTask
            lock.unlock()
            pSleep?.cancel()
            wSleep?.cancel()
        }

        func endFlushIfEmpty() {
            lock.lock()
            if pendingLibrary == nil && pendingAgenda == nil && pendingHistory == nil && pendingWidget == nil {
                flushRequested = false
            }
            lock.unlock()
        }

        func isFlushRequested() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return flushRequested
        }

        func shouldSkipWidgetDelay() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return flushRequested || (pendingWidget?.immediate ?? false)
        }

        func takePersistenceBatch() -> (
            history: PendingHistory?,
            library: (generation: UInt64, data: AppData)?,
            agenda: (generation: UInt64, document: DayAgendaDocument)?
        ) {
            lock.lock()
            defer { lock.unlock() }
            let batch = (pendingHistory, pendingLibrary, pendingAgenda)
            pendingHistory = nil
            pendingLibrary = nil
            pendingAgenda = nil
            return batch
        }

        func takeWidget() -> PendingWidget? {
            lock.lock()
            defer { lock.unlock() }
            let item = pendingWidget
            pendingWidget = nil
            return item
        }

        func finishPersistenceWakeIfEmpty() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if pendingHistory != nil || pendingLibrary != nil || pendingAgenda != nil {
                return false
            }
            persistenceWakeScheduled = false
            persistenceSleepTask = nil
            return true
        }

        func finishWidgetWakeIfEmpty() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if pendingWidget != nil {
                return false
            }
            widgetWakeScheduled = false
            widgetSleepTask = nil
            return true
        }

        func hasPendingPersistence() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return pendingHistory != nil || pendingLibrary != nil || pendingAgenda != nil
        }

        func hasPendingWidget() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return pendingWidget != nil
        }

        func isCurrent(_ kind: DocumentKind, generation: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return switch kind {
            case .library: libraryGeneration == generation
            case .agenda: agendaGeneration == generation
            case .history: historyGeneration == generation
            case .widget: widgetGeneration == generation
            }
        }

        func invalidate(_ kinds: Set<DocumentKind>) {
            lock.lock()
            var cancelPersistence = false
            var cancelWidget = false
            if kinds.contains(.library) {
                libraryGeneration &+= 1
                pendingLibrary = nil
                cancelPersistence = true
            }
            if kinds.contains(.agenda) {
                agendaGeneration &+= 1
                pendingAgenda = nil
                cancelPersistence = true
            }
            if kinds.contains(.history) {
                historyGeneration &+= 1
                pendingHistory = nil
                cancelPersistence = true
            }
            if kinds.contains(.widget) {
                widgetGeneration &+= 1
                pendingWidget = nil
                cancelWidget = true
            }
            let pSleep = cancelPersistence ? persistenceSleepTask : nil
            let wSleep = cancelWidget ? widgetSleepTask : nil
            lock.unlock()
            pSleep?.cancel()
            wSleep?.cancel()
        }
    }

    private final class IOState: @unchecked Sendable {
        let lock = NSLock()
        var cachedLibraryBytes: Data?
        var cachedAgendaBytes: Data?
    }

    private let configuration: Configuration
    private let mailbox: Mailbox
    private let ioState = IOState()

    private var persistenceDrainTask: Task<Void, Never>?
    private var widgetDrainTask: Task<Void, Never>?

    public init(configuration: Configuration) {
        self.configuration = configuration
        self.mailbox = Mailbox(eventHandler: configuration.onEvent)
    }

    public nonisolated func setEventHandler(_ handler: (@Sendable (Event) async -> Void)?) {
        mailbox.setEventHandler(handler)
    }

    public nonisolated func scheduleLibrary(_ data: AppData) {
        if mailbox.enqueueLibrary(data) {
            Task { await self.runPersistenceWake() }
        }
    }

    public nonisolated func scheduleAgenda(_ document: DayAgendaDocument) {
        if mailbox.enqueueAgenda(document) {
            Task { await self.runPersistenceWake() }
        }
    }

    public nonisolated func scheduleHistory<Archive: Codable & Sendable>(_ archive: Archive, preserveDamaged: Bool = false) {
        let encodeVerified: @Sendable () throws -> Data = {
            let bytes = try JSONCoding.encoder().encode(archive)
            _ = try JSONCoding.decode(Archive.self, from: bytes)
            return bytes
        }
        if mailbox.enqueueHistory(encodeVerified: encodeVerified, preserveDamaged: preserveDamaged) {
            Task { await self.runPersistenceWake() }
        }
    }

    public nonisolated func scheduleWidget(_ snapshot: AppData, immediate: Bool = false) {
        if mailbox.enqueueWidget(snapshot, immediate: immediate) {
            Task { await self.runWidgetWake() }
        }
    }

    /// Synchronously invalidates pending writes and backup caches for `kinds`, then runs `body`
    /// while holding the file I/O lock so recovery/reload never races with an in-flight disk write.
    public nonisolated func withExclusiveAccess<T>(
        invalidating kinds: Set<DocumentKind>,
        _ body: () throws -> T
    ) rethrows -> T {
        ioState.lock.lock()
        defer { ioState.lock.unlock() }
        mailbox.invalidate(kinds)
        if kinds.contains(.library) {
            ioState.cachedLibraryBytes = nil
        }
        if kinds.contains(.agenda) {
            ioState.cachedAgendaBytes = nil
        }
        return try body()
    }

    /// Cancels any pending coalescing windows and drains all queued persistence and widget writes immediately.
    public func flush() async {
        mailbox.beginFlush()
        defer { mailbox.endFlushIfEmpty() }

        while true {
            if let existing = persistenceDrainTask {
                await existing.value
            }
            if mailbox.hasPendingPersistence() {
                await drainPersistence()
            }
            if let existing = widgetDrainTask {
                await existing.value
            }
            if mailbox.hasPendingWidget() {
                await drainWidget()
            }
            if !mailbox.hasPendingPersistence() && !mailbox.hasPendingWidget()
                && persistenceDrainTask == nil && widgetDrainTask == nil {
                break
            }
        }
    }

    private func runPersistenceWake() async {
        while true {
            let delay = configuration.persistenceCoalesceDelay
            if delay > .zero && !mailbox.isFlushRequested() {
                let sleepTask = Task<Void, Never> {
                    _ = try? await Task.sleep(for: delay)
                }
                mailbox.setPersistenceSleepTask(sleepTask)
                await sleepTask.value
                mailbox.setPersistenceSleepTask(nil)
            }
            await drainPersistence()
            if mailbox.finishPersistenceWakeIfEmpty() {
                return
            }
        }
    }

    private func runWidgetWake() async {
        while true {
            let delay = configuration.widgetCoalesceDelay
            if delay > .zero && !mailbox.shouldSkipWidgetDelay() {
                let sleepTask = Task<Void, Never> {
                    _ = try? await Task.sleep(for: delay)
                }
                mailbox.setWidgetSleepTask(sleepTask)
                await sleepTask.value
                mailbox.setWidgetSleepTask(nil)
            }
            await drainWidget()
            if mailbox.finishWidgetWakeIfEmpty() {
                return
            }
        }
    }

    private func drainPersistence() async {
        while let existing = persistenceDrainTask {
            await existing.value
        }
        guard mailbox.hasPendingPersistence() else { return }
        let task = Task {
            await self.performPersistenceDrainLoop()
            self.persistenceDrainTask = nil
        }
        persistenceDrainTask = task
        await task.value
    }

    private func drainWidget() async {
        while let existing = widgetDrainTask {
            await existing.value
        }
        guard mailbox.hasPendingWidget() else { return }
        let task = Task {
            await self.performWidgetDrainLoop()
            self.widgetDrainTask = nil
        }
        widgetDrainTask = task
        await task.value
    }

    private func performPersistenceDrainLoop() async {
        while true {
            let batch = mailbox.takePersistenceBatch()
            if batch.history == nil && batch.library == nil && batch.agenda == nil {
                return
            }
            if let history = batch.history {
                await persistHistory(history)
            }
            if let library = batch.library {
                await persistLibrary(library.data, generation: library.generation)
            }
            if let agenda = batch.agenda {
                await persistAgenda(agenda.document, generation: agenda.generation)
            }
        }
    }

    private func performWidgetDrainLoop() async {
        while let pending = mailbox.takeWidget() {
            guard mailbox.isCurrent(.widget, generation: pending.generation) else { continue }
            guard let syncWidget = configuration.syncWidget else { continue }
            do {
                try syncWidget(pending.snapshot)
                if mailbox.isCurrent(.widget, generation: pending.generation) {
                    await emit(.widgetSucceeded(Date()))
                }
            } catch {
                if mailbox.isCurrent(.widget, generation: pending.generation) {
                    await emit(.widgetFailed(error.localizedDescription))
                }
            }
        }
    }

    private func persistLibrary(_ value: AppData, generation: UInt64) async {
        guard mailbox.isCurrent(.library, generation: generation) else { return }
        let bytes: Data
        do {
            bytes = try Self.encodeVerifiedLibrary(value)
        } catch {
            if mailbox.isCurrent(.library, generation: generation) {
                await emit(.libraryFailed(error.localizedDescription))
            }
            return
        }

        let writeError: (any Error)? = {
            ioState.lock.lock()
            defer { ioState.lock.unlock() }
            guard mailbox.isCurrent(.library, generation: generation) else { return nil }
            do {
                try configuration.createDirectory(configuration.libraryURL.deletingLastPathComponent())
                if let cached = ioState.cachedLibraryBytes {
                    try? configuration.writeFile(cached, configuration.libraryBackupURL)
                } else {
                    writeBackupIfValidLocked(
                        from: configuration.libraryURL,
                        to: configuration.libraryBackupURL
                    ) { data in
                        try JSONCoding.decode(AppData.self, from: data)
                            .validate(enforceMetadataBounds: false, enforceScheduleLimit: false)
                    }
                }
                try configuration.writeFile(bytes, configuration.libraryURL)
                ioState.cachedLibraryBytes = bytes
                return nil
            } catch {
                return error
            }
        }()

        if let writeError, mailbox.isCurrent(.library, generation: generation) {
            await emit(.libraryFailed(writeError.localizedDescription))
        }
    }

    private func persistAgenda(_ value: DayAgendaDocument, generation: UInt64) async {
        guard mailbox.isCurrent(.agenda, generation: generation) else { return }
        let bytes: Data
        do {
            bytes = try Self.encodeVerifiedAgenda(value)
        } catch {
            if mailbox.isCurrent(.agenda, generation: generation) {
                await emit(.agendaFailed(error.localizedDescription))
            }
            return
        }

        let writeError: (any Error)? = {
            ioState.lock.lock()
            defer { ioState.lock.unlock() }
            guard mailbox.isCurrent(.agenda, generation: generation) else { return nil }
            do {
                try configuration.createDirectory(configuration.agendaURL.deletingLastPathComponent())
                if let cached = ioState.cachedAgendaBytes {
                    try? configuration.writeFile(cached, configuration.agendaBackupURL)
                } else {
                    writeBackupIfValidLocked(
                        from: configuration.agendaURL,
                        to: configuration.agendaBackupURL
                    ) { data in
                        try JSONCoding.decode(DayAgendaDocument.self, from: data).validate()
                    }
                }
                try configuration.writeFile(bytes, configuration.agendaURL)
                ioState.cachedAgendaBytes = bytes
                return nil
            } catch {
                return error
            }
        }()

        if let writeError, mailbox.isCurrent(.agenda, generation: generation) {
            await emit(.agendaFailed(writeError.localizedDescription))
        }
    }

    private func persistHistory(_ pending: PendingHistory) async {
        guard mailbox.isCurrent(.history, generation: pending.generation) else { return }
        let bytes: Data
        do {
            bytes = try pending.encodeVerified()
        } catch {
            if mailbox.isCurrent(.history, generation: pending.generation) {
                await emit(.historyFailed(error.localizedDescription))
            }
            return
        }

        let writeResult: Result<Bool, any Error> = {
            ioState.lock.lock()
            defer { ioState.lock.unlock() }
            guard mailbox.isCurrent(.history, generation: pending.generation) else { return .success(false) }
            do {
                try configuration.createDirectory(configuration.historyURL.deletingLastPathComponent())
                if pending.preserveDamaged, configuration.fileExists(configuration.historyURL) {
                    let preserved = configuration.historyURL.appendingPathExtension("damaged-\(UUID())")
                    try configuration.copyFile(configuration.historyURL, preserved)
                }
                try configuration.writeFile(bytes, configuration.historyURL)
                return .success(true)
            } catch {
                return .failure(error)
            }
        }()

        switch writeResult {
        case .success(true):
            if mailbox.isCurrent(.history, generation: pending.generation) {
                await emit(.historySucceeded)
            }
        case .success(false):
            break
        case .failure(let error):
            if mailbox.isCurrent(.history, generation: pending.generation) {
                await emit(.historyFailed(error.localizedDescription))
            }
        }
    }

    private func writeBackupIfValidLocked(from source: URL, to destination: URL, validate: (Data) throws -> Void) {
        guard configuration.fileExists(source),
              let existing = try? configuration.readFile(source),
              (try? validate(existing)) != nil else { return }
        try? configuration.writeFile(existing, destination)
    }

    private func emit(_ event: Event) async {
        guard let handler = mailbox.currentEventHandler() else { return }
        await handler(event)
    }

    private static func encodeVerifiedLibrary(_ value: AppData) throws -> Data {
        let bytes = try JSONCoding.encoder().encode(value)
        let verified = try JSONCoding.decode(AppData.self, from: bytes)
        try verified.validate(enforceMetadataBounds: false, enforceScheduleLimit: false)
        return bytes
    }

    private static func encodeVerifiedAgenda(_ value: DayAgendaDocument) throws -> Data {
        let bytes = try JSONCoding.encoder().encode(value)
        let verified = try JSONCoding.decode(DayAgendaDocument.self, from: bytes)
        try verified.validate()
        return bytes
    }
}
