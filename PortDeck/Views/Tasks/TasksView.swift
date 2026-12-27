import SwiftData
import SwiftUI

struct TasksView: View {
    @Environment(AppState.self) private var appState
    @Query(sort: \PortOSInstance.addedAt) private var instances: [PortOSInstance]
    @State private var composer = TaskComposerModel()
    @State private var history = TaskFollowUpModel()
    @State private var selectedTask: QueueTaskReference?

    private struct HistoryRefreshKey: Hashable {
        let route: PortOSInstance.Route?
        let isVisible: Bool
    }

    private var selectedInstance: PortOSInstance? {
        instances.first { $0.localID == appState.selectedInstanceID } ?? instances.first
    }

    private var historyRefreshKey: HistoryRefreshKey {
        HistoryRefreshKey(route: selectedInstance?.route, isVisible: appState.selectedTab == .tasks && selectedTask == nil)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if instances.isEmpty {
                        noInstanceState
                    } else if let selectedInstance {
                        ActiveInstancePicker(instances: instances)
                        composerPanel
                        recentPanel(for: selectedInstance)
                    }
                }
                .padding(16)
            }
            .background(Color.portCanvas)
            .navigationTitle("Tasks")
            .navigationDestination(item: $selectedTask) { reference in
                if let instance = instances.first(where: { $0.route == reference.route }) {
                    QueuedTaskDetailView(
                        reference: reference, instance: instance, assignableInstances: composer.assignableInstances
                    )
                }
            }
            .onChange(of: selectedInstance?.route) { _, route in
                if selectedTask?.route != route { selectedTask = nil }
            }
            .task(id: selectedInstance?.route) {
                guard let selectedInstance else { return }
                if appState.selectedInstanceID == nil { appState.select(selectedInstance) }
                await composer.load(for: selectedInstance, api: appState.api, credentials: appState.credentials)
            }
            .task(id: historyRefreshKey) {
                if historyRefreshKey.isVisible { await refreshHistory() }
            }
            .refreshable { await refreshHistory() }
        }
    }

    private var composerPanel: some View {
        PortPanel {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Queue CoS work").font(.headline)
                    Text("Send one user task to this PortOS profile. PortOS queues it for an eligible agent.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                ZStack(alignment: .topLeading) {
                    TextEditor(text: $composer.description)
                        .accessibilityLabel("Task description")
                        .scrollContentBackground(.hidden)
                        .padding(8)
                        .frame(minHeight: 180)
                        .background(Color.portCanvas, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    if composer.description.isEmpty {
                        Text("Describe the task to queue…")
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 17)
                            .allowsHitTesting(false)
                    }
                }

                if composer.isLoading || composer.currentRoute != selectedInstance?.route {
                    HStack { ProgressView(); Text("Loading available runners…") }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else if composer.assignableInstances.count > 1 {
                    Picker("Run on", selection: $composer.selectedTargetID) {
                        Text("Any instance").tag(String?.none)
                        ForEach(composer.assignableInstances) { runner in
                            Text(runner.isSelf ? "\(runner.name) (this instance)" : runner.name)
                                .tag(Optional(runner.instanceID))
                        }
                    }
                    .pickerStyle(.menu)
                } else if let runner = composer.assignableInstances.first {
                    LabeledContent(
                        "Run on",
                        value: composer.selectedTargetID == nil
                            ? "Any instance"
                            : (runner.isSelf ? "\(runner.name) (this instance)" : runner.name)
                    )
                    Text("Only \(runner.name) is currently assignable.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let caption = remoteRunnerCaption(for: selectedInstance) {
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if composer.currentRoute == selectedInstance?.route, let lookupError = composer.lookupError {
                    if let targetName = composer.selectedTargetName {
                        InlineMessage(
                            text: "Pinned runner \(targetName) could not be verified. Reload the runner list before queuing this task.",
                            kind: .info
                        )
                    }
                    InlineMessage(text: "Could not load runners: \(lookupError)", kind: .error)
                    Button("Retry runner lookup") {
                        guard let selectedInstance else { return }
                        Task { await composer.load(for: selectedInstance, api: appState.api, credentials: appState.credentials) }
                    }
                    .buttonStyle(.bordered)
                    .disabled(composer.isSubmitting)
                }

                if composer.submissionRoute == selectedInstance?.route, let submissionError = composer.submissionError {
                    InlineMessage(
                        text: composer.submissionProfileName.map { "Could not queue on \($0): \(submissionError)" }
                            ?? submissionError,
                        kind: .error
                    )
                }
                if let task = composer.createdTask, let route = composer.createdTaskRoute, route == selectedInstance?.route {
                    let receiptLabel = "Queued task \(task.id) · \(task.status)"
                        + (composer.createdTaskProfileName.map { " on \($0)" } ?? "")
                    Button {
                        selectedTask = QueueTaskReference(route: route, taskID: task.id)
                    } label: {
                        HStack(spacing: 12) {
                            InlineMessage(text: receiptLabel, kind: .success)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(receiptLabel)
                    .accessibilityHint("Opens task details")
                    .accessibilityIdentifier("queuedTaskReceipt")
                }

                Button {
                    guard let instance = selectedInstance else { return }
                    let route = instance.route
                    Task {
                        await composer.submit(to: instance, api: appState.api, credentials: appState.credentials) {
                            selectedInstance?.route == $0
                        }
                        if selectedInstance?.route == route, composer.createdTaskRoute == route {
                            await refreshHistory()
                        }
                    }
                } label: {
                    HStack {
                        if composer.isSubmitting { ProgressView().tint(.white) }
                        Label("Queue task", systemImage: "paperplane.fill")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!composer.canSubmit(on: selectedInstance?.route))
            }
        }
    }

    /// A peer runs this instance's tasks only if that peer allows tasks from this instance, which PortDeck cannot read.
    private func remoteRunnerCaption(for instance: PortOSInstance?) -> String? {
        guard let instance, composer.currentRoute == instance.route, !composer.isLoading,
              composer.selectedTargetID != nil,
              let name = composer.selectedTargetName,
              composer.assignableInstances.first(where: { $0.instanceID == composer.selectedTargetID })?.isSelf != true
        else { return nil }
        return "\(name) runs this only if it allows tasks from \(instance.displayName). Check PortOS → Instances on \(name)."
    }

    private func recentPanel(for instance: PortOSInstance) -> some View {
        let route = instance.route
        return PortPanel {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Recent user tasks").font(.headline)
                        Text(instance.displayName).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        Task { await refreshHistory() }
                    } label: {
                        Image(systemName: "arrow.clockwise").padding(6)
                    }
                    .accessibilityLabel("Refresh recent tasks")
                    .accessibilityIdentifier("refreshRecentTasks")
                    .disabled(history.route == route && history.isLoading)
                }

                if history.route != route || history.isLoading {
                    ProgressView("Loading recent tasks…")
                }
                if history.route == route {
                    if let error = history.error {
                        InlineMessage(text: error, kind: .error)
                    } else if history.openTasks.isEmpty && history.finishedTasks.isEmpty && !history.isLoading {
                        Text("No user tasks on this instance.").foregroundStyle(.secondary)
                    }

                    taskGroup("Open", tasks: history.openTasks, route: route)
                    taskGroup("Finished", tasks: history.finishedTasks, route: route)

                    if history.canLoadMore {
                        Button("Load more tasks") {
                            Task { await refreshHistory(more: true) }
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("loadMoreRecentTasks")
                        .disabled(history.isLoading)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func taskGroup(_ title: String, tasks: [TaskListRow], route: PortOSInstance.Route) -> some View {
        if !tasks.isEmpty {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            ForEach(tasks) { task in
                Divider()
                Button {
                    selectedTask = QueueTaskReference(route: route, taskID: task.id)
                } label: {
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(task.description ?? task.id)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(2)
                            Text(task.displayStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("recentTask.\(task.id)")
            }
        }
    }

    private func refreshHistory(more: Bool = false) async {
        guard let instance = selectedInstance else { return }
        await history.load(for: instance, more: more, api: appState.api, credentials: appState.credentials)
    }

    private var noInstanceState: some View {
        PortPanel {
            VStack(spacing: 14) {
                Image(systemName: "server.rack").font(.largeTitle).foregroundStyle(Color.portAccent)
                Text("Add an instance first").font(.headline)
                Text("Tasks need one explicit PortOS destination on your tailnet.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button("Open Fleet") { appState.selectedTab = .fleet }
                    .buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        }
    }
}
