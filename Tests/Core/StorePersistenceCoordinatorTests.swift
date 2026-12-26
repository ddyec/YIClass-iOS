import Foundation
import Testing
@testable import YIClassCore

private struct TestRevision: Codable, Equatable, Sendable {
    var id = UUID()
    var date = Date(timeIntervalSince1970: 1_700_000_000)
    var title: String
    var data: AppData
}

private struct TestConversation: Codable, Sendable {
    var id = UUID()
    var title: String
    var messages: [ChatMessage]
}

private struct TestAssistantArchive: Codable, Sendable {
    var conversations: [TestConversation] = []
    var revisions: [TestRevision] = []
}

private final class RecordingFileSystem: @unchecked Sendable {
    private let lock = NSLock()
    private var writeCounts: [String: Int] = [:]
    private var readCounts: [String: Int] = [:]
    private var failNextWriteForPath: Set<String> = []
    private var widgetSnapshots: [AppData] = []
    private var failNextWidgetSync = false
    private var events: [StorePersistenceCoordinator.Event] = []

    func writeFile(_ data: Data, to url: URL) throws {
        lock.lock()
        let path = url.path
        let shouldFail = failNextWriteForPath.remove(path) != nil
        if !shouldFail {
            writeCounts[path, default: 0] += 1
        }
        lock.unlock()
        if shouldFail {
            throw AppFailure("Simulated write failure for \(url.lastPathComponent)")
        }
        try data.write(to: url, options: [.atomic])
    }

    func readFile(_ url: URL) throws -> Data {
        lock.lock()
        readCounts[url.path, default: 0] += 1
        lock.unlock()
        return try Data(contentsOf: url)
    }

    func syncWidget(_ snapshot: AppData) throws {
        lock.lock()
        let shouldFail = failNextWidgetSync
        failNextWidgetSync = false
        if !shouldFail {
            widgetSnapshots.append(snapshot)
        }
        lock.unlock()
        if shouldFail {
            throw AppFailure("Simulated widget sync failure")
        }
    }

    func recordEvent(_ event: StorePersistenceCoordinator.Event) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    func setFailNextWrite(for url: URL) {
        lock.lock()
        failNextWriteForPath.insert(url.path)
        lock.unlock()
    }

    func setFailNextWidgetSync(_ fail: Bool) {
        lock.lock()
        failNextWidgetSync = fail
        lock.unlock()
    }

    func writeCount(for url: URL) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return writeCounts[url.path, default: 0]
    }

    func readCount(for url: URL) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return readCounts[url.path, default: 0]
    }

    func recordedWidgetSnapshots() -> [AppData] {
        lock.lock()
        defer { lock.unlock() }
        return widgetSnapshots
    }

    func recordedEvents() -> [StorePersistenceCoordinator.Event] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }
}

private func makeTempDirectory() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("yiclass-persistence-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func makeRealisticAppData(courseCount: Int = 12, editIndex: Int = 0) -> AppData {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let courses: [Course] = (0..<courseCount).map { idx in
        let weekday = (idx % 5) + 1
        let startPeriod = ((idx / 5) * 2) % 8 + 1
        return Course(
            name: "课程 \(idx + 1) - 修订 \(editIndex)",
            location: "教学楼 A\(100 + idx)",
            teacher: "教师 \(idx + 1)",
            color: 0xFF637EEA,
            schedules: [
                CourseSchedule(
                    weekday: weekday,
                    periods: [startPeriod, startPeriod + 1],
                    weekPattern: Array(1...18)
                )
            ]
        )
    }
    let table = Timetable(name: "2026 秋季学期 #\(editIndex)", startDate: start, courses: courses)
    return AppData(timetables: [table], selectedID: table.id)
}

private func makeRealisticArchive(baseData: AppData, revisionCount: Int = 30) -> TestAssistantArchive {
    let revisions = (0..<revisionCount).map { idx in
        TestRevision(title: "历史修订 \(idx + 1)", data: baseData)
    }
    let conversations = (0..<5).map { idx in
        TestConversation(
            title: "对话 \(idx + 1)",
            messages: [
                ChatMessage(role: "user", content: "请帮我调整第 \(idx + 1) 周的课程安排"),
                ChatMessage(role: "assistant", content: "已为你生成新的调课方案并保存。")
            ]
        )
    }
    return TestAssistantArchive(conversations: conversations, revisions: revisions)
}

@Test func coalescesTwentyRapidCommitsIntoSinglePrimaryBackupHistoryAndWidgetWrite() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let libraryURL = dir.appendingPathComponent("library.json")
    let backupURL = libraryURL.appendingPathExtension("backup")
    let historyURL = libraryURL.appendingPathExtension("history.json")

    // Seed an existing valid library.json before the session begins.
    let initialData = makeRealisticAppData(courseCount: 4, editIndex: 0)
    let initialBytes = try JSONCoding.encoder().encode(initialData)
    try initialBytes.write(to: libraryURL, options: [.atomic])

    let fs = RecordingFileSystem()
    let coordinator = StorePersistenceCoordinator(
        configuration: .init(
            libraryURL: libraryURL,
            persistenceCoalesceDelay: .milliseconds(150),
            widgetCoalesceDelay: .milliseconds(250),
            writeFile: { try fs.writeFile($0, to: $1) },
            readFile: { try fs.readFile($0) },
            syncWidget: { try fs.syncWidget($0) },
            onEvent: { fs.recordEvent($0) }
        )
    )

    var finalLibrary = initialData
    var finalWidget = initialData
    var finalArchive = TestAssistantArchive()

    for edit in 1...20 {
        var librarySnapshot = makeRealisticAppData(courseCount: 4, editIndex: edit)
        librarySnapshot.todos = []
        var widgetSnapshot = librarySnapshot
        widgetSnapshot.todos = [
            TodoItem(
                title: "待办 #\(edit)",
                createdAt: Date(timeIntervalSince1970: 1_700_000_000)
            )
        ]
        var archive = finalArchive
        archive.revisions.insert(TestRevision(title: "编辑 #\(edit)", data: finalLibrary), at: 0)
        archive.revisions = Array(archive.revisions.prefix(30))

        finalLibrary = librarySnapshot
        finalWidget = widgetSnapshot
        finalArchive = archive

        coordinator.scheduleHistory(archive)
        coordinator.scheduleLibrary(librarySnapshot)
        coordinator.scheduleWidget(widgetSnapshot, immediate: false)
    }

    await coordinator.flush()

    #expect(fs.writeCount(for: libraryURL) == 1)
    #expect(fs.writeCount(for: backupURL) == 1)
    #expect(fs.writeCount(for: historyURL) == 1)
    #expect(fs.recordedWidgetSnapshots().count == 1)

    let persistedLibrary = try JSONCoding.decode(AppData.self, from: Data(contentsOf: libraryURL))
    #expect(persistedLibrary == finalLibrary)
    #expect(persistedLibrary.todos.isEmpty)

    let persistedBackup = try JSONCoding.decode(AppData.self, from: Data(contentsOf: backupURL))
    #expect(persistedBackup == initialData)

    let persistedHistory = try JSONCoding.decode(TestAssistantArchive.self, from: Data(contentsOf: historyURL))
    #expect(persistedHistory.revisions.count == 20)
    #expect(persistedHistory.revisions.first?.title == "编辑 #20")

    #expect(fs.recordedWidgetSnapshots().last == finalWidget)
    #expect(fs.recordedWidgetSnapshots().last?.todos.first?.title == "待办 #20")
}

@Test func subsequentWritesReuseCachedVerifiedBytesWithoutRereadingDisk() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let libraryURL = dir.appendingPathComponent("library.json")
    let backupURL = libraryURL.appendingPathExtension("backup")

    let initialData = makeRealisticAppData(courseCount: 2, editIndex: 0)
    try JSONCoding.encoder().encode(initialData).write(to: libraryURL, options: [.atomic])

    let fs = RecordingFileSystem()
    let coordinator = StorePersistenceCoordinator(
        configuration: .init(
            libraryURL: libraryURL,
            persistenceCoalesceDelay: .milliseconds(10),
            writeFile: { try fs.writeFile($0, to: $1) },
            readFile: { try fs.readFile($0) }
        )
    )

    let firstEdit = makeRealisticAppData(courseCount: 2, editIndex: 1)
    coordinator.scheduleLibrary(firstEdit)
    await coordinator.flush()

    // First write of session reads existing disk file once to validate backup.
    #expect(fs.readCount(for: libraryURL) == 1)
    #expect(try JSONCoding.decode(AppData.self, from: Data(contentsOf: backupURL)) == initialData)

    let secondEdit = makeRealisticAppData(courseCount: 2, editIndex: 2)
    coordinator.scheduleLibrary(secondEdit)
    await coordinator.flush()

    // Second write reuses cached verified bytes without re-reading library.json from disk.
    #expect(fs.readCount(for: libraryURL) == 1)
    #expect(try JSONCoding.decode(AppData.self, from: Data(contentsOf: backupURL)) == firstEdit)
    #expect(try JSONCoding.decode(AppData.self, from: Data(contentsOf: libraryURL)) == secondEdit)
}

@Test func damagedExistingFileNeverOverwritesGoodBackupOnFirstWrite() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let libraryURL = dir.appendingPathComponent("library.json")
    let backupURL = libraryURL.appendingPathExtension("backup")

    let goodBackup = makeRealisticAppData(courseCount: 2, editIndex: 0)
    try JSONCoding.encoder().encode(goodBackup).write(to: backupURL, options: [.atomic])
    try Data("corrupted json {{{".utf8).write(to: libraryURL, options: [.atomic])

    let fs = RecordingFileSystem()
    let coordinator = StorePersistenceCoordinator(
        configuration: .init(
            libraryURL: libraryURL,
            persistenceCoalesceDelay: .milliseconds(10),
            writeFile: { try fs.writeFile($0, to: $1) },
            readFile: { try fs.readFile($0) }
        )
    )

    let freshEdit = makeRealisticAppData(courseCount: 2, editIndex: 1)
    coordinator.scheduleLibrary(freshEdit)
    await coordinator.flush()

    // Good backup must NOT be overwritten by the damaged library.json.
    #expect(fs.writeCount(for: backupURL) == 0)
    #expect(try JSONCoding.decode(AppData.self, from: Data(contentsOf: backupURL)) == goodBackup)
    #expect(try JSONCoding.decode(AppData.self, from: Data(contentsOf: libraryURL)) == freshEdit)
}

@Test func failedPrimaryWritePropagatesErrorAndDoesNotPoisonBackupCache() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let libraryURL = dir.appendingPathComponent("library.json")
    let backupURL = libraryURL.appendingPathExtension("backup")

    let fs = RecordingFileSystem()
    let coordinator = StorePersistenceCoordinator(
        configuration: .init(
            libraryURL: libraryURL,
            persistenceCoalesceDelay: .milliseconds(10),
            writeFile: { try fs.writeFile($0, to: $1) },
            readFile: { try fs.readFile($0) },
            onEvent: { fs.recordEvent($0) }
        )
    )

    let edit1 = makeRealisticAppData(courseCount: 2, editIndex: 1)
    coordinator.scheduleLibrary(edit1)
    await coordinator.flush()

    // Inject failure for edit2.
    fs.setFailNextWrite(for: libraryURL)
    let edit2 = makeRealisticAppData(courseCount: 2, editIndex: 2)
    coordinator.scheduleLibrary(edit2)
    await coordinator.flush()

    let failedEvents = fs.recordedEvents().filter {
        if case .libraryFailed = $0 { return true }
        return false
    }
    #expect(failedEvents.count == 1)
    #expect(try JSONCoding.decode(AppData.self, from: Data(contentsOf: libraryURL)) == edit1)

    // Subsequent edit3 must back up edit1 (the last verified written state), NOT failed edit2.
    let edit3 = makeRealisticAppData(courseCount: 2, editIndex: 3)
    coordinator.scheduleLibrary(edit3)
    await coordinator.flush()

    #expect(try JSONCoding.decode(AppData.self, from: Data(contentsOf: backupURL)) == edit1)
    #expect(try JSONCoding.decode(AppData.self, from: Data(contentsOf: libraryURL)) == edit3)
}

@Test func agendaCoalescingAndImmediateFlushBypassCoalescingWindow() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let libraryURL = dir.appendingPathComponent("library.json")
    let agendaURL = dir.appendingPathComponent("day-agenda.json")
    let agendaBackupURL = agendaURL.appendingPathExtension("backup")

    let initialAgenda = DayAgendaDocument(todos: [
        TodoItem(title: "初始待办", createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    ])
    try JSONCoding.encoder().encode(initialAgenda).write(to: agendaURL, options: [.atomic])

    let fs = RecordingFileSystem()
    let coordinator = StorePersistenceCoordinator(
        configuration: .init(
            libraryURL: libraryURL,
            persistenceCoalesceDelay: .seconds(5),
            widgetCoalesceDelay: .seconds(5),
            writeFile: { try fs.writeFile($0, to: $1) },
            readFile: { try fs.readFile($0) },
            syncWidget: { try fs.syncWidget($0) }
        )
    )

    var lastAgenda = initialAgenda
    for i in 1...20 {
        var doc = initialAgenda
        doc.revision = i
        doc.todos = [TodoItem(title: "待办修订 \(i)", createdAt: Date(timeIntervalSince1970: 1_700_000_000))]
        lastAgenda = doc
        coordinator.scheduleAgenda(doc)
    }

    let clock = ContinuousClock()
    let flushDuration = await clock.measure {
        await coordinator.flush()
    }

    // Flush must complete promptly without waiting for the 5-second coalescing window.
    #expect(flushDuration < .seconds(1))
    #expect(fs.writeCount(for: agendaURL) == 1)
    #expect(fs.writeCount(for: agendaBackupURL) == 1)
    #expect(try JSONCoding.decode(DayAgendaDocument.self, from: Data(contentsOf: agendaURL)) == lastAgenda)
    #expect(try JSONCoding.decode(DayAgendaDocument.self, from: Data(contentsOf: agendaBackupURL)) == initialAgenda)
}

@Test func forcedWidgetSyncBypassesCoalescingDelayAndReportsStatus() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let libraryURL = dir.appendingPathComponent("library.json")
    let fs = RecordingFileSystem()
    let coordinator = StorePersistenceCoordinator(
        configuration: .init(
            libraryURL: libraryURL,
            persistenceCoalesceDelay: .seconds(5),
            widgetCoalesceDelay: .seconds(5),
            writeFile: { try fs.writeFile($0, to: $1) },
            readFile: { try fs.readFile($0) },
            syncWidget: { try fs.syncWidget($0) },
            onEvent: { fs.recordEvent($0) }
        )
    )

    let snapshot = makeRealisticAppData(courseCount: 3, editIndex: 99)
    let clock = ContinuousClock()
    let start = clock.now
    coordinator.scheduleWidget(snapshot, immediate: true)

    // Poll briefly without calling flush() to prove immediate: true bypasses the 5s delay.
    while fs.recordedWidgetSnapshots().isEmpty && (clock.now - start) < .seconds(1) {
        try await Task.sleep(for: .milliseconds(10))
    }

    let elapsed = clock.now - start
    #expect(elapsed < .seconds(1))
    #expect(fs.recordedWidgetSnapshots() == [snapshot])
    #expect(fs.recordedEvents().contains {
        if case .widgetSucceeded = $0 { return true }
        return false
    })
}

@Test func exclusiveAccessCancelsSupersededQueuedWritesForRecovery() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let libraryURL = dir.appendingPathComponent("library.json")
    let fs = RecordingFileSystem()
    let coordinator = StorePersistenceCoordinator(
        configuration: .init(
            libraryURL: libraryURL,
            persistenceCoalesceDelay: .seconds(5),
            widgetCoalesceDelay: .seconds(5),
            writeFile: { try fs.writeFile($0, to: $1) },
            readFile: { try fs.readFile($0) },
            syncWidget: { try fs.syncWidget($0) }
        )
    )

    let queuedEdit = makeRealisticAppData(courseCount: 2, editIndex: 10)
    coordinator.scheduleLibrary(queuedEdit)
    coordinator.scheduleWidget(queuedEdit, immediate: false)

    let recoveredData = makeRealisticAppData(courseCount: 2, editIndex: 1)
    try coordinator.withExclusiveAccess(invalidating: [.library, .widget]) {
        try JSONCoding.encoder().encode(recoveredData).write(to: libraryURL, options: [.atomic])
    }

    await coordinator.flush()

    // Queued writes prior to recovery must not overwrite the recovered file.
    #expect(fs.writeCount(for: libraryURL) == 0)
    #expect(fs.recordedWidgetSnapshots().isEmpty)
    #expect(try JSONCoding.decode(AppData.self, from: Data(contentsOf: libraryURL)) == recoveredData)
}

@Test func regressionCoalescingCollapsesBurstComparedToPerEditWrites() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let coalescedFS = RecordingFileSystem()
    let coalescedLib = dir.appendingPathComponent("coalesced-library.json")
    let coalesced = StorePersistenceCoordinator(
        configuration: .init(
            libraryURL: coalescedLib,
            persistenceCoalesceDelay: .milliseconds(120),
            widgetCoalesceDelay: .milliseconds(200),
            writeFile: { try coalescedFS.writeFile($0, to: $1) },
            readFile: { try coalescedFS.readFile($0) },
            syncWidget: { try coalescedFS.syncWidget($0) }
        )
    )

    let uncoalescedFS = RecordingFileSystem()
    let uncoalescedLib = dir.appendingPathComponent("uncoalesced-library.json")
    let uncoalesced = StorePersistenceCoordinator(
        configuration: .init(
            libraryURL: uncoalescedLib,
            persistenceCoalesceDelay: .zero,
            widgetCoalesceDelay: .zero,
            writeFile: { try uncoalescedFS.writeFile($0, to: $1) },
            readFile: { try uncoalescedFS.readFile($0) },
            syncWidget: { try uncoalescedFS.syncWidget($0) }
        )
    )

    let snapshots = (1...20).map { makeRealisticAppData(courseCount: 6, editIndex: $0) }

    for snapshot in snapshots {
        coalesced.scheduleLibrary(snapshot)
        coalesced.scheduleWidget(snapshot, immediate: false)
    }
    await coalesced.flush()

    for snapshot in snapshots {
        uncoalesced.scheduleLibrary(snapshot)
        uncoalesced.scheduleWidget(snapshot, immediate: true)
        await uncoalesced.flush()
    }

    #expect(coalescedFS.writeCount(for: coalescedLib) == 1)
    #expect(coalescedFS.recordedWidgetSnapshots().count == 1)
    #expect(uncoalescedFS.writeCount(for: uncoalescedLib) == 20)
    #expect(uncoalescedFS.recordedWidgetSnapshots().count == 20)
}

@Test func benchmarkTwentyRapidEditsBeforeAndAfterWithContinuousClock() async throws {
    let dir = try makeTempDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }

    let baseData = makeRealisticAppData(courseCount: 15, editIndex: 0)
    let baseArchive = makeRealisticArchive(baseData: baseData, revisionCount: 30)

    let edits: [(AppData, TestAssistantArchive)] = (1...20).map { i in
        let data = makeRealisticAppData(courseCount: 15, editIndex: i)
        var archive = baseArchive
        archive.revisions.insert(TestRevision(title: "编辑 \(i)", data: data), at: 0)
        archive.revisions = Array(archive.revisions.prefix(30))
        return (data, archive)
    }

    let clock = ContinuousClock()

    // BEFORE: Synchronous inline encodeVerified + backup re-read/validate + archive rewrite + compact widget write per edit.
    let beforeDir = dir.appendingPathComponent("before", isDirectory: true)
    try FileManager.default.createDirectory(at: beforeDir, withIntermediateDirectories: true)
    let beforeLib = beforeDir.appendingPathComponent("library.json")
    let beforeBackup = beforeLib.appendingPathExtension("backup")
    let beforeHistory = beforeLib.appendingPathExtension("history.json")
    let beforeWidget = beforeDir.appendingPathComponent("widget-library.json")
    try JSONCoding.encoder().encode(baseData).write(to: beforeLib, options: [.atomic])

    var beforeWriteCount = 0
    let beforeDuration = try clock.measure {
        for (snapshot, archive) in edits {
            let libBytes = try JSONCoding.encoder().encode(snapshot)
            let verifiedLib = try JSONCoding.decode(AppData.self, from: libBytes)
            try verifiedLib.validate(enforceMetadataBounds: false, enforceScheduleLimit: false)

            let histBytes = try JSONCoding.encoder().encode(archive)
            _ = try JSONCoding.decode(TestAssistantArchive.self, from: histBytes)
            try histBytes.write(to: beforeHistory, options: [.atomic])
            beforeWriteCount += 1

            if FileManager.default.fileExists(atPath: beforeLib.path),
               let existing = try? Data(contentsOf: beforeLib),
               (try? JSONCoding.decode(AppData.self, from: existing).validate(enforceMetadataBounds: false, enforceScheduleLimit: false)) != nil {
                try? existing.write(to: beforeBackup, options: [.atomic])
                beforeWriteCount += 1
            }
            try libBytes.write(to: beforeLib, options: [.atomic])
            beforeWriteCount += 1

            let widgetBytes = try JSONCoding.compactEncoder().encode(snapshot)
            try widgetBytes.write(to: beforeWidget, options: [.atomic])
            beforeWriteCount += 1
        }
    }

    // AFTER: Offloaded & coalesced via StorePersistenceCoordinator.
    let afterDir = dir.appendingPathComponent("after", isDirectory: true)
    try FileManager.default.createDirectory(at: afterDir, withIntermediateDirectories: true)
    let afterLib = afterDir.appendingPathComponent("library.json")
    let afterBackup = afterLib.appendingPathExtension("backup")
    let afterHistory = afterLib.appendingPathExtension("history.json")
    let afterWidget = afterDir.appendingPathComponent("widget-library.json")
    try JSONCoding.encoder().encode(baseData).write(to: afterLib, options: [.atomic])

    let afterFS = RecordingFileSystem()
    let coordinator = StorePersistenceCoordinator(
        configuration: .init(
            libraryURL: afterLib,
            persistenceCoalesceDelay: .milliseconds(100),
            widgetCoalesceDelay: .milliseconds(200),
            writeFile: { try afterFS.writeFile($0, to: $1) },
            readFile: { try afterFS.readFile($0) },
            syncWidget: { snapshot in
                let widgetBytes = try JSONCoding.compactEncoder().encode(snapshot)
                try afterFS.writeFile(widgetBytes, to: afterWidget)
                try afterFS.syncWidget(snapshot)
            }
        )
    )

    let afterCommitDuration = clock.measure {
        for (snapshot, archive) in edits {
            coordinator.scheduleHistory(archive)
            coordinator.scheduleLibrary(snapshot)
            coordinator.scheduleWidget(snapshot, immediate: false)
        }
    }
    let afterFlushDuration = await clock.measure {
        await coordinator.flush()
    }

    let afterWriteCount = afterFS.writeCount(for: afterLib)
        + afterFS.writeCount(for: afterBackup)
        + afterFS.writeCount(for: afterHistory)
        + afterFS.writeCount(for: afterWidget)

    print("BENCHMARK_20_EDITS: before_inline=\(beforeDuration) writes=\(beforeWriteCount) | after_main_commit=\(afterCommitDuration) flush=\(afterFlushDuration) writes=\(afterWriteCount)")

    #expect(beforeWriteCount == 80) // 20 * (history + backup + library + widget)
    #expect(afterWriteCount == 4)   // 1 * (history + backup + library + widget)
    #expect(afterCommitDuration < beforeDuration)
}
