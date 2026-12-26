import SwiftUI
import YIClassCore

@main struct YIClassApp: App {
    @State private var store = AppStore()
    @State private var launchSync = LaunchSyncCoordinator()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("theme.accent") private var accent = 0xFF637EEA
    @AppStorage("appearance") private var appearance = AppearanceMode.system.rawValue
    var body: some Scene {
        WindowGroup {
            Group {
                if store.loadFailed {
                    ContentUnavailableView {
                        Label("无法读取课表", systemImage: "externaldrive.badge.exclamationmark")
                    } description: {
                        Text("本地原文件已保留，可重试读取或恢复备份。")
                    } actions: {
                        Button("重新读取") { store.reloadIfNeeded() }.buttonStyle(.borderedProminent)
                        Button("恢复上次备份") { store.recoverBackup() }
                        ShareLink("导出原文件", item: store.damagedFile)
                    }
                } else { RootView() }
            }
            .task {
                #if DEBUG
                if CommandLine.arguments.contains("--ui-testing-demo") { return }
                #endif
                store.reloadIfNeeded()
                if launchSync.handleLaunchTask(loadFailed: store.loadFailed) == .initialLaunch {
                    store.syncWidgets(includeReminders: false)
                    await LessonReminderManager.shared.start(data: store.data)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                store.reloadIfNeeded()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                if !store.loadFailed { LessonReminderManager.shared.refresh(data: store.data) }
                if !store.loadFailed { LastLessonActivityManager.shared.refresh(data: store.data, agenda: store.agenda) }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    store.reloadIfNeeded()
                } else if phase == .inactive || phase == .background {
                    Task { @MainActor in
                        await flushStoreInBackground()
                    }
                }
                let mapped: AppScenePhase = switch phase {
                case .active: .active
                case .inactive: .inactive
                case .background: .background
                @unknown default: .inactive
                }
                if launchSync.handleScenePhaseChange(mapped, loadFailed: store.loadFailed) == .foregroundRefresh {
                    store.syncWidgets()
                }
            }
            .environment(store)
            .tint(Color(argb: UInt32(clamping: accent)))
            .preferredColorScheme((AppearanceMode(rawValue: appearance) ?? .system).colorScheme)
            .alert("操作未完成", isPresented: Binding(get: { store.error != nil }, set: { if !$0 { store.error = nil } })) {
                Button("好", role: .cancel) { store.error = nil }
            } message: { Text(store.error ?? "") }
        }
    }

    private final class BackgroundTaskToken: @unchecked Sendable {
        private let lock = NSLock()
        private var identifier: UIBackgroundTaskIdentifier = .invalid

        func set(_ id: UIBackgroundTaskIdentifier) {
            lock.lock()
            identifier = id
            lock.unlock()
        }

        func take() -> UIBackgroundTaskIdentifier {
            lock.lock()
            defer { lock.unlock() }
            let current = identifier
            identifier = .invalid
            return current
        }
    }

    @MainActor
    private func flushStoreInBackground() async {
        let token = BackgroundTaskToken()
        let taskID = UIApplication.shared.beginBackgroundTask(withName: "YIClass.StoreFlush") {
            let expiring = token.take()
            if expiring != .invalid {
                Task { @MainActor in
                    UIApplication.shared.endBackgroundTask(expiring)
                }
            }
        }
        token.set(taskID)
        await store.flush()
        let completed = token.take()
        if completed != .invalid {
            UIApplication.shared.endBackgroundTask(completed)
        }
    }
}

struct RootView: View {
    @Environment(AppStore.self) private var store
    @AppStorage("theme.accent") private var accent = 0xFF637EEA
    @State private var selected = 0
    @State private var assistantPresented = false

    var body: some View {
        NativeTabNavigation(selection: $selected, accent: Color(argb: UInt32(clamping: accent)),
                            openAssistant: { assistantPresented = true },
                            schedule: ScheduleView().environment(store),
                            todos: TodoView().environment(store),
                            settings: SettingsView().environment(store))
            // The system controller owns its children's safe areas and tab-bar
            // clearance. Do not reserve another custom navigation row.
            .ignoresSafeArea()
            .onOpenURL { url in
                if url.scheme == "yiclass" { selected = url.host == "todos" ? 3 : 0 }
            }
            .onReceive(NotificationCenter.default.publisher(for: .lessonReminderOpened)) { notification in
                selected = 0
                if let rawID = notification.userInfo?["tableID"] as? String, let id = UUID(uuidString: rawID),
                   store.data.timetables.contains(where: { $0.id == id }), id != store.table.id {
                    store.perform { try store.select(id) }
                }
            }
            .sheet(isPresented: $assistantPresented) {
                AssistantView()
                    .presentationDetents([.large])
                    .presentationDragIndicator(.hidden)
                    .presentationCornerRadius(32)
            }
    }
}
