import SwiftUI

struct QueuedTaskDetailView: View {
    @Environment(AppState.self) private var appState
    let reference: QueueTaskReference
    let instance: PortOSInstance
    let assignableInstances: [AssignableInstance]

    @State private var task: QueuedCoSTask?
    @State private var isLoading = false
    @State private var missing = false
    @State private var error: String?
    @State private var requestID = UUID()

    var body: some View {
        ScrollView {
            PortPanel {
                VStack(alignment: .leading, spacing: 14) {
                    Label(instance.displayName, systemImage: "server.rack")
                        .foregroundStyle(.secondary)
                    Text(reference.taskID)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)

                    if let task, instance.route == reference.route {
                        LabeledContent("Status", value: task.displayStatus)
                            .accessibilityIdentifier("queuedTaskStatus")
                        LabeledContent("Runner", value: runnerName(for: task))
                        detail("Description", task.description ?? "No description was provided.")
                        if let outcome = task.outcome { detail("Result", outcome) }
                        if let failure = task.failure, failure != task.outcome { detail("Failure details", failure) }
                    }
                    if missing {
                        InlineMessage(text: "This task is no longer available on \(instance.displayName).", kind: .info)
                            .accessibilityIdentifier("queuedTaskMissing")
                    }
                    if let error {
                        InlineMessage(text: error, kind: .error)
                    }
                    if isLoading {
                        ProgressView("Loading task…")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(16)
        }
        .background(Color.portCanvas)
        .navigationTitle("Task Details")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button {
                Task { await load() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .accessibilityLabel("Refresh task")
            .accessibilityIdentifier("refreshQueuedTask")
            .disabled(isLoading)
        }
        .task(id: appState.selectedTab == .tasks) {
            if appState.selectedTab == .tasks { await load() }
        }
        .refreshable { await Task { await load() }.value }
    }

    private func detail(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            Text(value)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func runnerName(for task: QueuedCoSTask) -> String {
        guard let id = task.runnerID else { return "Unassigned" }
        if id == instance.instanceID { return instance.displayName }
        return assignableInstances.first { $0.instanceID == id }?.name ?? id
    }

    @MainActor
    private func load() async {
        guard !Task.isCancelled, instance.route == reference.route else { return }
        let id = UUID()
        requestID = id
        isLoading = true
        error = nil
        defer { if requestID == id { isLoading = false } }
        do {
            guard let baseURL = instance.baseURL else { throw PortOSAPIError.invalidResponse }
            let password = try appState.credentials.password(for: reference.route.id)
            let response = try await appState.api.queuedTaskDetail(id: reference.taskID, baseURL: baseURL, password: password)
            try Task.checkCancellation()
            guard requestID == id, instance.route == reference.route else { return }
            task = response
            missing = response == nil
        } catch {
            guard !(error is CancellationError), !Task.isCancelled, requestID == id, instance.route == reference.route else {
                return
            }
            if case .server(status: 404, message: _) = error as? PortOSAPIError {
                task = nil
                missing = true
            } else {
                self.error = error.portOSDescription(instanceName: instance.displayName)
            }
        }
    }
}
