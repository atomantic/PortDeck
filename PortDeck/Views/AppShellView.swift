import SwiftData
import SwiftUI

struct AppShellView: View {
    @Environment(AppState.self) private var appState

    @Environment(\.scenePhase) private var phase
    @State private var draft: SharedDraft?
    @State private var advance = false
    @State private var draftError: String?

    var body: some View {
        @Bindable var appState = appState
        ZStack {
            Color.portCanvas.ignoresSafeArea()
            TabView(selection: $appState.selectedTab) {
                FleetView()
                    .tabItem { Label("Fleet", systemImage: "point.3.connected.trianglepath.dotted") }
                    .tag(AppTab.fleet)

                CaptureView()
                    .tabItem { Label("Capture", systemImage: "waveform.and.mic") }
                    .tag(AppTab.capture)

                TasksView()
                    .tabItem { Label("Tasks", systemImage: "checklist") }
                    .tag(AppTab.tasks)

                ActionsView()
                    .tabItem { Label("Actions", systemImage: "square.grid.2x2") }
                    .tag(AppTab.actions)

                SettingsView()
                    .tabItem { Label("Settings", systemImage: "gearshape") }
                    .tag(AppTab.settings)
            }
            .tint(.portAccent)
            .background(Color.portCanvas.ignoresSafeArea())
            .toolbarBackground(Color.portCanvas, for: .tabBar)
            .toolbarBackground(.visible, for: .tabBar)
        }
        .sheet(item: $appState.postPracticeReminderDestination) { destination in
            PracticeReminderSheet(destination: destination)
        }
        .sheet(item: $draft, onDismiss: {
            if advance {
                advance = false
                Task { await reviewSharedDrafts() }
            }
        }) { item in
            SharedDraftView(draft: item) {
                advance = true
                draft = nil
            }
        }
        .task(id: phase) {
            if phase == .active { await reviewSharedDrafts() }
        }
        .onChange(of: phase) { _, newPhase in
            if newPhase == .active { appState.followTodayForDailyLogCapture() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in
            appState.followTodayForDailyLogCapture()
        }
        .alert("Shared drafts", isPresented: Binding(
            get: { draftError != nil }, set: { if !$0 { draftError = nil } }
        )) {
            Button("OK") { draftError = nil }
        } message: { Text(draftError ?? "") }
    }

    private func reviewSharedDrafts() async {
        guard !appState.isOfflineDemo, draft == nil, appState.postPracticeReminderDestination == nil,
              !ProcessInfo.processInfo.arguments.contains("-UseInMemoryStore") else { return }
        do {
            let pending = try await SharedDraftStore.live.pending()
            guard !Task.isCancelled, draft == nil, appState.postPracticeReminderDestination == nil else { return }
            draft = pending.first
        } catch {
            draftError = error.localizedDescription
        }
    }
}

private struct PracticeReminderSheet: View {
    let destination: PostPracticeReminderDestination
    @Query private var instances: [PortOSInstance]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let instance = instances.first(where: { $0.localID == destination.profileID }) {
                    PostPracticeView(instance: instance).id(instance.route)
                } else {
                    ContentUnavailableView("Profile unavailable", systemImage: "exclamationmark.triangle",
                                           description: Text("\(destination.profileName) is no longer in Fleet."))
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
