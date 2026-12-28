import SwiftData
import SwiftUI

struct ActionsView: View {
    @Environment(AppState.self) private var appState
    @Query(sort: \PortOSInstance.addedAt) private var instances: [PortOSInstance]

    @State private var manifest: PaletteManifest?
    @State private var manifestRoute: PortOSInstance.Route?
    @State private var currentLoadID: UUID?
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var searchText = ""
    @State private var isSearching = false

    private var selectedInstance: PortOSInstance? {
        instances.first { $0.localID == appState.selectedInstanceID } ?? instances.first
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVStack(spacing: 16) {
                    if instances.isEmpty {
                        noInstanceState
                    } else {
                        ActiveInstancePicker(instances: instances)
                        if let errorMessage { InlineMessage(text: errorMessage, kind: .error) }
                        if let selectedInstance, let manifest, manifestRoute == selectedInstance.route {
                            results(manifest.results(matching: searchText), for: selectedInstance)
                        } else if isLoading {
                            ProgressView("Loading live actions…").padding(.top, 60)
                        }
                    }
                }
                .padding(16)
            }
            .background(Color.portCanvas)
            .navigationTitle("Quick Actions")
            .searchable(text: $searchText, isPresented: $isSearching, prompt: "Search actions")
            .toolbar {
                if !instances.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { Task { await loadManifest() } } label: { Image(systemName: "arrow.clockwise") }
                            .disabled(isLoading)
                            .accessibilityLabel("Reload quick actions")
                    }
                }
            }
            .task(id: selectedInstance?.route) {
                if appState.selectedInstanceID == nil, let first = instances.first { appState.select(first) }
                // Returning from an action re-runs this task; keep the list the user is scrolled through.
                if let selectedInstance, manifest != nil, manifestRoute == selectedInstance.route { return }
                await loadManifest()
            }
        }
    }

    @ViewBuilder
    private func results(_ results: PaletteManifest.Results, for instance: PortOSInstance) -> some View {
        switch results {
        case .unavailable:
            emptyResults("No actions available", message: "This instance has no supported actions right now.") {
                Button("Reload") { Task { await loadManifest() } }
                    .accessibilityIdentifier("actions-reload")
                    .accessibilityHint("Check this instance for new actions.")
            }
        case .noMatches:
            emptyResults("No matching actions", message: "Try another search or show all available actions.") {
                Button("Clear search") {
                    searchText = ""
                    isSearching = false
                }
                .accessibilityIdentifier("actions-clear-search")
                .accessibilityHint("Show all available actions.")
            }
        case .actions(let actions):
            let sections = Dictionary(grouping: actions, by: \.section).sorted { $0.key < $1.key }
            ForEach(sections, id: \.key) { section, items in
                VStack(alignment: .leading, spacing: 10) {
                    Text(section.uppercased())
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                    ForEach(items.sorted { $0.label < $1.label }) { action in
                        NavigationLink {
                            ActionDetailView(action: action, instance: instance)
                        } label: {
                            ActionRow(action: action)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func emptyResults(_ title: String, message: String, @ViewBuilder control: () -> some View) -> some View {
        PortPanel {
            VStack(spacing: 14) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Text(message).font(.subheadline).foregroundStyle(.secondary)
                control().buttonStyle(.borderedProminent).controlSize(.large)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 16)
        }
    }

    private var noInstanceState: some View {
        PortPanel {
            VStack(spacing: 14) {
                Image(systemName: "square.grid.2x2").font(.largeTitle).foregroundStyle(Color.portViolet)
                Text("Actions follow your server").font(.headline)
                Text("Add a PortOS instance, then PortDeck will build this screen from its live palette manifest.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Open Fleet") { appState.selectedTab = .fleet }.buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        }
    }

    @MainActor
    private func loadManifest() async {
        guard let instance = selectedInstance, let baseURL = instance.baseURL else {
            manifest = nil
            manifestRoute = nil
            return
        }
        let route = instance.route
        // A reload of the same instance keeps its list on screen until the new one arrives or fails.
        let isSameRoute = manifestRoute == route
        let loadID = UUID()
        currentLoadID = loadID
        if !isSameRoute {
            manifest = nil
            manifestRoute = nil
        }
        isLoading = true
        errorMessage = nil
        defer {
            if currentLoadID == loadID {
                isLoading = false
            }
        }
        do {
            let password = try appState.credentials.password(for: route.id)
            let loadedManifest = try await appState.api.paletteManifest(baseURL: baseURL, password: password)
            try Task.checkCancellation()
            guard currentLoadID == loadID,
                  selectedInstance?.route == route else { return }
            manifest = loadedManifest
            manifestRoute = route
        } catch is CancellationError {
            return
        } catch {
            guard currentLoadID == loadID,
                  selectedInstance?.route == route else { return }
            if !isSameRoute {
                manifest = nil
                manifestRoute = nil
            }
            errorMessage = error.portOSDescription(instanceName: selectedInstance?.displayName ?? "this PortOS instance")
        }
    }
}

private struct ActionRow: View {
    let action: PaletteAction

    var body: some View {
        let presentation = action.presentation
        PortPanel {
            HStack(spacing: 12) {
                Image(systemName: presentation.icon)
                    .foregroundStyle(presentation.tint)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(action.label).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        if action.isReader {
                            Text("LIVE")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(Color.portAccent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.portAccent.opacity(0.12), in: Capsule())
                        }
                    }
                    if !action.description.isEmpty {
                        Text(action.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.tertiary)
            }
        }
    }
}
