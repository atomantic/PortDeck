import SwiftData
import SwiftUI

struct FleetView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @Query(sort: \PortOSInstance.addedAt) private var instances: [PortOSInstance]

    @State private var showingAddInstance = false
    @State private var showingDemo = false
    @State private var fleetRefresh = FleetRefresh()
    @State private var isRefreshing = false
    @State private var refreshError: String?
    @State private var foregroundRefresh = FleetForegroundRefresh()
    @State private var refreshAgain = false

    private var orderedInstances: [PortOSInstance] {
        instances.sorted {
            let firstSelected = $0.localID == appState.selectedInstanceID
            let secondSelected = $1.localID == appState.selectedInstanceID
            if firstSelected != secondSelected { return firstSelected }
            return $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    private var onlineCount: Int { instances.filter { $0.connectionState == .online }.count }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 16) {
                    fleetHeader

                    if let syncError = appState.fleetSyncError {
                        InlineMessage(text: syncError, kind: .error)
                    }

                    if let refreshError {
                        InlineMessage(text: refreshError, kind: .error)
                    }

                    if instances.isEmpty {
                        emptyState
                    } else {
                        ForEach(orderedInstances) { instance in
                            HStack(spacing: 8) {
                                NavigationLink {
                                    InstanceDetailView(instance: instance)
                                } label: {
                                    InstanceCard(
                                        instance: instance,
                                        isActive: instance.localID == appState.selectedInstanceID,
                                        isChecking: fleetRefresh.checking.contains(instance.localID)
                                    )
                                }
                                .buttonStyle(.plain)

                                if instance.localID != appState.selectedInstanceID {
                                    Button {
                                        appState.select(instance)
                                    } label: {
                                        Image(systemName: "scope")
                                            .font(.headline)
                                            .frame(width: 44, height: 44)
                                            .background(Color.portPanel, in: Circle())
                                    }
                                    .accessibilityLabel("Use \(instance.displayName) for captures")
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .background(Color.portCanvas)
            .navigationTitle("PortOS Fleet")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if isRefreshing { ProgressView().controlSize(.small) }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !instances.isEmpty {
                        Button { Task { await refreshAll() } } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .disabled(isRefreshing)
                        .accessibilityLabel("Refresh fleet")
                    }
                    Button { showingAddInstance = true } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add PortOS instance")
                }
            }
            .sheet(isPresented: $showingAddInstance) { AddInstanceView() }
            .fullScreenCover(isPresented: $showingDemo) { OfflineDemoView() }
            .refreshable { await Task { await refreshAll() }.value }
            .task {
                await appState.syncFleetIfEnabled(modelContext: modelContext)
                if appState.selectedInstanceID == nil, let first = instances.first { appState.select(first) }
                if !instances.isEmpty { await refreshAll() }
            }
            .onChange(of: scenePhase) { _, phase in
                foregroundRefresh.scenePhaseChanged(to: phase)
                requestForegroundRefreshIfNeeded()
            }
            .onChange(of: appState.selectedTab) { _, _ in
                requestForegroundRefreshIfNeeded()
            }
        }
    }

    private var fleetHeader: some View {
        PortPanel {
            HStack(alignment: .top, spacing: 16) {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(LinearGradient(colors: [.portAccent, .portViolet], startPoint: .topLeading, endPoint: .bottomTrailing))
                    Image(systemName: "point.3.connected.trianglepath.dotted")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 52, height: 52)

                VStack(alignment: .leading, spacing: 5) {
                    Text("Your fleet, one deck")
                        .font(.headline)
                    Text(instances.isEmpty
                         ? "Connect your first PortOS host to begin."
                         : "\(onlineCount) of \(instances.count) instances online")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
        .padding(.top, 8)
    }

    private var emptyState: some View {
        PortPanel {
            VStack(spacing: 18) {
                Image(systemName: "server.rack")
                    .font(.system(size: 44, weight: .light))
                    .foregroundStyle(Color.portAccent)
                VStack(spacing: 7) {
                    Text("Connect PortOS")
                        .font(.title3.weight(.bold))
                    Text("Connect using a reachable PortOS endpoint or pair a private Tailcat connection.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                VStack(spacing: 10) {
                    Button("Add an instance") { showingAddInstance = true }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    Button("Explore Demo") { showingDemo = true }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 18)
        }
    }

    private func requestForegroundRefreshIfNeeded() {
        guard foregroundRefresh.takeRefreshIfFleetSelected(appState.selectedTab == .fleet) else { return }
        Task { await refreshAfterForeground() }
    }

    /// Apply iCloud-delivered profile changes before checking servers, so a
    /// refresh never saves a stale copy of a profile over a newer one.
    @MainActor
    private func refreshAfterForeground() async {
        await appState.syncFleetIfEnabled(modelContext: modelContext)
        if !instances.isEmpty { await refreshAll() }
    }

    /// A request made while a check is running is queued and runs once more,
    /// so profiles synced during that check are still checked.
    @MainActor
    private func refreshAll() async {
        guard !isRefreshing else {
            refreshAgain = true
            return
        }
        isRefreshing = true
        defer { isRefreshing = false }

        repeat {
            refreshAgain = false
            refreshError = nil
            await fleetRefresh.run(instances, api: appState.api, credentials: appState.credentials)
            do { try modelContext.save() }
            catch { refreshError = "Fleet status could not be saved: \(error.localizedDescription)" }
        } while refreshAgain
    }
}

/// A self-contained experience for prospective users and App Review.
///
/// It deliberately uses in-memory data and a simulated transport, so it never
/// needs a PortOS host, an account, a password, Keychain, or iCloud access.
@MainActor
struct OfflineDemoView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var demoState: AppState
    private let modelContainer: ModelContainer

    init() {
        do {
            let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
            let container = try ModelContainer(for: PortOSInstance.self, configurations: configuration)
            try DemoData.seed(modelContext: container.mainContext)

            let suiteName = "net.shadowpuppet.PortDeck.review-demo"
            let defaults = UserDefaults(suiteName: suiteName) ?? .standard
            defaults.removePersistentDomain(forName: suiteName)
            let state = AppState(
                api: PortOSAPIClient(transport: DemoHTTPTransport()),
                credentials: DemoCredentialStore(),
                fleetSyncStore: DemoFleetSyncStore(),
                defaults: defaults,
                isOfflineDemo: true
            )
            state.selectedInstanceID = DemoData.primaryInstanceID

            modelContainer = container
            _demoState = State(initialValue: state)
        } catch {
            fatalError("Unable to create PortOS demo: \(error.localizedDescription)")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Offline Demo", systemImage: "sparkles")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }
                    .font(.subheadline.weight(.semibold))
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color.portPanel)

            Divider()

            AppShellView()
                .environment(demoState)
                .modelContainer(modelContainer)
        }
        .background(Color.portCanvas.ignoresSafeArea())
    }
}

private struct InstanceCard: View {
    let instance: PortOSInstance
    let isActive: Bool
    let isChecking: Bool

    var body: some View {
        PortPanel {
            VStack(alignment: .leading, spacing: 13) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 7) {
                            Text(instance.displayName)
                                .font(.headline)
                                .foregroundStyle(.primary)
                            if isActive {
                                Text("ACTIVE")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(Color.portAccent)
                            }
                        }
                        Text(instance.usesTailcat ? "Private Tailcat connection" : (instance.baseURL?.host ?? instance.baseURLString))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.tertiary)
                }
                HStack {
                    InstanceStatusBadge(state: isChecking ? .checking : instance.connectionState)
                    Spacer()
                    if let version = instance.version {
                        Text("v\(version)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: instance.authRequired ? "lock.fill" : "lock.open")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(instance.authRequired ? "Password required" : "No password required")
                }
                if !isChecking, let lastError = instance.lastError, !lastError.isEmpty {
                    Text(lastError)
                        .font(.caption)
                        .foregroundStyle(Color.portOffline)
                        .lineLimit(2)
                }
            }
        }
    }
}
