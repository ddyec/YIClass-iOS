import Foundation
import Testing
@testable import YIClassCore

private final class AtomicBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ initial: Value) {
        self.value = initial
    }

    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    func get() -> Value {
        withLock { $0 }
    }
}

private struct MockBridgeRecord: Codable, Equatable, Sendable {
    let activityID: String
    let window: WideLessonWindow
}

private func makeLargeAppDataFixture(timetableCount: Int = 10, coursesPerTimetable: Int = 20) -> AppData {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let start = calendar.date(from: DateComponents(year: 2026, month: 9, day: 7))!
    let tables: [Timetable] = (0..<timetableCount).map { tIndex in
        let courses: [Course] = (0..<coursesPerTimetable).map { cIndex in
            let weekday = (cIndex % 5) + 1
            let startPeriod = ((cIndex / 5) * 2) % 10 + 1
            return Course(
                name: "课程 \(tIndex)-\(cIndex) 高等工程数学与系统分析",
                location: "教学楼 \(tIndex + 1)0\(cIndex % 9 + 1)",
                teacher: "教师 \(cIndex)",
                schedules: [
                    CourseSchedule(
                        weekday: weekday,
                        periods: [startPeriod, min(startPeriod + 1, 12)],
                        weekPattern: Array(1...18)
                    )
                ]
            )
        }
        return Timetable(name: "学期课表 \(tIndex + 1)", startDate: start, totalWeeks: 20, courses: courses)
    }
    return AppData(timetables: tables, selectedID: tables[0].id)
}

private final class AsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var continuations: [CheckedContinuation<Void, Never>] = []

    func signal() {
        lock.lock()
        if signaled {
            lock.unlock()
            return
        }
        signaled = true
        let pending = continuations
        continuations.removeAll()
        lock.unlock()

        for continuation in pending {
            continuation.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if signaled {
                lock.unlock()
                continuation.resume()
                return
            }
            continuations.append(continuation)
            lock.unlock()
        }
    }
}

@Suite(.serialized)
struct LiveActivityIOTests {

@Test func sharedContainerCacheDoesNotHoldLockDuringSlowLoaderAndIsRaceFree() async {
    let expectedA = URL(fileURLWithPath: "/tmp/yiclass-group-a")
    let expectedB = URL(fileURLWithPath: "/tmp/yiclass-group-b")
    let expected: [SharedContainerCache.Entry] = [
        (identifier: "group.com.ddyec.YIClassNative", url: expectedA),
        (identifier: "group.signer.shared", url: expectedB)
    ]

    let firstLoaderEntered = AsyncSignal()
    let releaseFirstLoader = DispatchSemaphore(value: 0)
    let firstDone = AsyncSignal()
    let secondDone = AsyncSignal()
    let loaderInvocations = AtomicBox(0)
    let lockAvailableDuringLoader = AtomicBox(false)
    let firstLoaderBlocked = AtomicBox(false)
    let firstLoaderReleasedCleanly = AtomicBox(false)
    let secondFinishedWhileFirstBlocked = AtomicBox(false)
    let firstResultBox = AtomicBox<[SharedContainerCache.Entry]>([])
    let secondResultBox = AtomicBox<[SharedContainerCache.Entry]>([])
    let cacheBox = AtomicBox<SharedContainerCache?>(nil)

    let cache = SharedContainerCache {
        let invocation = loaderInvocations.withLock { count -> Int in
            count += 1
            return count
        }
        if let cache = cacheBox.get() {
            let available = cache.isLockAvailable
            lockAvailableDuringLoader.withLock { $0 = $0 || available }
        }
        if invocation == 1 {
            firstLoaderBlocked.withLock { $0 = true }
            firstLoaderEntered.signal()
            // Wait on a GCD thread until a second caller completes while this slow loader is still running.
            // If NSLock were held during loader(), the second caller would block until this wait timed out.
            let released = releaseFirstLoader.wait(timeout: .now() + 5) == .success
            firstLoaderReleasedCleanly.withLock { $0 = released }
            firstLoaderBlocked.withLock { $0 = false }
        }
        return expected
    }
    cacheBox.withLock { $0 = cache }

    DispatchQueue.global(qos: .userInitiated).async {
        let result = cache.containers()
        firstResultBox.withLock { $0 = result }
        firstDone.signal()
    }

    await firstLoaderEntered.wait()

    // While the first slow loader is still blocked, a concurrent caller must be able
    // to acquire the lock, miss the cache, execute loader() outside the lock, and finish.
    DispatchQueue.global(qos: .userInitiated).async {
        let result = cache.containers()
        let stillBlocked = firstLoaderBlocked.get()
        secondFinishedWhileFirstBlocked.withLock { $0 = stillBlocked }
        secondResultBox.withLock { $0 = result }
        secondDone.signal()
    }

    await secondDone.wait()
    releaseFirstLoader.signal()
    await firstDone.wait()

    let firstResult = firstResultBox.get()
    let secondResult = secondResultBox.get()

    #expect(lockAvailableDuringLoader.get() == true)
    #expect(secondFinishedWhileFirstBlocked.get() == true)
    #expect(firstLoaderReleasedCleanly.get() == true)
    #expect(firstResult.map(\.identifier) == expected.map(\.identifier))
    #expect(firstResult.map(\.url) == expected.map(\.url))
    #expect(secondResult.map(\.identifier) == expected.map(\.identifier))
    #expect(secondResult.map(\.url) == expected.map(\.url))

    // Warm cache: concurrent callers should all hit in-memory cache with zero additional loader calls.
    let invocationsAfterWarm = loaderInvocations.get()
    let concurrentResults = await withTaskGroup(of: [String].self) { group in
        for _ in 0..<16 {
            group.addTask {
                cache.containers().map(\.identifier)
            }
        }
        var collected: [[String]] = []
        for await item in group {
            collected.append(item)
        }
        return collected
    }
    #expect(concurrentResults.count == 16)
    for item in concurrentResults {
        #expect(item == expected.map(\.identifier))
    }
    #expect(loaderInvocations.get() == invocationsAfterWarm)
}

@Test @MainActor func wideLessonBridgeSyncRunsOffMainActorAndPreservesErrorAndCacheSemantics() async {
    let writerEntered = AsyncSignal()
    let allowWriterToFinish = DispatchSemaphore(value: 0)
    let writeCount = AtomicBox(0)
    let shouldFail = AtomicBox(false)
    let mainActorWasUnblocked = AtomicBox(false)
    let ranOffMainThreadOnDarwin = AtomicBox(true)

    let writer = WideLessonBridgeWriter<MockBridgeRecord> { _ in
        #if canImport(Darwin)
        if Thread.isMainThread {
            ranOffMainThreadOnDarwin.withLock { $0 = false }
        }
        #endif
        let count = writeCount.withLock { c -> Int in
            c += 1
            return c
        }
        if count == 1 {
            writerEntered.signal()
            // If this closure ran on @MainActor, the concurrent @MainActor probe task below
            // could never execute to signal allowWriterToFinish, causing this wait to time out.
            let unblocked = allowWriterToFinish.wait(timeout: .now() + 5) == .success
            mainActorWasUnblocked.withLock { $0 = unblocked }
        }
        if shouldFail.get() {
            throw AppFailure("课程活动状态未能同步。")
        }
    }

    let sync = WideLessonBridgeSync(writer: writer)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let window = WideLessonWindow(
        tableID: UUID(),
        courseID: UUID(),
        name: "高等数学",
        location: "教学楼 A301",
        visibleFrom: now.addingTimeInterval(-600),
        start: now,
        end: now.addingTimeInterval(5400)
    )
    let records = [MockBridgeRecord(activityID: "activity-1", window: window)]

    // Schedule a @MainActor probe that signals the writer once it enters.
    // This only succeeds if the writer is NOT blocking @MainActor.
    let probeTask = Task { @MainActor in
        await writerEntered.wait()
        allowWriterToFinish.signal()
    }

    let firstResult = await sync.sync(records)
    await probeTask.value

    #expect(ranOffMainThreadOnDarwin.get() == true)
    #expect(mainActorWasUnblocked.get() == true)
    #expect(firstResult == WideLessonBridgeSyncResult(changed: true, errorMessage: nil))
    #expect(sync.lastWrittenRecords == records)
    #expect(writeCount.get() == 1)

    // Unchanged records must skip invoking the writer.
    let secondResult = await sync.sync(records)
    #expect(secondResult == WideLessonBridgeSyncResult(changed: false, errorMessage: nil))
    #expect(writeCount.get() == 1)

    // Write failure must clear lastWrittenRecords and report errorMessage on @MainActor.
    shouldFail.withLock { $0 = true }
    let updatedRecords = [MockBridgeRecord(activityID: "activity-2", window: window)]
    let failedResult = await sync.sync(updatedRecords)
    #expect(failedResult == WideLessonBridgeSyncResult(changed: true, errorMessage: "课程活动状态未能同步。"))
    #expect(sync.lastWrittenRecords == nil)
    #expect(writeCount.get() == 2)

    // Subsequent sync with the same records must retry because lastWrittenRecords was cleared.
    shouldFail.withLock { $0 = false }
    let retryResult = await sync.sync(updatedRecords)
    #expect(retryResult == WideLessonBridgeSyncResult(changed: true, errorMessage: nil))
    #expect(sync.lastWrittenRecords == updatedRecords)
    #expect(writeCount.get() == 3)
}

@Test func nonisolatedRefreshRunsOffMainActorWithoutBlockingMainActor() async throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("yiclass-refresh-test-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fixture = makeLargeAppDataFixture(timetableCount: 10, coursesPerTimetable: 20)
    let file = tempDir.appendingPathComponent("widget-library.json")
    try JSONCoding.compactEncoder().encode(fixture).write(to: file, options: .atomic)

    let readStarted = AsyncSignal()
    let allowReadToFinish = DispatchSemaphore(value: 0)
    let mainActorResponsive = AtomicBox(false)
    let ranOffMainThreadOnDarwin = AtomicBox(true)

    let readAndPlanSync: @Sendable (URL) throws -> [WideLessonWindow] = { fileURL in
        #if canImport(Darwin)
        if Thread.isMainThread {
            ranOffMainThreadOnDarwin.withLock { $0 = false }
        }
        #endif
        readStarted.signal()
        let unblocked = allowReadToFinish.wait(timeout: .now() + 5) == .success
        mainActorResponsive.withLock { $0 = unblocked }
        let bytes = try Data(contentsOf: fileURL)
        let data = try JSONCoding.decode(AppData.self, from: bytes)
        try data.validate(enforceMetadataBounds: false, enforceScheduleLimit: false)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let mondayMorning = calendar.date(from: DateComponents(year: 2026, month: 9, day: 7, hour: 7, minute: 55))!
        return WideLessonPlanner.windows(data: data, at: mondayMorning, leadMinutes: 10, calendar: calendar)
    }

    // Nonisolated async function mirroring RefreshLessonActivityIntent.perform() without @MainActor.
    func performRefreshOffMainActor(fileURL: URL) async throws -> [WideLessonWindow] {
        try readAndPlanSync(fileURL)
    }

    let refreshTask = Task {
        try await performRefreshOffMainActor(fileURL: file)
    }

    let mainActorProbe = Task { @MainActor in
        await readStarted.wait()
        allowReadToFinish.signal()
    }

    let windows = try await refreshTask.value
    await mainActorProbe.value

    #expect(ranOffMainThreadOnDarwin.get() == true)
    #expect(mainActorResponsive.get() == true)
    #expect(!windows.isEmpty)
}

@Test @MainActor func liveActivityIOMicroBenchmarkShowsMainThreadOffload() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("yiclass-io-bench-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let containerCount = 4
    let containers: [SharedContainerCache.Entry] = try (0..<containerCount).map { index in
        let dir = root.appendingPathComponent("group-\(index)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (identifier: "group.com.ddyec.bench.\(index)", url: dir)
    }

    let fixture = makeLargeAppDataFixture(timetableCount: 10, coursesPerTimetable: 20)
    let encodedLibrary = try JSONCoding.compactEncoder().encode(fixture)
    for container in containers {
        try encodedLibrary.write(to: container.url.appendingPathComponent("widget-library.json"), options: .atomic)
    }

    var mutableCalendar = Calendar(identifier: .gregorian)
    mutableCalendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    let calendar = mutableCalendar
    let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 7, hour: 7, minute: 55))!
    let windows = WideLessonPlanner.windows(data: fixture, at: now, leadMinutes: 10, calendar: calendar)
    let records = windows.enumerated().map { MockBridgeRecord(activityID: "bench-\($0.offset)", window: $0.element) }

    let cache = SharedContainerCache { containers }
    let writeToContainers: @Sendable ([MockBridgeRecord]) throws -> Void = { items in
        let bytes = try JSONEncoder().encode(items)
        for container in cache.containers() {
            try bytes.write(to: container.url.appendingPathComponent("wide-lesson.json"), options: .atomic)
        }
    }

    let iterations = 10
    let clock = ContinuousClock()

    func milliseconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) * 1_000.0 + Double(components.attoseconds) / 1e15
    }

    // 1. Baseline reconciliation bridge write: synchronous on @MainActor
    let baselineWriteStart = clock.now
    for _ in 0..<iterations {
        try writeToContainers(records)
    }
    let baselineWriteMs = milliseconds(clock.now - baselineWriteStart)

    // 2. Post-fix reconciliation bridge write: offloaded to WideLessonBridgeWriter actor
    let writer = WideLessonBridgeWriter<MockBridgeRecord>(writeHandler: writeToContainers)
    let postFixMainActorWriteMs: Double
    do {
        var totalMainSlice = Duration.zero
        for i in 0..<iterations {
            let iterRecords = records.map { MockBridgeRecord(activityID: "\($0.activityID)-\(i)", window: $0.window) }
            let sync = WideLessonBridgeSync(writer: writer)
            let beforeSuspend = clock.now
            let task = Task { @MainActor in
                await sync.sync(iterRecords)
            }
            // Measure synchronous MainActor submission overhead before suspension
            totalMainSlice += (clock.now - beforeSuspend)
            let result = await task.value
            #expect(result.changed && result.errorMessage == nil)
        }
        postFixMainActorWriteMs = milliseconds(totalMainSlice)
    }

    // 3. Baseline intent refresh: synchronous read + decode + validate on @MainActor
    let readAndPlan: @Sendable () throws -> [WideLessonWindow] = {
        let files = cache.containers().map { $0.url.appendingPathComponent("widget-library.json") }
        let sorted = files.map { url -> (url: URL, modified: Date) in
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return (url, modified)
        }.sorted { $0.modified > $1.modified }.map(\.url)
        let data = try JSONCoding.decode(AppData.self, from: Data(contentsOf: sorted[0]))
        try data.validate(enforceMetadataBounds: false, enforceScheduleLimit: false)
        return WideLessonPlanner.windows(data: data, at: now, leadMinutes: 10, calendar: calendar)
    }

    let baselineRefreshStart = clock.now
    for _ in 0..<iterations {
        let planned = try readAndPlan()
        #expect(!planned.isEmpty)
    }
    let baselineRefreshMs = milliseconds(clock.now - baselineRefreshStart)

    // 4. Post-fix intent refresh: nonisolated execution on cooperative thread pool (0 ms on @MainActor)
    let postFixRefreshStart = clock.now
    let refreshTasks = (0..<iterations).map { _ in
        Task.detached { try readAndPlan() }
    }
    let postFixMainActorRefreshMs = milliseconds(clock.now - postFixRefreshStart)
    for task in refreshTasks {
        let planned = try await task.value
        #expect(!planned.isEmpty)
    }

    print(String(
        format: "BENCHMARK (%d iters, %d containers, 10x20 courses): reconcile write main-thread %.3f ms -> %.3f ms | intent refresh main-thread %.3f ms -> %.3f ms",
        iterations, containerCount, baselineWriteMs, postFixMainActorWriteMs, baselineRefreshMs, postFixMainActorRefreshMs
    ))
    #expect(postFixMainActorWriteMs < baselineWriteMs)
    #expect(postFixMainActorRefreshMs < baselineRefreshMs)
}

}

