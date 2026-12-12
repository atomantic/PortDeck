import SwiftData
import SwiftUI

struct MediaJobsView: View {
    let instance: PortOSInstance

    @State private var monitor = MediaJobMonitor()
    @State private var selected: Selection?
    @State private var refreshID = UUID()

    private var queueTarget: MediaJobMonitor.Target { .queue(instance.route) }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Text(instance.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                if let queue = monitor.queue, queue.route == instance.route {
                    queueSections(queue.jobs)
                } else if monitor.lastError?.target != queueTarget {
                    ProgressView("Loading media jobs…")
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 32)
                }
                if let error = monitor.lastError, error.target == queueTarget {
                    InlineMessage(text: error.message, kind: .error)
                }
            }
            .padding(16)
        }
        .background(Color.portCanvas.ignoresSafeArea())
        .navigationTitle("Media Jobs")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { refreshButton(for: queueTarget) }
        }
        .modifier(MediaJobPolling(instance: instance, monitor: monitor, target: queueTarget, enabled: selected == nil, refreshID: refreshID))
        .sheet(item: $selected) { selection in
            MediaJobDetailView(instance: instance, selection: selection, monitor: monitor)
        }
    }

    @ViewBuilder
    private func queueSections(_ jobs: [MediaJob]) -> some View {
        var seen: Set<String> = []
        let unique = jobs.filter { seen.insert($0.id).inserted }
        let work = unique.filter { $0.state != .failed && $0.state != .canceled }
        let recent = unique.filter { $0.state == .failed || $0.state == .canceled }
        if work.isEmpty {
            ContentUnavailableView("No Active Jobs", systemImage: "film.stack", description: Text("New renders will appear here."))
        } else {
            Text("Render Queue").font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(work) { row($0) }
        }
        if !recent.isEmpty {
            Text("Recent Failures and Cancellations").font(.headline).accessibilityAddTraits(.isHeader)
                .padding(.top, 8)
            ForEach(recent) { row($0) }
        }
    }

    private func row(_ job: MediaJob) -> some View {
        Button {
            monitor.clearDetail()
            selected = Selection(target: .job(instance.route, job.id), kind: job.kindLabel, name: instance.displayName)
        } label: {
            PortPanel {
                HStack(spacing: 16) {
                    MediaJobStatus(job: job)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("mediaJobs.row.\(job.id)")
    }

    private func refreshButton(for target: MediaJobMonitor.Target) -> some View {
        MediaJobRefreshButton(isLoading: monitor.inFlight == target) { refreshID = UUID() }
    }

    fileprivate struct Selection: Identifiable {
        let id = UUID()
        let target: MediaJobMonitor.Target
        let kind: String
        let name: String
    }
}

private struct MediaJobDetailView: View {
    let instance: PortOSInstance
    let selection: MediaJobsView.Selection
    let monitor: MediaJobMonitor

    @Environment(\.dismiss) private var dismiss
    @State private var refreshID = UUID()

    private var detail: MediaJobMonitor.Detail? {
        guard let detail = monitor.detail, detail.target == selection.target else { return nil }
        return detail.value
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(selection.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                    if instance.route != selection.target.route || instance.isDeleted || instance.modelContext == nil {
                        InlineMessage(text: "This job belongs to the original endpoint for \(selection.name).", kind: .error)
                    } else {
                        detailContent
                    }
                }
                .padding(16)
            }
            .background(Color.portCanvas.ignoresSafeArea())
            .navigationTitle(selection.kind)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if detail?.isFinished != true, instance.route == selection.target.route {
                    ToolbarItem(placement: .topBarTrailing) {
                        MediaJobRefreshButton(isLoading: monitor.inFlight == selection.target) { refreshID = UUID() }
                    }
                }
            }
            .modifier(MediaJobPolling(instance: instance, monitor: monitor, target: selection.target, enabled: true, refreshID: refreshID))
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        switch detail {
        case .job(let job):
            PortPanel { MediaJobStatus(job: job) }
        case .unavailable:
            ContentUnavailableView(
                "Job Unavailable",
                systemImage: "exclamationmark.triangle",
                description: Text("This job may have expired on \(selection.name).")
            )
        case nil:
            if monitor.lastError?.target != selection.target {
                ProgressView("Checking job…")
            }
        }
        if let error = monitor.lastError, error.target == selection.target {
            InlineMessage(text: error.message, kind: .error)
        }
    }

}

private struct MediaJobRefreshButton: View {
    let isLoading: Bool
    let refresh: () -> Void

    var body: some View {
        Button(action: refresh) { Label("Refresh", systemImage: "arrow.clockwise") }
            .accessibilityIdentifier("mediaJobs.refresh")
            .disabled(isLoading)
    }
}

private struct MediaJobPolling: ViewModifier {
    let instance: PortOSInstance
    let monitor: MediaJobMonitor
    let target: MediaJobMonitor.Target
    let enabled: Bool
    let refreshID: UUID

    @Environment(AppState.self) private var appState
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        let request = Request(route: instance.route, target: target, enabled: enabled && scenePhase == .active, refreshID: refreshID)
        content.task(id: request) {
            guard request.enabled, request.route == request.target.route else { return }
            await monitor.follow(
                request.target,
                api: appState.api,
                instanceName: instance.displayName,
                password: { try appState.credentials.password(for: request.target.route.id) },
                isCurrent: { instance.route == request.route && !instance.isDeleted && instance.modelContext != nil }
            )
        }
    }

    private struct Request: Hashable {
        let route: PortOSInstance.Route
        let target: MediaJobMonitor.Target
        let enabled: Bool
        let refreshID: UUID
    }
}

private struct MediaJobStatus: View {
    let job: MediaJob

    private var color: Color {
        switch job.state {
        case .completed: .portOnline
        case .failed: .portOffline
        case .running: .portAccent
        default: .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(job.kindLabel).font(.headline)
                Spacer(minLength: 8)
                Text(job.status.replacingOccurrences(of: "-", with: " ").capitalized)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(color)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(color.opacity(0.12), in: Capsule())
                    .accessibilityIdentifier("mediaJobs.jobStatus")
            }
            if let message = job.statusMsg, !message.isEmpty {
                Text(message).font(.subheadline).foregroundStyle(.secondary)
            }
            if let progress = job.displayProgress {
                ProgressView(value: progress) {
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                        .font(.caption.monospacedDigit())
                }
                .tint(color)
                .accessibilityLabel("Render progress")
                .accessibilityValue(progress.formatted(.percent.precision(.fractionLength(0))))
                .accessibilityIdentifier("mediaJobs.jobProgress")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
