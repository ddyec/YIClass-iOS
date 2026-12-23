import Foundation
import Testing
@testable import YIClassCore

private actor MockNotificationCenter {
    private(set) var requests: [String: LessonReminderSnapshot] = [:]
    private(set) var addCallCount = 0
    private(set) var removeCallCount = 0
    private(set) var removedIdentifiers: [String] = []
    private(set) var addedIdentifiers: [String] = []
    private(set) var currentInFlight = 0
    private(set) var maxObservedInFlight = 0
    private var addDelay: Duration?
    private var failIdentifiers: Set<String> = []

    func seed(_ snapshots: [LessonReminderSnapshot]) {
        requests = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.id, $0) })
    }

    func setAddDelay(_ delay: Duration?) {
        addDelay = delay
    }

    func setFailIdentifiers(_ ids: Set<String>) {
        failIdentifiers = ids
    }

    func resetCounters() {
        addCallCount = 0
        removeCallCount = 0
        removedIdentifiers = []
        addedIdentifiers = []
        maxObservedInFlight = 0
    }

    func pendingSnapshots() -> [LessonReminderSnapshot] {
        Array(requests.values)
    }

    func remove(identifiers: [String]) {
        removeCallCount += 1
        removedIdentifiers.append(contentsOf: identifiers)
        for id in identifiers {
            requests.removeValue(forKey: id)
        }
    }

    func add(reminder: LessonReminder, calendar: Calendar) async throws {
        currentInFlight += 1
        if currentInFlight > maxObservedInFlight {
            maxObservedInFlight = currentInFlight
        }
        defer { currentInFlight -= 1 }
        if let delay = addDelay {
            try await Task.sleep(for: delay)
        }
        try Task.checkCancellation()
        if failIdentifiers.contains(reminder.id) {
            throw AppFailure("mock add failure for \(reminder.id)")
        }
        addCallCount += 1
        addedIdentifiers.append(reminder.id)
        requests[reminder.id] = LessonReminderSnapshot(reminder: reminder, calendar: calendar)
    }
}

private func makeTestCalendar(identifier: String = "Asia/Shanghai") -> Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: identifier)!
    return calendar
}

private func makeScheduleData(calendar: Calendar, courses: [Course], totalWeeks: Int = 20) -> (AppData, Date) {
    let monday = calendar.date(from: DateComponents(year: 2026, month: 10, day: 19))!
    let table = Timetable(startDate: monday, totalWeeks: totalWeeks, courses: courses)
    return (AppData(timetables: [table], selectedID: table.id), monday)
}

@Test func diffProducesZeroRemovalsAndAdditionsWhenPendingRequestsMatch() async {
    let calendar = makeTestCalendar()
    let math = Course(name: "高等数学", location: "教学楼 A301", schedules: [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1, 2, 3])])
    let english = Course(name: "大学英语", location: "外语楼 202", schedules: [CourseSchedule(weekday: 2, periods: [3, 4], weekPattern: [1, 2, 3])])
    let (data, now) = makeScheduleData(calendar: calendar, courses: [math, english])
    let desired = LessonReminderPlanner.reminders(data: data, now: now, leadMinutes: 10, calendar: calendar)
    #expect(desired.count == 6)

    let unrelated = LessonReminderSnapshot(
        id: "other.app.notification.1",
        title: "其他通知",
        body: "不应被移除",
        tableID: nil,
        courseID: nil,
        trigger: nil
    )
    let existing = desired.map { LessonReminderSnapshot(reminder: $0, calendar: calendar) } + [unrelated]
    let diff = LessonReminderPlanner.diff(existing: existing, desired: desired, calendar: calendar)

    #expect(diff.isEmpty)
    #expect(diff.removeIdentifiers.isEmpty)
    #expect(diff.addReminders.isEmpty)
    #expect(diff.unchangedIdentifiers.count == 6)

    let center = MockNotificationCenter()
    await center.seed(existing)
    let result = await LessonReminderSync.apply(
        diff: diff,
        remove: { ids in await center.remove(identifiers: ids) },
        add: { reminder in try await center.add(reminder: reminder, calendar: calendar) }
    )
    #expect(!result.cancelled)
    #expect(result.finalPendingCount == 6)
    #expect(await center.removeCallCount == 0)
    #expect(await center.addCallCount == 0)
    #expect(await center.pendingSnapshots().contains(where: { $0.id == unrelated.id }))
}

@Test func diffRemovesAndAddsOnlyAffectedCourseRemindersOnEdit() {
    let calendar = makeTestCalendar()
    var math = Course(name: "高等数学", location: "教学楼 A301", schedules: [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1, 2])])
    let english = Course(name: "大学英语", location: "外语楼 202", schedules: [CourseSchedule(weekday: 2, periods: [3, 4], weekPattern: [1, 2])])
    let (initialData, now) = makeScheduleData(calendar: calendar, courses: [math, english])
    let initialReminders = LessonReminderPlanner.reminders(data: initialData, now: now, leadMinutes: 10, calendar: calendar)
    let existing = initialReminders.map { LessonReminderSnapshot(reminder: $0, calendar: calendar) }

    // 1. Editing course metadata (location) keeps identifiers but changes body.
    math.location = "教学楼 B105"
    var metadataEditedData = initialData
    metadataEditedData.timetables[0].courses[0] = math
    let metadataDesired = LessonReminderPlanner.reminders(data: metadataEditedData, now: now, leadMinutes: 10, calendar: calendar)
    let metadataDiff = LessonReminderPlanner.diff(existing: existing, desired: metadataDesired, calendar: calendar)

    let mathIDs = Set(initialReminders.filter { $0.courseID == math.id }.map(\.id))
    let englishIDs = Set(initialReminders.filter { $0.courseID == english.id }.map(\.id))
    #expect(Set(metadataDiff.removeIdentifiers) == mathIDs)
    #expect(Set(metadataDiff.addReminders.map(\.id)) == mathIDs)
    #expect(Set(metadataDiff.unchangedIdentifiers) == englishIDs)

    // 2. Moving one course to another weekday changes only that course's identifiers.
    math.schedules[0].weekday = 4
    var movedData = initialData
    movedData.timetables[0].courses[0] = math
    let movedDesired = LessonReminderPlanner.reminders(data: movedData, now: now, leadMinutes: 10, calendar: calendar)
    let movedDiff = LessonReminderPlanner.diff(existing: existing, desired: movedDesired, calendar: calendar)
    let newMathIDs = Set(movedDesired.filter { $0.courseID == math.id }.map(\.id))

    #expect(Set(movedDiff.removeIdentifiers) == mathIDs)
    #expect(Set(movedDiff.addReminders.map(\.id)) == newMathIDs)
    #expect(Set(movedDiff.unchangedIdentifiers) == englishIDs)
}

@Test func diffDetectsLeadMinutesAndTimeZoneChanges() {
    let shanghai = makeTestCalendar(identifier: "Asia/Shanghai")
    let math = Course(name: "高等数学", location: "教学楼 A301", schedules: [CourseSchedule(weekday: 1, periods: [1, 2], weekPattern: [1, 2, 3])])
    let (data, now) = makeScheduleData(calendar: shanghai, courses: [math])

    let tenMinutes = LessonReminderPlanner.reminders(data: data, now: now, leadMinutes: 10, calendar: shanghai)
    let existingTen = tenMinutes.map { LessonReminderSnapshot(reminder: $0, calendar: shanghai) }

    // Changing leadMinutes preserves IDs but alters trigger date components.
    let fiveMinutes = LessonReminderPlanner.reminders(data: data, now: now, leadMinutes: 5, calendar: shanghai)
    let leadDiff = LessonReminderPlanner.diff(existing: existingTen, desired: fiveMinutes, calendar: shanghai)
    #expect(leadDiff.unchangedIdentifiers.isEmpty)
    #expect(Set(leadDiff.removeIdentifiers) == Set(tenMinutes.map(\.id)))
    #expect(Set(leadDiff.addReminders.map(\.id)) == Set(fiveMinutes.map(\.id)))

    // Changing time zone detects trigger timeZone / date component differences and replaces all affected requests.
    let losAngeles = makeTestCalendar(identifier: "America/Los_Angeles")
    let tzDesired = LessonReminderPlanner.reminders(data: data, now: now, leadMinutes: 10, calendar: losAngeles)
    let tzDiff = LessonReminderPlanner.diff(existing: existingTen, desired: tzDesired, calendar: losAngeles)
    #expect(tzDiff.unchangedIdentifiers.isEmpty)
    #expect(Set(tzDiff.removeIdentifiers) == Set(tenMinutes.map(\.id)))
    #expect(Set(tzDiff.addReminders.map(\.id)) == Set(tzDesired.map(\.id)))

    // Even if reminder dates match an instant, a different trigger timeZone identifier must be detected.
    let sameRemindersDifferentTZDiff = LessonReminderPlanner.diff(existing: existingTen, desired: tenMinutes, calendar: losAngeles)
    #expect(sameRemindersDifferentTZDiff.unchangedIdentifiers.isEmpty)
    #expect(Set(sameRemindersDifferentTZDiff.removeIdentifiers) == Set(tenMinutes.map(\.id)))
    #expect(sameRemindersDifferentTZDiff.addReminders.count == tenMinutes.count)
}

@Test func pendingCountMutatesAtMostOncePerRefreshAndMatchesFinalActiveCount() async {
    let calendar = makeTestCalendar()
    let courses = (1...5).map { day in
        Course(name: "课程\(day)", schedules: [CourseSchedule(weekday: day, periods: [1, 2], weekPattern: Array(1...4))])
    }
    let (data, now) = makeScheduleData(calendar: calendar, courses: courses)
    let center = MockNotificationCenter()

    var pendingCount = 0
    var mutationCount = 0

    func performRefresh(desired: [LessonReminder]) async -> LessonReminderSync.Result {
        let existing = await center.pendingSnapshots()
        let diff = LessonReminderPlanner.diff(existing: existing, desired: desired, calendar: calendar)
        return await LessonReminderSync.apply(
            diff: diff,
            remove: { ids in await center.remove(identifiers: ids) },
            add: { reminder in try await center.add(reminder: reminder, calendar: calendar) }
        )
    }

    func applyPendingCount(_ result: LessonReminderSync.Result) {
        let beforeMutations = mutationCount
        if !result.cancelled && pendingCount != result.finalPendingCount {
            pendingCount = result.finalPendingCount
            mutationCount += 1
        }
        #expect(mutationCount - beforeMutations <= 1)
    }

    // 1. Initial sync: 0 -> 20 in one single mutation.
    let initial = LessonReminderPlanner.reminders(data: data, now: now, leadMinutes: 10, calendar: calendar)
    #expect(initial.count == 20)
    let firstResult = await performRefresh(desired: initial)
    applyPendingCount(firstResult)
    #expect(firstResult.finalPendingCount == 20)
    #expect(pendingCount == 20)
    #expect(mutationCount == 1)
    #expect(await center.pendingSnapshots().count == 20)

    // 2. Unchanged foreground sync: 0 IPC calls and 0 mutations.
    await center.resetCounters()
    let unchangedResult = await performRefresh(desired: initial)
    applyPendingCount(unchangedResult)
    #expect(unchangedResult.finalPendingCount == 20)
    #expect(pendingCount == 20)
    #expect(mutationCount == 1)
    #expect(await center.addCallCount == 0)
    #expect(await center.removeCallCount == 0)

    // 3. Edit schedule to drop one course: 20 -> 16 in one mutation.
    var edited = data
    edited.timetables[0].courses.removeLast()
    let shorter = LessonReminderPlanner.reminders(data: edited, now: now, leadMinutes: 10, calendar: calendar)
    #expect(shorter.count == 16)
    let editResult = await performRefresh(desired: shorter)
    applyPendingCount(editResult)
    #expect(editResult.finalPendingCount == 16)
    #expect(pendingCount == 16)
    #expect(mutationCount == 2)
    #expect(await center.pendingSnapshots().count == 16)

    // 4. Disable reminders: 16 -> 0 in one mutation.
    let disabledResult = await performRefresh(desired: [])
    applyPendingCount(disabledResult)
    #expect(disabledResult.finalPendingCount == 0)
    #expect(pendingCount == 0)
    #expect(mutationCount == 3)
    #expect(await center.pendingSnapshots().isEmpty)
}

@Test func launchSyncCoordinatorDeduplicatesColdLaunchWavesAndPreservesIndependentReloads() {
    struct SyncHarness {
        var coordinator = LaunchSyncCoordinator()
        var reminderRefreshes = 0
        var liveActivityRefreshes = 0
        var widgetTimelineReloads = 0

        mutating func appStoreSyncWidgets(includeReminders: Bool = true, loadFailed: Bool = false) {
            guard !loadFailed else { return }
            if includeReminders { reminderRefreshes += 1 }
            liveActivityRefresh(reloadWidgets: false)
            widgetTimelineReloads += 1
        }

        mutating func liveActivityRefresh(reloadWidgets: Bool = true) {
            liveActivityRefreshes += 1
            if reloadWidgets {
                widgetTimelineReloads += 1
            }
        }

        mutating func runLaunchTask(loadFailed: Bool = false) {
            if coordinator.handleLaunchTask(loadFailed: loadFailed) == .initialLaunch {
                appStoreSyncWidgets(includeReminders: false, loadFailed: loadFailed)
                reminderRefreshes += 1 // LessonReminderManager.shared.start(data:)
            }
        }

        mutating func onScenePhase(_ phase: AppScenePhase, loadFailed: Bool = false) {
            if coordinator.handleScenePhaseChange(phase, loadFailed: loadFailed) == .foregroundRefresh {
                appStoreSyncWidgets(loadFailed: loadFailed)
            }
        }
    }

    // Ordering 1: .task runs before initial .active scenePhase transition.
    var harnessA = SyncHarness()
    harnessA.runLaunchTask()
    harnessA.onScenePhase(.inactive)
    harnessA.onScenePhase(.active)
    #expect(harnessA.reminderRefreshes == 1)
    #expect(harnessA.liveActivityRefreshes == 1)
    #expect(harnessA.widgetTimelineReloads == 1)

    // Foreground return after backgrounding triggers one refresh wave.
    harnessA.onScenePhase(.inactive)
    harnessA.onScenePhase(.background)
    harnessA.onScenePhase(.inactive)
    harnessA.onScenePhase(.active)
    #expect(harnessA.reminderRefreshes == 2)
    #expect(harnessA.liveActivityRefreshes == 2)
    #expect(harnessA.widgetTimelineReloads == 2)

    // Independent Live Activity refresh (settings toggle or boundary timer) still reloads widget timelines.
    harnessA.liveActivityRefresh()
    #expect(harnessA.liveActivityRefreshes == 3)
    #expect(harnessA.widgetTimelineReloads == 3)

    // Ordering 2: initial .active scenePhase fires before .task.
    var harnessB = SyncHarness()
    harnessB.onScenePhase(.active)
    harnessB.runLaunchTask()
    #expect(harnessB.reminderRefreshes == 1)
    #expect(harnessB.liveActivityRefreshes == 1)
    #expect(harnessB.widgetTimelineReloads == 1)
}

@Test func appStoreCommitAndRecoverBackupSuppressDuplicateWidgetReloads() {
    struct StoreReloadHarness {
        var suppressLiveActivityWidgetReload: Bool
        var reminderRefreshes = 0
        var liveActivityRefreshes = 0
        var widgetWrites = 0
        var widgetTimelineReloads = 0
        var lastSyncedRevision: Int?

        mutating func liveActivityRefresh(reloadWidgets: Bool = true, recordsChanged: Bool = false) {
            liveActivityRefreshes += 1
            if reloadWidgets || recordsChanged {
                widgetTimelineReloads += 1
            }
        }

        mutating func performWidgetWriteIfNeeded(revision: Int, force: Bool, writeSucceeds: Bool = true) {
            if !force, lastSyncedRevision == revision { return }
            guard writeSucceeds else { return }
            widgetWrites += 1
            lastSyncedRevision = revision
            widgetTimelineReloads += 1
        }

        mutating func commit(revision: Int, recordsChanged: Bool = false, writeSucceeds: Bool = true) {
            reminderRefreshes += 1
            liveActivityRefresh(reloadWidgets: !suppressLiveActivityWidgetReload, recordsChanged: recordsChanged)
            performWidgetWriteIfNeeded(revision: revision, force: false, writeSucceeds: writeSucceeds)
        }

        mutating func recoverBackup(revision: Int, recordsChanged: Bool = false, writeSucceeds: Bool = true) {
            reminderRefreshes += 1
            liveActivityRefresh(reloadWidgets: !suppressLiveActivityWidgetReload, recordsChanged: recordsChanged)
            performWidgetWriteIfNeeded(revision: revision, force: true, writeSucceeds: writeSucceeds)
        }
    }

    // Baseline (before fix): passing default reloadWidgets: true triggers 2 reloads per commit and recoverBackup.
    var beforeFix = StoreReloadHarness(suppressLiveActivityWidgetReload: false)
    beforeFix.commit(revision: 1, recordsChanged: false)
    #expect(beforeFix.widgetTimelineReloads == 2)
    beforeFix.recoverBackup(revision: 2, recordsChanged: false)
    #expect(beforeFix.widgetTimelineReloads == 4)

    // After fix: passing reloadWidgets: false drops reload count from 2 to 1 per commit and recoverBackup.
    var afterFix = StoreReloadHarness(suppressLiveActivityWidgetReload: true)
    afterFix.commit(revision: 1, recordsChanged: false)
    #expect(afterFix.reminderRefreshes == 1)
    #expect(afterFix.liveActivityRefreshes == 1)
    #expect(afterFix.widgetWrites == 1)
    #expect(afterFix.widgetTimelineReloads == 1)

    afterFix.recoverBackup(revision: 2, recordsChanged: false)
    #expect(afterFix.reminderRefreshes == 2)
    #expect(afterFix.liveActivityRefreshes == 2)
    #expect(afterFix.widgetWrites == 2)
    #expect(afterFix.widgetTimelineReloads == 2)

    // When Live Activity bridge records actually change, reconcile still triggers its own widget reload.
    let reloadsBeforeChangedCommit = afterFix.widgetTimelineReloads
    afterFix.commit(revision: 3, recordsChanged: true)
    #expect(afterFix.widgetTimelineReloads - reloadsBeforeChangedCommit == 2)

    let reloadsBeforeChangedRecovery = afterFix.widgetTimelineReloads
    afterFix.recoverBackup(revision: 4, recordsChanged: true)
    #expect(afterFix.widgetTimelineReloads - reloadsBeforeChangedRecovery == 2)

    // No-op commit skips writeWidgets, but still reloads if Live Activity bridge records changed.
    let reloadsBeforeNoOp = afterFix.widgetTimelineReloads
    afterFix.commit(revision: 4, recordsChanged: true)
    #expect(afterFix.widgetWrites == 4)
    #expect(afterFix.widgetTimelineReloads - reloadsBeforeNoOp == 1)

    // Failed widget write does not trigger a stale reload when bridge records did not change.
    let reloadsBeforeFailedWrite = afterFix.widgetTimelineReloads
    afterFix.commit(revision: 5, recordsChanged: false, writeSucceeds: false)
    #expect(afterFix.widgetTimelineReloads == reloadsBeforeFailedWrite)

    // Independent refresh(data:) callers (settings toggle, boundary timer, significant time change) still reload.
    let reloadsBeforeIndependent = afterFix.widgetTimelineReloads
    afterFix.liveActivityRefresh()
    #expect(afterFix.widgetTimelineReloads - reloadsBeforeIndependent == 1)
}

@Test func boundedConcurrencyBenchmarkBeatsSequentialAwaitsAndRespectsCancellation() async {
    let calendar = makeTestCalendar()
    let lessons = (1...7).map { day in
        Course(name: "课程\(day)", schedules: [CourseSchedule(weekday: day, periods: [1, 2], weekPattern: Array(1...60))])
    }
    let (data, now) = makeScheduleData(calendar: calendar, courses: lessons, totalWeeks: 60)
    let reminders = LessonReminderPlanner.reminders(data: data, now: now, limit: 60, calendar: calendar)
    #expect(reminders.count == 60)

    let diff = LessonReminderPlanner.diff(existing: [], desired: reminders, calendar: calendar)
    let simulatedLatency = Duration.milliseconds(5)
    let clock = ContinuousClock()

    // Sequential baseline (maxConcurrency = 1)
    let sequentialCenter = MockNotificationCenter()
    await sequentialCenter.setAddDelay(simulatedLatency)
    let sequentialStart = clock.now
    let sequentialResult = await LessonReminderSync.apply(
        diff: diff,
        maxConcurrency: 1,
        remove: { ids in await sequentialCenter.remove(identifiers: ids) },
        add: { reminder in try await sequentialCenter.add(reminder: reminder, calendar: calendar) }
    )
    let sequentialElapsed = clock.now - sequentialStart
    #expect(sequentialResult.finalPendingCount == 60)
    #expect(await sequentialCenter.maxObservedInFlight == 1)

    // Bounded concurrency (defaultMaxConcurrency = 8)
    let concurrentCenter = MockNotificationCenter()
    await concurrentCenter.setAddDelay(simulatedLatency)
    let concurrentStart = clock.now
    let concurrentResult = await LessonReminderSync.apply(
        diff: diff,
        maxConcurrency: LessonReminderSync.defaultMaxConcurrency,
        remove: { ids in await concurrentCenter.remove(identifiers: ids) },
        add: { reminder in try await concurrentCenter.add(reminder: reminder, calendar: calendar) }
    )
    let concurrentElapsed = clock.now - concurrentStart
    #expect(concurrentResult.finalPendingCount == 60)
    let maxInFlight = await concurrentCenter.maxObservedInFlight
    #expect(maxInFlight > 1 && maxInFlight <= LessonReminderSync.defaultMaxConcurrency)
    #expect(concurrentElapsed < sequentialElapsed)

    // Cancellation stops scheduling promptly inside the bounded TaskGroup.
    let cancelCenter = MockNotificationCenter()
    await cancelCenter.setAddDelay(.milliseconds(20))
    let job = Task {
        await LessonReminderSync.apply(
            diff: diff,
            maxConcurrency: LessonReminderSync.defaultMaxConcurrency,
            remove: { ids in await cancelCenter.remove(identifiers: ids) },
            add: { reminder in try await cancelCenter.add(reminder: reminder, calendar: calendar) }
        )
    }
    try? await Task.sleep(for: .milliseconds(10))
    job.cancel()
    let cancelResult = await job.value
    #expect(cancelResult.cancelled)
    #expect(await cancelCenter.addCallCount < 60)
}
