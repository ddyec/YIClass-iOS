import Foundation
import Testing
@testable import YIClassCore

private struct TestConversationSummary: ArchiveSummaryItem {
    var id: UUID
    var title: String
    var date: Date
}

private struct TestRevisionSummary: ArchiveSummaryItem {
    var id: UUID
    var title: String
    var date: Date
}

private struct TestArchiveIndex: ArchiveIndexContainer {
    var conversations: [TestConversationSummary] = []
    var revisions: [TestRevisionSummary] = []

    init(conversations: [TestConversationSummary] = [], revisions: [TestRevisionSummary] = []) {
        self.conversations = conversations
        self.revisions = revisions
    }
}

private struct TestConversationRecord: ArchiveRecordItem {
    var id: UUID
    var title: String
    var date: Date
    var messages: [ChatMessage]
    var modelHistory: [ChatMessage]
    var importing: Bool
    var importTable: Timetable?

    var summary: TestConversationSummary {
        TestConversationSummary(id: id, title: title, date: date)
    }
}

private struct TestLibraryRevision: ArchiveRecordItem {
    var id = UUID()
    var date = Date()
    var title: String
    var data: AppData

    var summary: TestRevisionSummary {
        TestRevisionSummary(id: id, title: title, date: date)
    }
}

private struct TestLegacyArchive: LegacyArchiveContainer {
    var conversations: [TestConversationRecord] = []
    var revisions: [TestLibraryRevision] = []
}

private typealias TestHistoryStore = HistoryArchiveStore<
    TestArchiveIndex,
    TestLegacyArchive,
    TestConversationRecord,
    TestLibraryRevision
>

private final class ArchiveIOTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var readURLs: [URL] = []
    private var writeEvents: [(url: URL, bytes: Int)] = []
    private var removeURLs: [URL] = []
    private var failReadOnPredicate: (@Sendable (URL) -> Bool)?
    private var failWriteOnPredicate: (@Sendable (URL, Int) -> Bool)?
    private var failCopyOnPredicate: (@Sendable (URL, URL) -> Bool)?

    func reset() {
        lock.lock()
        readURLs = []
        writeEvents = []
        removeURLs = []
        failReadOnPredicate = nil
        failWriteOnPredicate = nil
        failCopyOnPredicate = nil
        lock.unlock()
    }

    func setReadFailure(_ predicate: (@Sendable (URL) -> Bool)?) {
        lock.lock()
        failReadOnPredicate = predicate
        lock.unlock()
    }

    func setWriteFailure(_ predicate: (@Sendable (URL, Int) -> Bool)?) {
        lock.lock()
        failWriteOnPredicate = predicate
        lock.unlock()
    }

    func setCopyFailure(_ predicate: (@Sendable (URL, URL) -> Bool)?) {
        lock.lock()
        failCopyOnPredicate = predicate
        lock.unlock()
    }

    var reads: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return readURLs
    }

    var writes: [(url: URL, bytes: Int)] {
        lock.lock()
        defer { lock.unlock() }
        return writeEvents
    }

    var totalBytesWritten: Int {
        lock.lock()
        defer { lock.unlock() }
        return writeEvents.reduce(0) { $0 + $1.bytes }
    }

    var removals: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return removeURLs
    }

    func makeIO() -> ArchiveFileIO {
        let live = ArchiveFileIO.live
        return ArchiveFileIO(
            fileExists: live.fileExists,
            read: { url in
                self.lock.lock()
                self.readURLs.append(url)
                let shouldFail = self.failReadOnPredicate?(url) ?? false
                self.lock.unlock()
                if shouldFail {
                    throw AppFailure("Simulated read failure for \(url.lastPathComponent)")
                }
                return try live.read(url)
            },
            write: { data, url in
                self.lock.lock()
                let nextCount = self.writeEvents.count + 1
                let shouldFail = self.failWriteOnPredicate?(url, nextCount) ?? false
                self.lock.unlock()
                if shouldFail {
                    throw AppFailure("Simulated write failure for \(url.lastPathComponent)")
                }
                try live.write(data, url)
                self.lock.lock()
                self.writeEvents.append((url: url, bytes: data.count))
                self.lock.unlock()
            },
            copy: { src, dst in
                self.lock.lock()
                let shouldFail = self.failCopyOnPredicate?(src, dst) ?? false
                self.lock.unlock()
                if shouldFail {
                    throw AppFailure("Simulated copy failure for \(src.lastPathComponent)")
                }
                try live.copy(src, dst)
            },
            remove: { url in
                try live.remove(url)
                self.lock.lock()
                self.removeURLs.append(url)
                self.lock.unlock()
            },
            createDirectory: live.createDirectory
        )
    }
}

private func makeTempDir(_ name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yiclass-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func makeSampleAppData(timetableCount: Int = 1, coursesPerTable: Int = 3, seed: Int = 0) -> AppData {
    let baseDate = Date(timeIntervalSince1970: 1_788_220_800)
    var tables: [Timetable] = []
    for t in 0..<timetableCount {
        var courses: [Course] = []
        for c in 0..<coursesPerTable {
            let weekday = (c % 5) + 1
            let periodStart = ((c / 5) % 4) * 2 + 1
            let course = Course(
                name: "课程-\(seed)-\(t)-\(c)",
                location: "教学楼 A\(100 + c)",
                teacher: "教师 \(c)",
                schedules: [CourseSchedule(weekday: weekday, periods: [periodStart, periodStart + 1], weekPattern: Array(1...16))]
            )
            courses.append(course)
        }
        tables.append(Timetable(name: "课表-\(t)", startDate: baseDate, courses: courses))
    }
    return AppData(timetables: tables, selectedID: tables[0].id)
}

private func makeConversation(index: Int, approximateBytes: Int = 512) -> TestConversationRecord {
    let chunk = String(repeating: "课程安排与教室调整说明。", count: max(1, approximateBytes / 72))
    let userMsg = ChatMessage(role: "user", content: "对话 \(index)：\(chunk)")
    let assistantMsg = ChatMessage(role: "assistant", content: "已为您整理方案 \(index)：\(chunk)")
    return TestConversationRecord(
        id: UUID(),
        title: "对话 \(index)",
        date: Date(timeIntervalSince1970: 1_788_220_800 + Double(index * 60)),
        messages: [userMsg, assistantMsg],
        modelHistory: [userMsg, assistantMsg],
        importing: false,
        importTable: nil
    )
}

@Test func coldLaunchDoesNotReadArchiveIndexOrRecordFiles() async throws {
    let dir = try makeTempDir("cold-launch")
    defer { try? FileManager.default.removeItem(at: dir) }
    let libraryFile = dir.appendingPathComponent("library.json")

    let seedStore = TestHistoryStore(libraryFile: libraryFile)
    _ = try await seedStore.saveRevision(TestLibraryRevision(title: "初始化", data: makeSampleAppData()))
    _ = try await seedStore.saveConversation(makeConversation(index: 1))

    let tracker = ArchiveIOTracker()
    let coldStore = TestHistoryStore(libraryFile: libraryFile, io: tracker.makeIO())

    // Constructing the store for cold launch must perform zero archive reads.
    #expect(tracker.reads.isEmpty)
    #expect(tracker.writes.isEmpty)

    // Lazy load reads only index.json and zero per-record files.
    let result = await coldStore.loadIndexIfNeeded()
    #expect(result.issue == nil)
    #expect(result.index.revisions.count == 1)
    #expect(result.index.conversations.count == 1)
    let expectedIndexFile = await coldStore.indexFile
    #expect(tracker.reads == [expectedIndexFile])
}

@Test func legacyArchiveMigratesThirtyRevisionsAndTwentyConversationsCleanly() async throws {
    let dir = try makeTempDir("legacy-migration")
    defer { try? FileManager.default.removeItem(at: dir) }
    let libraryFile = dir.appendingPathComponent("library.json")
    let legacyFile = libraryFile.appendingPathExtension("history.json")

    let revisions = (0..<30).map { i in
        TestLibraryRevision(
            id: UUID(),
            date: Date(timeIntervalSince1970: 1_788_220_800 + Double(i * 60)),
            title: "修改-\(i)",
            data: makeSampleAppData(timetableCount: 1, coursesPerTable: 2, seed: i)
        )
    }
    let conversations = (0..<20).map { i in makeConversation(index: i, approximateBytes: 400) }
    let legacy = TestLegacyArchive(conversations: conversations, revisions: revisions)
    try JSONCoding.compactEncoder().encode(legacy).write(to: legacyFile)

    let tracker = ArchiveIOTracker()
    let store = TestHistoryStore(libraryFile: libraryFile, io: tracker.makeIO())
    let loadResult = await store.loadIndexIfNeeded()

    #expect(loadResult.issue == nil)
    #expect(loadResult.index.revisions.count == 30)
    #expect(loadResult.index.conversations.count == 20)
    #expect(!FileManager.default.fileExists(atPath: legacyFile.path))

    // Verify index.json was written AFTER all 50 record files, and legacy file was removed after index.json.
    let indexURL = await store.indexFile
    #expect(tracker.writes.count == 51)
    #expect(tracker.writes.last?.url == indexURL)
    #expect(tracker.removals == [legacyFile])

    // Verify every single record decodes identically on demand.
    for rev in revisions {
        let loaded = try await store.loadRevision(id: rev.id)
        #expect(loaded.id == rev.id)
        #expect(loaded.title == rev.title)
        #expect(loaded.data == rev.data)
    }
    for conv in conversations {
        let loaded = try await store.loadConversation(id: conv.id)
        #expect(loaded.id == conv.id)
        #expect(loaded.title == conv.title)
        #expect(loaded.messages.map(\.content) == conv.messages.map(\.content))
        #expect(loaded.modelHistory.map(\.content) == conv.modelHistory.map(\.content))
    }
}

@Test func midMigrationCrashPreservesLegacyArchiveUntilIndexCommitted() async throws {
    let dir = try makeTempDir("crash-safe-migration")
    defer { try? FileManager.default.removeItem(at: dir) }
    let libraryFile = dir.appendingPathComponent("library.json")
    let legacyFile = libraryFile.appendingPathExtension("history.json")

    let rev = TestLibraryRevision(title: "重要修改", data: makeSampleAppData())
    let conv = makeConversation(index: 1)
    try JSONCoding.compactEncoder().encode(TestLegacyArchive(conversations: [conv], revisions: [rev])).write(to: legacyFile)

    let tracker = ArchiveIOTracker()
    // Fail when writing index.json (the 3rd write after conv and rev).
    tracker.setWriteFailure { url, _ in url.lastPathComponent == "index.json" }

    let crashedStore = TestHistoryStore(libraryFile: libraryFile, io: tracker.makeIO())
    let crashedResult = await crashedStore.loadIndexIfNeeded()
    #expect(crashedResult.issue != nil)
    #expect(!crashedResult.didLoad)
    // Legacy file MUST still exist and must NOT be copied as damaged on transient I/O error!
    #expect(FileManager.default.fileExists(atPath: legacyFile.path))
    let damagedDuringTransient = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains("damaged-") }
    #expect(damagedDuringTransient.isEmpty)

    // Subsequent save while transient failure persists must throw and must NOT delete legacy file.
    let extraRev = TestLibraryRevision(title: "后续修改", data: makeSampleAppData(seed: 9))
    await #expect(throws: AppFailure.self) {
        _ = try await crashedStore.saveRevision(extraRev)
    }
    #expect(FileManager.default.fileExists(atPath: legacyFile.path))

    // Once transient I/O recovers, even the SAME store instance retries migration cleanly without losing legacy records.
    tracker.setWriteFailure(nil)
    let savedAfterRecovery = try await crashedStore.saveRevision(extraRev)
    #expect(savedAfterRecovery.issue == nil)
    #expect(savedAfterRecovery.index.revisions.map(\.id) == [extraRev.id, rev.id])
    #expect(savedAfterRecovery.index.conversations.map(\.id) == [conv.id])
    #expect(!FileManager.default.fileExists(atPath: legacyFile.path))
}

@Test func corruptIndexAndLegacyArchivePreserveDamagedCopyAndKeepIssueUntilAcknowledged() async throws {
    let dir1 = try makeTempDir("corrupt-index")
    defer { try? FileManager.default.removeItem(at: dir1) }
    let lib1 = dir1.appendingPathComponent("library.json")
    let store1 = TestHistoryStore(libraryFile: lib1)
    let historyDir1 = await store1.historyDirectory
    try FileManager.default.createDirectory(at: historyDir1, withIntermediateDirectories: true)
    try Data("{broken index".utf8).write(to: await store1.indexFile)

    // Cold-start save before opening History must back up corrupt index and preserve issue across writes.
    let savedResult = try await store1.saveRevision(TestLibraryRevision(title: "新记录", data: makeSampleAppData()))
    #expect(savedResult.index.revisions.count == 1)
    #expect(savedResult.issue != nil)
    let damagedIndexFiles = try FileManager.default.contentsOfDirectory(atPath: historyDir1.path).filter { $0.contains("damaged-") }
    #expect(damagedIndexFiles.count == 1)

    // Issue stays visible on subsequent saves until explicitly acknowledged.
    let secondSave = try await store1.saveConversation(makeConversation(index: 1))
    #expect(secondSave.issue != nil)
    await store1.acknowledgeIssue()
    let afterAck = await store1.loadIndexIfNeeded()
    #expect(afterAck.issue == nil)

    // When damaged-file backup copy fails, original corrupt legacy file must NOT be deleted or overwritten.
    let dir2 = try makeTempDir("corrupt-legacy-copy-fail")
    defer { try? FileManager.default.removeItem(at: dir2) }
    let lib2 = dir2.appendingPathComponent("library.json")
    let legacy2 = lib2.appendingPathExtension("history.json")
    try Data("{broken legacy".utf8).write(to: legacy2)
    let tracker2 = ArchiveIOTracker()
    tracker2.setCopyFailure { _, _ in true }
    let store2 = TestHistoryStore(libraryFile: lib2, io: tracker2.makeIO())

    let failedBackupResult = await store2.loadIndexIfNeeded()
    #expect(!failedBackupResult.didLoad)
    #expect(failedBackupResult.issue != nil)
    #expect(FileManager.default.fileExists(atPath: legacy2.path))
    await #expect(throws: AppFailure.self) {
        _ = try await store2.saveRevision(TestLibraryRevision(title: "不应删除旧文件", data: makeSampleAppData()))
    }
    #expect(FileManager.default.fileExists(atPath: legacy2.path))

    // Once copy succeeds, backup is created and new saves succeed while preserving the warning issue.
    tracker2.setCopyFailure(nil)
    let recoveredSave = try await store2.saveRevision(TestLibraryRevision(title: "备份后新记录", data: makeSampleAppData()))
    #expect(recoveredSave.didLoad)
    #expect(recoveredSave.issue != nil)
    #expect(recoveredSave.index.revisions.count == 1)
    let damagedLegacyFiles = try FileManager.default.contentsOfDirectory(atPath: dir2.path).filter { $0.contains("damaged-") }
    #expect(damagedLegacyFiles.count == 1)
    #expect(!FileManager.default.fileExists(atPath: legacy2.path))
}

@Test func siblingLibrariesInSameDirectoryUseIsolatedHistoryDirectories() async throws {
    let dir = try makeTempDir("isolated-history-dirs")
    defer { try? FileManager.default.removeItem(at: dir) }
    let libA = dir.appendingPathComponent("library-a.json")
    let libB = dir.appendingPathComponent("library-b.json")
    let storeA = TestHistoryStore(libraryFile: libA)
    let storeB = TestHistoryStore(libraryFile: libB)

    let histDirA = await storeA.historyDirectory
    let histDirB = await storeB.historyDirectory
    #expect(histDirA != histDirB)
    #expect(histDirA.lastPathComponent == "library-a.json.history")
    #expect(histDirB.lastPathComponent == "library-b.json.history")

    let revA = TestLibraryRevision(title: "A 记录", data: makeSampleAppData(seed: 1))
    let revB = TestLibraryRevision(title: "B 记录", data: makeSampleAppData(seed: 2))
    _ = try await storeA.saveRevision(revA)
    _ = try await storeB.saveRevision(revB)

    let loadedA = await TestHistoryStore(libraryFile: libA).loadIndexIfNeeded()
    let loadedB = await TestHistoryStore(libraryFile: libB).loadIndexIfNeeded()
    #expect(loadedA.index.revisions.map(\.id) == [revA.id])
    #expect(loadedB.index.revisions.map(\.id) == [revB.id])
}

@Test func missingOrCorruptSingleRecordDoesNotBlockOtherRecords() async throws {
    let dir = try makeTempDir("corrupt-record")
    defer { try? FileManager.default.removeItem(at: dir) }
    let libraryFile = dir.appendingPathComponent("library.json")
    let store = TestHistoryStore(libraryFile: libraryFile)

    let revGood = TestLibraryRevision(title: "正常记录", data: makeSampleAppData(seed: 1))
    let revMissing = TestLibraryRevision(title: "缺失记录", data: makeSampleAppData(seed: 2))
    let revCorrupt = TestLibraryRevision(title: "损坏记录", data: makeSampleAppData(seed: 3))
    _ = try await store.saveRevision(revGood)
    _ = try await store.saveRevision(revMissing)
    _ = try await store.saveRevision(revCorrupt)

    try FileManager.default.removeItem(at: await store.revisionFile(for: revMissing.id))
    try Data("{corrupt".utf8).write(to: await store.revisionFile(for: revCorrupt.id))

    await #expect(throws: AppFailure.self) {
        _ = try await store.loadRevision(id: revMissing.id)
    }
    await #expect(throws: AppFailure.self) {
        _ = try await store.loadRevision(id: revCorrupt.id)
    }
    let loadedGood = try await store.loadRevision(id: revGood.id)
    #expect(loadedGood.id == revGood.id)
    #expect(loadedGood.data == revGood.data)
}

@Test func editingAtThirtyRevisionCapWritesOnlyOneRecordAndIndexAndEvictsOldest() async throws {
    let dir = try makeTempDir("write-amp-revisions")
    defer { try? FileManager.default.removeItem(at: dir) }
    let libraryFile = dir.appendingPathComponent("library.json")
    let tracker = ArchiveIOTracker()
    let store = TestHistoryStore(libraryFile: libraryFile, io: tracker.makeIO())

    var revisionIDs: [UUID] = []
    for i in 0..<30 {
        let rev = TestLibraryRevision(title: "版本-\(i)", data: makeSampleAppData(seed: i))
        revisionIDs.append(rev.id)
        _ = try await store.saveRevision(rev)
    }
    for i in 0..<20 {
        _ = try await store.saveConversation(makeConversation(index: i))
    }

    let oldestRevisionID = revisionIDs[0]
    let oldestRevisionURL = await store.revisionFile(for: oldestRevisionID)
    #expect(FileManager.default.fileExists(atPath: oldestRevisionURL.path))

    tracker.reset()
    let newRevision = TestLibraryRevision(title: "版本-30", data: makeSampleAppData(seed: 30))
    let updatedIndex = try await store.saveRevision(newRevision).index

    let expectedNewURL = await store.revisionFile(for: newRevision.id)
    let indexURL = await store.indexFile
    #expect(updatedIndex.revisions.count == 30)
    #expect(updatedIndex.revisions.first?.id == newRevision.id)
    #expect(!updatedIndex.revisions.contains(where: { $0.id == oldestRevisionID }))
    // Regression assertion: ONLY the 1 new revision file and index.json may be written.
    #expect(tracker.writes.map(\.url) == [expectedNewURL, indexURL])
    // The evicted 31st revision file must be deleted from disk.
    #expect(tracker.removals == [oldestRevisionURL])
    #expect(!FileManager.default.fileExists(atPath: oldestRevisionURL.path))
}

@Test func saveConversationWritesOnlyOneConversationAndIndexWithoutTouchingRevisions() async throws {
    let dir = try makeTempDir("write-amp-conversations")
    defer { try? FileManager.default.removeItem(at: dir) }
    let libraryFile = dir.appendingPathComponent("library.json")
    let tracker = ArchiveIOTracker()
    let store = TestHistoryStore(libraryFile: libraryFile, io: tracker.makeIO())

    for i in 0..<30 {
        _ = try await store.saveRevision(TestLibraryRevision(title: "版本-\(i)", data: makeSampleAppData(seed: i)))
    }
    var conversationIDs: [UUID] = []
    for i in 0..<20 {
        let conv = makeConversation(index: i)
        conversationIDs.append(conv.id)
        _ = try await store.saveConversation(conv)
    }

    let oldestConversationID = conversationIDs[0]
    let oldestConversationURL = await store.conversationFile(for: oldestConversationID)
    #expect(FileManager.default.fileExists(atPath: oldestConversationURL.path))

    tracker.reset()
    let newConversation = makeConversation(index: 20)
    let updatedIndex = try await store.saveConversation(newConversation).index

    let expectedNewURL = await store.conversationFile(for: newConversation.id)
    let indexURL = await store.indexFile
    #expect(updatedIndex.conversations.count == 20)
    #expect(updatedIndex.conversations.first?.id == newConversation.id)
    #expect(!updatedIndex.conversations.contains(where: { $0.id == oldestConversationID }))
    // Regression assertion: ONLY the 1 new conversation file and index.json may be written.
    #expect(tracker.writes.map(\.url) == [expectedNewURL, indexURL])
    #expect(tracker.removals == [oldestConversationURL])
    #expect(!FileManager.default.fileExists(atPath: oldestConversationURL.path))
}

@Test func conversationSnapshotKeySkipsUnchangedWritesAndDetectsMutations() {
    let id = UUID()
    let msg1 = ChatMessage(role: "user", content: "调整周三高数课")
    let table1 = Timetable(name: "导入课表")

    let keyA = ConversationSnapshotKey(id: id, messages: [msg1], modelHistory: [msg1], importing: false, importTable: nil)
    let keyB = ConversationSnapshotKey(id: id, messages: [msg1], modelHistory: [msg1], importing: false, importTable: nil)
    #expect(keyA == keyB)

    let msg2 = ChatMessage(role: "assistant", content: "已调整")
    let keyWithReply = ConversationSnapshotKey(id: id, messages: [msg1, msg2], modelHistory: [msg1, msg2], importing: false, importTable: nil)
    #expect(keyA != keyWithReply)

    let keyWithImportTable = ConversationSnapshotKey(id: id, messages: [msg1], modelHistory: [msg1], importing: true, importTable: table1)
    #expect(keyA != keyWithImportTable)

    let toolCall = ChatToolCall(id: "call_1", type: "function", function: .init(name: "get_schedule_dates", arguments: "{}"))
    let msgWithToolCall = ChatMessage(id: msg1.id, role: "assistant", content: "", toolCalls: [toolCall])
    let msgWithDifferentToolCall = ChatMessage(id: msg1.id, role: "assistant", content: "", toolCalls: [
        ChatToolCall(id: "call_2", type: "function", function: .init(name: "get_schedule_dates", arguments: "{\"week\":2}"))
    ])
    let keyToolA = ConversationSnapshotKey(id: id, messages: [msg1], modelHistory: [msgWithToolCall], importing: false, importTable: nil)
    let keyToolB = ConversationSnapshotKey(id: id, messages: [msg1], modelHistory: [msgWithDifferentToolCall], importing: false, importTable: nil)
    #expect(keyToolA != keyToolB)
}

@Test func benchmarkIndexedPerRecordArchiveAchievesOverTenXWriteByteReduction() async throws {
    let dir = try makeTempDir("archive-benchmark")
    defer { try? FileManager.default.removeItem(at: dir) }

    // Dataset: 4 timetables of 50 courses, 30 revisions, and 20 conversations of ~20 KB.
    let baseData = makeSampleAppData(timetableCount: 4, coursesPerTable: 50, seed: 0)
    let revisions = (0..<30).map { i in
        TestLibraryRevision(
            id: UUID(),
            date: Date(timeIntervalSince1970: 1_788_220_800 + Double(i * 60)),
            title: "课表调整-\(i)",
            data: makeSampleAppData(timetableCount: 4, coursesPerTable: 50, seed: i)
        )
    }
    let conversations = (0..<20).map { i in makeConversation(index: i, approximateBytes: 20_000) }
    let monolithicArchive = TestLegacyArchive(conversations: conversations, revisions: revisions)

    // Seed monolithic baseline files
    let monolithicLibFile = dir.appendingPathComponent("mono-library.json")
    let monolithicHistoryFile = monolithicLibFile.appendingPathExtension("history.json")
    let encoder = JSONCoding.compactEncoder()
    let decoder = JSONCoding.decoder()
    try encoder.encode(baseData).write(to: monolithicLibFile)
    try encoder.encode(monolithicArchive).write(to: monolithicHistoryFile)

    // Seed indexed store files via migration
    let indexedDir = dir.appendingPathComponent("indexed", isDirectory: true)
    try FileManager.default.createDirectory(at: indexedDir, withIntermediateDirectories: true)
    let indexedLibFile = indexedDir.appendingPathComponent("library.json")
    try encoder.encode(baseData).write(to: indexedLibFile)
    try encoder.encode(monolithicArchive).write(to: indexedLibFile.appendingPathExtension("history.json"))
    let warmStore = TestHistoryStore(libraryFile: indexedLibFile)
    _ = await warmStore.loadIndexIfNeeded()

    let clock = ContinuousClock()

    // 1. Cold launch comparison
    var monoColdBytes = 0
    let monoColdDuration = try clock.measure {
        let libBytes = try Data(contentsOf: monolithicLibFile)
        _ = try decoder.decode(AppData.self, from: libBytes)
        let histBytes = try Data(contentsOf: monolithicHistoryFile)
        _ = try decoder.decode(TestLegacyArchive.self, from: histBytes)
        monoColdBytes = libBytes.count + histBytes.count
    }

    let coldTracker = ArchiveIOTracker()
    var indexedColdBytes = 0
    let indexedColdDuration = try clock.measure {
        let libBytes = try Data(contentsOf: indexedLibFile)
        _ = try decoder.decode(AppData.self, from: libBytes)
        _ = TestHistoryStore(libraryFile: indexedLibFile, io: coldTracker.makeIO())
        indexedColdBytes = libBytes.count
    }
    #expect(coldTracker.reads.isEmpty)

    // 2. Timetable edit comparison
    let nextRevision = TestLibraryRevision(title: "新增一门课", data: baseData)
    var monoEditArchiveBytes = 0
    let monoEditDuration = try clock.measure {
        var nextArchive = monolithicArchive
        nextArchive.revisions.insert(nextRevision, at: 0)
        nextArchive.revisions = Array(nextArchive.revisions.prefix(30))
        let bytes = try encoder.encode(nextArchive)
        try bytes.write(to: monolithicHistoryFile, options: [.atomic])
        monoEditArchiveBytes = bytes.count
    }

    let editTracker = ArchiveIOTracker()
    let indexedStore = TestHistoryStore(libraryFile: indexedLibFile, io: editTracker.makeIO())
    _ = await indexedStore.loadIndexIfNeeded()
    editTracker.reset()
    let indexedEditDuration = try await clock.measure {
        _ = try await indexedStore.saveRevision(nextRevision)
    }
    let indexedEditArchiveBytes = editTracker.totalBytesWritten

    // 3. AI chat turn save comparison
    let nextConversation = makeConversation(index: 99, approximateBytes: 20_000)
    var monoTurnArchiveBytes = 0
    let monoTurnDuration = try clock.measure {
        var nextArchive = monolithicArchive
        nextArchive.conversations.insert(nextConversation, at: 0)
        nextArchive.conversations = Array(nextArchive.conversations.prefix(20))
        let bytes = try encoder.encode(nextArchive)
        try bytes.write(to: monolithicHistoryFile, options: [.atomic])
        monoTurnArchiveBytes = bytes.count
    }

    editTracker.reset()
    let indexedTurnDuration = try await clock.measure {
        _ = try await indexedStore.saveConversation(nextConversation)
    }
    let indexedTurnArchiveBytes = editTracker.totalBytesWritten

    let editReduction = Double(monoEditArchiveBytes) / Double(max(1, indexedEditArchiveBytes))
    let turnReduction = Double(monoTurnArchiveBytes) / Double(max(1, indexedTurnArchiveBytes))

    print("BENCHMARK Cold launch: mono=\(monoColdBytes)B (\(monoColdDuration)) vs indexed=\(indexedColdBytes)B (\(indexedColdDuration)), archive decoded on launch=0B")
    print("BENCHMARK Timetable edit archive writes: mono=\(monoEditArchiveBytes)B (\(monoEditDuration)) vs indexed=\(indexedEditArchiveBytes)B (\(indexedEditDuration)) — \(String(format: "%.1fx", editReduction)) drop")
    print("BENCHMARK AI turn archive writes: mono=\(monoTurnArchiveBytes)B (\(monoTurnDuration)) vs indexed=\(indexedTurnArchiveBytes)B (\(indexedTurnDuration)) — \(String(format: "%.1fx", turnReduction)) drop")

    #expect(editReduction >= 10.0)
    #expect(turnReduction >= 10.0)
    #expect(indexedColdBytes < monoColdBytes)
}
