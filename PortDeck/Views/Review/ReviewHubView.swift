import SwiftUI

struct ReviewHubView: View {
    @Environment(AppState.self) private var appState
    let instance: PortOSInstance

    @State private var model = ReviewQueueModel()
    @State private var tab: ReviewQueueTab = .today
    @State private var selectedRow: ReviewQueueRow?
    @State private var snoozeRow: ReviewQueueRow?

    private var scope: ReviewQueueScope {
        ReviewQueueScope(route: instance.route, tab: tab)
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                header
                if model.scope == scope {
                    queueContent
                } else {
                    loadingIndicator
                }
            }
            .padding(16)
        }
        .background(Color.portCanvas)
        .navigationTitle("Review")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button {
                Task { await refresh() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .accessibilityLabel("Refresh review queue")
            .accessibilityIdentifier("refreshReviewQueue")
            .disabled(model.isLoading)
        }
        .task(id: scope) { await refresh() }
        .refreshable { await Task { await refresh() }.value }
        .onChange(of: scope) {
            selectedRow = nil
            snoozeRow = nil
        }
        .sheet(item: $selectedRow) { row in
            ReviewRowDetailView(row: row, source: model.sourceLabel(for: row.source), host: instance.displayName)
        }
        .confirmationDialog(
            "Snooze until",
            isPresented: Binding(
                get: { snoozeRow != nil },
                set: { if !$0 { snoozeRow = nil } }
            ),
            titleVisibility: .visible,
            presenting: snoozeRow
        ) { row in
            Button("In one hour") { triage(row, operation: .snooze, delay: 3_600) }
            Button("In one day") { triage(row, operation: .snooze, delay: 86_400) }
            Button("In one week") { triage(row, operation: .snooze, delay: 604_800) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var header: some View {
        PortPanel {
            VStack(alignment: .leading, spacing: 12) {
                Label(instance.displayName, systemImage: "server.rack")
                    .font(.headline)
                    .accessibilityIdentifier("reviewHost")
                Picker("Review queue", selection: $tab) {
                    ForEach(ReviewQueueTab.allCases, id: \.self) { tab in
                        Text(tab.title).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("reviewQueueView")
            }
        }
    }

    @ViewBuilder
    private var queueContent: some View {
        if model.partial {
            InlineMessage(text: partialDescription, kind: .info)
                .accessibilityIdentifier("reviewQueuePartial")
        }
        if let error = model.triageError {
            InlineMessage(text: error, kind: .error)
                .accessibilityIdentifier("reviewTriageError")
        }
        if let error = model.loadError {
            InlineMessage(text: error, kind: .error)
                .accessibilityIdentifier("reviewQueueError")
        }
        ForEach(model.rows) { row in
            reviewCard(row)
        }
        if model.isLoading {
            loadingIndicator
        } else if model.hasLoaded && model.rows.isEmpty && model.loadError == nil {
            PortPanel {
                Text(model.partial ? "No items from the sources that responded." : emptyMessage)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("reviewQueueEmpty")
            }
        }
        if model.nextCursor != nil {
            Button("Load more review items") {
                Task { await refresh(more: true) }
            }
            .buttonStyle(.bordered)
            .disabled(model.isLoading || model.activeRowID != nil)
            .accessibilityIdentifier("loadMoreReviewItems")
        }
    }

    private var emptyMessage: String {
        tab == .today ? "No items waiting for review today." : "No snoozed items."
    }

    private var partialDescription: String {
        let sources = model.sources.keys.sorted().compactMap { key -> String? in
            guard let issue = model.sources[key]?.issueDescription else { return nil }
            return "\(model.sourceLabel(for: key)) (\(issue))"
        }
        guard !sources.isEmpty else { return "Some review sources could not return all their items." }
        return "Partial results. \(sources.formatted(.list(type: .and)))"
    }

    private var loadingIndicator: some View {
        ProgressView("Loading review queue…")
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
    }

    private func reviewCard(_ row: ReviewQueueRow) -> some View {
        PortPanel {
            VStack(alignment: .leading, spacing: 12) {
                Button {
                    selectedRow = row
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(instance.displayName) · \(model.sourceLabel(for: row.source))")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                            Text(row.title)
                                .font(.headline)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if let context = row.context {
                                Text(context)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                            if let until = row.snoozedUntilDate {
                                Text("Snoozed until \(until.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("reviewRow.\(row.id)")

                if model.activeRowID == row.id {
                    ProgressView("Updating review item…").controlSize(.small)
                } else if tab == .today, row.allows(.snooze) {
                    Button("Snooze", systemImage: "clock") { snoozeRow = row }
                        .buttonStyle(.bordered)
                        .disabled(model.activeRowID != nil)
                        .accessibilityIdentifier("snoozeReviewRow.\(row.id)")
                } else if tab == .snoozed, row.allows(.unsnooze) {
                    Button("Unsnooze", systemImage: "bell") { triage(row, operation: .unsnooze) }
                        .buttonStyle(.bordered)
                        .disabled(model.activeRowID != nil)
                        .accessibilityIdentifier("unsnoozeReviewRow.\(row.id)")
                }
            }
        }
    }

    private func refresh(more: Bool = false) async {
        await model.load(for: instance, tab: tab, more: more, api: appState.api, credentials: appState.credentials)
    }

    private func triage(_ row: ReviewQueueRow, operation: ReviewTriageOperation, delay: TimeInterval? = nil) {
        let scope = scope
        let until = delay.map { Date.now.addingTimeInterval($0) }
        Task {
            guard self.scope == scope else { return }
            await model.triage(
                rowID: row.id, operation: operation, until: until, for: instance, tab: scope.tab,
                api: appState.api, credentials: appState.credentials
            )
        }
    }
}

private struct ReviewRowDetailView: View {
    @Environment(\.dismiss) private var dismiss
    let row: ReviewQueueRow
    let source: String
    let host: String

    var body: some View {
        NavigationStack {
            ScrollView {
                PortPanel {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("\(host) · \(source)", systemImage: "server.rack")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(row.title).font(.title2.weight(.semibold))
                        if let context = row.context { Text(context).textSelection(.enabled) }
                        if let reason = row.reason, reason != row.title, reason != row.context {
                            Text(reason).textSelection(.enabled)
                        }
                        if let until = row.snoozedUntilDate {
                            Text("Snoozed until \(until.formatted(date: .abbreviated, time: .shortened))")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
            }
            .background(Color.portCanvas)
            .navigationTitle("Review Item")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Done") { dismiss() }
                    .accessibilityIdentifier("closeReviewItem")
            }
        }
    }
}

private extension ReviewQueueRow {
    var snoozedUntilDate: Date? {
        guard let value = triage?.snoozedUntil else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions.remove(.withFractionalSeconds)
        return formatter.date(from: value)
    }
}
