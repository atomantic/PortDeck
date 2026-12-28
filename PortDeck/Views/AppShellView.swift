import SwiftData
import SwiftUI

struct AppShellView: View {
    @Environment(AppState.self) private var appState

    @Environment(\.scenePhase) private var phase
    @State private var draft: SharedDraft?
    @State private var shownDraftIDs: Set<UUID> = []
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
            Task { await reviewSharedDrafts() }
        }) { item in
            SharedDraftView(draft: item) {
                draft = nil
            }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            shownDraftIDs = SharedDraftQueue.seed(presenting: draft)
            await reviewSharedDrafts()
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
        guard phase == .active, appState.persistsDrafts, draft == nil, appState.postPracticeReminderDestination == nil else { return }
        do {
            let pending = try await SharedDraftStore.live.pending()
            guard !Task.isCancelled, phase == .active, draft == nil, appState.postPracticeReminderDestination == nil else { return }
            guard let next = SharedDraftQueue.next(in: pending, excluding: shownDraftIDs) else { return }
            shownDraftIDs.insert(next.id)
            draft = next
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

/// Picks the draft to present next: the oldest pending draft not yet shown in this activation.
enum SharedDraftQueue {
    /// A new activation forgets earlier postponements, but a draft still on screen counts as shown.
    static func seed(presenting current: SharedDraft?) -> Set<UUID> {
        Set(current.map { [$0.id] } ?? [])
    }

    static func next(in pending: [SharedDraft], excluding shown: Set<UUID>) -> SharedDraft? {
        pending.filter { !shown.contains($0.id) }.min { $0.created < $1.created }
    }
}
