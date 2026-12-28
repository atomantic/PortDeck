import SwiftData
import SwiftUI

struct InstanceDetailView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Bindable var instance: PortOSInstance

    @State private var topology: PortOSTopology?
    @State private var remoteDesktopStatus: RemoteDesktopStatus?
    @State private var remoteDesktopMessage: String?
    @State private var isStartingRemoteDesktop = false
    @State private var remoteDesktopDestination: RemoteDesktopDestination?
    @State private var refreshID = UUID()
    @State private var isRefreshing = false
    @State private var busyPeerID: String?
    @State private var message: String?
    /// Kept apart from `message`, which refresh clears, so warnings stay visible after the sheet closes.
    /// Keyed by peer ID so each peer's warning is cleared only by that peer's retry or removal.
    @State private var peerNotices: [String: String] = [:]
    @State private var isRemoving = false
    @State private var removalError: String?
    @State private var removalFailureCount = 0
    @State private var showingEdit = false
    @State private var showingAddPeer = false
    @State private var showingDeleteConfirmation = false
    @State private var peerToRemove: FederationPeer?
    @State private var peerToMirror: FederationPeer?

    private var companionTools: some View {
        PortPanel {
            VStack(alignment: .leading, spacing: 12) {
                NavigationLink {
                    ReviewHubView(instance: instance).id(instance.route)
                } label: {
                    toolLabel("Review Hub", icon: "tray.full")
                }
                Divider()
                NavigationLink {
                    PostPracticeView(instance: instance).id(instance.route)
                } label: {
                    toolLabel("POST practice", icon: "brain.head.profile")
                }
                Divider()
                NavigationLink {
                    MediaJobsView(instance: instance).id(instance.route)
                } label: {
                    toolLabel("Media jobs", icon: "film.stack")
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func toolLabel(_ title: String, icon: String) -> some View {
        HStack {
            Image(systemName: icon).frame(width: 26).foregroundStyle(Color.portAccent)
            Text(title).font(.headline)
            Spacer()
            Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.secondary)
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 16) {
                    identityHeader
                    if let removalError {
                        InlineMessage(text: removalError, kind: .error)
                            .accessibilityIdentifier("fleetRemovalError")
                            .id("fleetRemovalError")
                    }
                    if let bannerError = [message, isRefreshing ? nil : instance.lastError].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
                        InlineMessage(text: bannerError, kind: .error)
                    }
                    ForEach(peerNotices.keys.sorted(), id: \.self) { peerID in
                        if let text = peerNotices[peerID] { InlineMessage(text: text, kind: .error) }
                    }
                    companionTools
                    connectionPanel
                    remoteDesktopPanel
                    federationPanel
                    managementPanel
                }
                .padding(16)
            }
            .onChange(of: removalFailureCount) { _, _ in
                proxy.scrollTo("fleetRemovalError", anchor: .top)
            }
        }
        .background(Color.portCanvas)
        .navigationTitle(instance.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { refreshID = UUID() } label: {
                    if isRefreshing { ProgressView().controlSize(.small) }
                    else { Image(systemName: "arrow.clockwise") }
                }
                .disabled(isRefreshing)
                .accessibilityLabel("Refresh instance")
                Button { showingEdit = true } label: { Image(systemName: "slider.horizontal.3") }
                    .accessibilityLabel("Edit instance")
            }
        }
        .disabled(isRemoving)
        .sheet(isPresented: $showingEdit) {
            EditInstanceView(instance: instance) {
                topology = nil
                remoteDesktopStatus = nil
                remoteDesktopMessage = nil
                refreshID = UUID()
            }
        }
        .sheet(isPresented: $showingAddPeer) {
            AddFederationPeerView(instance: instance) { peerID, warning in
                if let warning { peerNotices[peerID] = warning }
                refreshID = UUID()
            }
        }
        .fullScreenCover(item: $remoteDesktopDestination) { destination in
            RemoteDesktopView(destination: destination)
        }
        .confirmationDialog(
            "Remove \(instance.displayName)?",
            isPresented: $showingDeleteConfirmation,
            titleVisibility: .visible
        ) {
            Button("Remove from this app", role: .destructive) { Task { await removeInstance() } }
        } message: {
            Text(instance.usesTailcat
                ? "This removes this device's Tailcat pairing and password. It does not revoke access on PortOS. Revoke the device or replace the server capability there if this phone was lost."
                : appState.iCloudSyncEnabled
                ? "This removes the connection and password from the fleet synced by this app. It does not change the PortOS server."
                : "This removes the local connection and its Keychain password. It does not change the PortOS server.")
        }
        .confirmationDialog(
            "Remove federation peer?",
            isPresented: Binding(
                get: { peerToRemove != nil },
                set: { if !$0 { peerToRemove = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let peer = peerToRemove {
                Button("Remove \(peer.name)", role: .destructive) {
                    Task { await remove(peer: peer) }
                }
            }
        } message: {
            Text("This changes the peer configuration on \(instance.displayName). It does not remove the other server from this app.")
        }
        .confirmationDialog(
            "Enable full mirror with \(peerToMirror?.name ?? "this peer")?",
            isPresented: Binding(
                get: { peerToMirror != nil },
                set: { if !$0 { peerToMirror = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let peer = peerToMirror {
                Button("Enable full mirror") {
                    Task { await setPeer(peer, fullSync: true) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This copies everything between \(instance.displayName) and \(peerToMirror?.name ?? "this peer"). It also lets \(peerToMirror?.name ?? "this peer")'s Chief of Staff tasks run on \(instance.displayName).")
        }
        .task(id: refreshID) { await refresh() }
    }

    private var identityHeader: some View {
        PortPanel {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(LinearGradient(colors: [.portAccent, .portViolet], startPoint: .topLeading, endPoint: .bottomTrailing))
                    Image(systemName: "server.rack")
                        .font(.title2)
                        .foregroundStyle(.white)
                }
                .frame(width: 58, height: 58)
                VStack(alignment: .leading, spacing: 5) {
                    Text(instance.remoteName.isEmpty ? instance.displayName : instance.remoteName)
                        .font(.title3.weight(.bold))
                    InstanceStatusBadge(state: isRefreshing ? .checking : instance.connectionState)
                }
                Spacer()
                if appState.selectedInstanceID == instance.localID {
                    Image(systemName: "scope")
                        .foregroundStyle(Color.portAccent)
                        .accessibilityLabel("Active target")
                }
            }
        }
    }

    private var connectionPanel: some View {
        PortPanel {
            VStack(alignment: .leading, spacing: 12) {
                Label("Connection", systemImage: "network")
                    .font(.headline)
                detailRow("Endpoint", instance.usesTailcat ? "Private Tailcat · port 5565" : instance.baseURLString, monospaced: true)
                detailRow("Host", instance.hostname.isEmpty ? "Unknown" : instance.hostname)
                detailRow("Version", instance.version.map { "v\($0)" } ?? "Unknown")
                detailRow("Authentication", instance.authRequired ? "Operator session · Keychain" : "No password set")
                if let id = instance.instanceID { detailRow("Instance ID", id, monospaced: true) }
                if let date = instance.lastReachableAt {
                    detailRow("Last reached", date.formatted(date: .abbreviated, time: .shortened))
                }
            }
        }
    }

    private var federationPanel: some View {
        PortPanel {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label("Federation", systemImage: "point.3.connected.trianglepath.dotted")
                        .font(.headline)
                    Spacer()
                    if let topology {
                        Text("\(topology.peers.count) peers")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button { showingAddPeer = true } label: { Image(systemName: "plus.circle.fill") }
                        .accessibilityLabel("Add federation peer")
                }
                switch FederationPanelState(topology: topology, isRefreshing: isRefreshing) {
                case .loading:
                    HStack { Spacer(); ProgressView(); Spacer() }
                        .padding(.vertical, 18)
                case .unavailable:
                    Text("Peers could not be loaded. Refresh to try again.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                case .peers(let peers):
                    ForEach(peers) { peer in
                        Divider()
                        PeerRow(
                            peer: peer,
                            isBusy: busyPeerID == peer.id,
                            onProbe: { Task { await run(.probe, peer: peer) } },
                            onSync: { Task { await run(.sync, peer: peer) } },
                            onConnect: { Task { await run(.connect, peer: peer) } },
                            onToggleEnabled: { Task { await setPeer(peer, enabled: !peer.enabled) } },
                            onToggleFullSync: {
                                if peer.fullSync == true {
                                    Task { await setPeer(peer, fullSync: false) }
                                } else {
                                    peerToMirror = peer
                                }
                            },
                            onRemove: { peerToRemove = peer }
                        )
                    }
                case .empty:
                    Text("No federation peers are configured on this PortOS instance.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 8)
                }
            }
        }
    }

    private var remoteDesktopPanel: some View {
        PortPanel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label("Remote Desktop", systemImage: "rectangle.connected.to.line.below")
                        .font(.headline)
                    Spacer()
                    if remoteDesktopStatus?.canOpen(usingTailcat: instance.usesTailcat) == true {
                        Label("Ready", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.portOnline)
                    }
                }

                if let remoteDesktopMessage {
                    Text(remoteDesktopMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else if let status = remoteDesktopStatus {
                    if !status.supported {
                        Text("Remote desktop is not supported on this PortOS host.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if instance.usesTailcat && status.tailcatIngressSupported != true {
                        Text("This PortOS version does not advertise remote desktop through Tailcat. Update PortOS to a version with Tailcat remote-desktop support, or use a direct connection for the viewer.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if status.available {
                        Text("View and control this machine through its PortOS connection. The separate VNC password is entered after the viewer opens.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if status.requiresPortOSAuth {
                        Text("Set an instance password in PortOS, save it in this connection, then refresh. Remote desktop sessions are disabled on passwordless instances.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if !status.configured {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("The VNC host service is not configured on this machine.")
                            Text(status.setupCommand)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    } else {
                        Text("Remote desktop is currently unavailable on this host. Make sure the VNC host service is running, then refresh.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } else if isRefreshing {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Checking remote desktop…")
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }

                Button { Task { await startRemoteDesktop() } } label: {
                    HStack {
                        if isStartingRemoteDesktop { ProgressView().controlSize(.small) }
                        Label("Open Remote Desktop", systemImage: "rectangle.inset.filled.and.person.filled")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(remoteDesktopStatus?.canOpen(usingTailcat: instance.usesTailcat) != true || isStartingRemoteDesktop)
            }
        }
    }

    private var managementPanel: some View {
        PortPanel {
            VStack(spacing: 10) {
                if appState.selectedInstanceID != instance.localID {
                    Button { appState.select(instance) } label: {
                        Label("Use for captures and actions", systemImage: "scope")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button { showingEdit = true } label: {
                    Label("Edit connection", systemImage: "pencil")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                Button(role: .destructive) { showingDeleteConfirmation = true } label: {
                    Label("Remove instance", systemImage: "trash")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    private func detailRow(_ label: String, _ value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary)
            Spacer(minLength: 16)
            Text(value)
                .font(monospaced ? .caption.monospaced() : .subheadline)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .font(.subheadline)
    }

    /// Replaces the topology and drops warnings for peers it no longer lists. Only peers in
    /// `knownNotices` are eligible, so a warning added while the request was in flight survives.
    @MainActor
    private func adopt(_ fresh: PortOSTopology, knownNotices: Set<String>) {
        topology = fresh
        peerNotices = peerNotices.filter { notice in
            !knownNotices.contains(notice.key) || fresh.peers.contains { $0.id == notice.key }
        }
    }

    @MainActor
    private func fetchTopology(baseURL: URL, password: String?) async throws {
        let knownNotices = Set(peerNotices.keys)
        adopt(try await appState.api.topology(baseURL: baseURL, password: password), knownNotices: knownNotices)
    }

    private enum PeerOperation { case probe, sync, connect }

    @MainActor
    private func refresh() async {
        guard let check = InstanceRefresh(instance) else { return }
        let id = refreshID
        let knownNotices = Set(peerNotices.keys)
        isRefreshing = true
        message = nil
        defer { if refreshID == id { isRefreshing = false } }
        do {
            let result = try await check.run(api: appState.api, credentials: appState.credentials) { api, baseURL, password in
                try await api.topology(baseURL: baseURL, password: password)
            }
            guard check.isCurrent else { return }
            adopt(result.response, knownNotices: knownNotices)
            try modelContext.save()
            await refreshRemoteDesktop(check: check, password: result.password)
        } catch is CancellationError {
            return
        } catch {
            guard check.isCurrent else { return }
            message = error.portOSDescription(instanceName: instance.displayName)
        }
    }

    @MainActor
    private func refreshRemoteDesktop(check: InstanceRefresh, password: String?) async {
        do {
            let status = try await appState.api.remoteDesktopStatus(baseURL: check.baseURL, password: password)
            guard check.isCurrent else { return }
            remoteDesktopStatus = status
            remoteDesktopMessage = nil
        } catch {
            guard check.isCurrent, !(error is CancellationError) else { return }
            remoteDesktopStatus = nil
            if case PortOSAPIError.server(status: 404, _) = error {
                remoteDesktopMessage = "Update PortOS on this machine to add remote desktop support."
            } else {
                remoteDesktopMessage = "Remote desktop status is unavailable: \(error.portOSDescription(instanceName: instance.displayName))"
            }
        }
    }

    @MainActor
    private func startRemoteDesktop() async {
        guard !isStartingRemoteDesktop, let baseURL = instance.baseURL,
              remoteDesktopStatus?.canOpen(usingTailcat: instance.usesTailcat) == true else { return }
        isStartingRemoteDesktop = true
        remoteDesktopMessage = nil
        defer { isStartingRemoteDesktop = false }
        do {
            let password = try appState.credentials.password(for: instance.localID)
            let session = try await appState.api.createRemoteDesktopSession(baseURL: baseURL, password: password)
            let viewerURL = try session.viewerURL(relativeTo: baseURL)
            let route = instance.usesTailcat ? try await appState.tailcat.route(viewerURL) : nil
            remoteDesktopDestination = RemoteDesktopDestination(
                instanceName: instance.displayName,
                url: route?.url ?? viewerURL,
                tunnelToken: route?.token
            )
        } catch {
            remoteDesktopMessage = error.portOSDescription(instanceName: instance.displayName)
        }
    }

    @MainActor
    private func run(_ operation: PeerOperation, peer: FederationPeer) async {
        guard let baseURL = instance.baseURL else { return }
        busyPeerID = peer.id
        message = nil
        defer { busyPeerID = nil }
        do {
            let password = try appState.credentials.password(for: instance.localID)
            switch operation {
            case .probe: _ = try await appState.api.probe(peerID: peer.id, baseURL: baseURL, password: password)
            case .sync: _ = try await appState.api.sync(peerID: peer.id, baseURL: baseURL, password: password)
            case .connect:
                peerNotices[peer.id] = await FederationPeerSetup(api: appState.api).retryMutual(
                    peer: peer, baseURL: baseURL, password: password, instanceName: instance.displayName
                )
            }
            try await fetchTopology(baseURL: baseURL, password: password)
        } catch {
            message = error.portOSDescription(instanceName: instance.displayName)
        }
    }

    @MainActor
    private func setPeer(_ peer: FederationPeer, enabled: Bool? = nil, fullSync: Bool? = nil) async {
        guard let baseURL = instance.baseURL else { return }
        busyPeerID = peer.id
        message = nil
        defer { busyPeerID = nil }
        do {
            let password = try appState.credentials.password(for: instance.localID)
            _ = try await appState.api.updatePeer(
                peerID: peer.id,
                enabled: enabled,
                fullSync: fullSync,
                baseURL: baseURL,
                password: password
            )
            try await fetchTopology(baseURL: baseURL, password: password)
        } catch {
            message = error.portOSDescription(instanceName: instance.displayName)
        }
    }

    @MainActor
    private func remove(peer: FederationPeer) async {
        peerToRemove = nil
        guard let baseURL = instance.baseURL else { return }
        busyPeerID = peer.id
        message = nil
        defer { busyPeerID = nil }
        do {
            let password = try appState.credentials.password(for: instance.localID)
            _ = try await appState.api.removePeer(peerID: peer.id, baseURL: baseURL, password: password)
            peerNotices[peer.id] = nil
            try await fetchTopology(baseURL: baseURL, password: password)
        } catch {
            message = error.portOSDescription(instanceName: instance.displayName)
        }
    }

    private func removeInstance() async {
        guard !isRemoving else { return }
        isRemoving = true
        defer { isRemoving = false }
        removalError = nil
        do {
            try await appState.removeFleetInstance(instance, modelContext: modelContext)
            dismiss()
        } catch {
            removalError = "Unable to remove instance: \(error.localizedDescription) Try again."
            removalFailureCount += 1
        }
    }
}

/// What the Federation panel shows. A missing topology means the list was never loaded, which is
/// not the same as a loaded instance with no peers.
enum FederationPanelState: Equatable {
    case loading
    case unavailable
    case empty
    case peers([FederationPeer])

    init(topology: PortOSTopology?, isRefreshing: Bool) {
        guard let topology else {
            self = isRefreshing ? .loading : .unavailable
            return
        }
        self = topology.peers.isEmpty ? .empty : .peers(topology.peers)
    }
}

private struct PeerRow: View {
    let peer: FederationPeer
    let isBusy: Bool
    let onProbe: () -> Void
    let onSync: () -> Void
    let onConnect: () -> Void
    let onToggleEnabled: () -> Void
    let onToggleFullSync: () -> Void
    let onRemove: () -> Void

    private var isOnline: Bool { peer.status == "online" }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(peer.name).font(.subheadline.weight(.semibold))
                    Text(peer.host ?? peer.address)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Label(peer.status.capitalized, systemImage: isOnline ? "circle.fill" : "circle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isOnline ? Color.portOnline : Color.portOffline)
            }
            HStack {
                if peer.fullSync == true {
                    Label("Full mirror", systemImage: "arrow.triangle.2.circlepath")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if peer.syncEnabled == true {
                    Text("Selective sync").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Probe", action: onProbe)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("Sync", action: onSync)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!isOnline)
                Menu {
                    Button(action: onConnect) { Label("Make mutual", systemImage: "link") }
                    Button(action: onToggleFullSync) {
                        Label(peer.fullSync == true ? "Disable full mirror" : "Enable full mirror", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Button(action: onToggleEnabled) {
                        Label(peer.enabled ? "Disable peer" : "Enable peer", systemImage: peer.enabled ? "pause.circle" : "play.circle")
                    }
                    Divider()
                    Button(role: .destructive, action: onRemove) { Label("Remove peer", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Manage \(peer.name)")
            }
            .disabled(isBusy)
            if isBusy { ProgressView().controlSize(.small) }
        }
    }
}
