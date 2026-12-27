import SwiftUI

struct BrainReviewView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var model = BrainReviewModel()
    @State private var showingConfirmation = false
    @State private var confirmationRoute: PortOSInstance.Route?
    @State private var confirmationID: String?
    let instances: [PortOSInstance]

    private var instance: PortOSInstance? {
        instances.first { $0.localID == appState.selectedInstanceID } ?? instances.first
    }

    var body: some View {
        NavigationStack {
            Form {
                if let instance {
                    Section { ActiveInstancePicker(instances: instances) }
                    if model.route != instance.route {
                        ProgressView("Loading captures…")
                    } else if let id = model.selectedID {
                        review(id, on: instance)
                    } else {
                        queue(on: instance)
                    }
                } else {
                    Text("Choose a PortOS instance in Fleet.")
                }
            }
            .navigationTitle(model.selectedID == nil ? "Needs review" : "Review capture")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if model.selectedID != nil {
                        Button("Queue", systemImage: "chevron.left") {
                            model.showQueue()
                            if let instance, model.entries.isEmpty {
                                Task { await loadMore(from: instance) }
                            }
                        }
                        .disabled(model.isSaving)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: instance?.route) {
                showingConfirmation = false
                model.selectTarget(instance?.route)
                if let instance { await loadMore(from: instance) }
            }
            .confirmationDialog("File this capture?", isPresented: $showingConfirmation, titleVisibility: .visible) {
                Button("File capture") {
                    guard let instance, instance.route == confirmationRoute, model.selectedID == confirmationID else { return }
                    Task {
                        await model.resolve(on: instance, api: appState.api, credentials: appState.credentials)
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                if let destination = model.destination, let instance {
                    Text("File in \(destination.label) on \(instance.displayName).")
                }
            }
            .refreshable {
                // Pull-to-refresh only reloads the queue; while a capture is open it must not reset the review.
                guard let instance, model.selectedID == nil else { return }
                // Unstructured task so the reload finishes even if the refresh gesture ends early.
                await Task {
                    await model.reload(from: instance, api: appState.api, credentials: appState.credentials)
                }.value
            }
        }
    }

    @ViewBuilder
    private func queue(on instance: PortOSInstance) -> some View {
        if let notice = model.notice {
            Section { InlineMessage(text: notice, kind: .success) }
        }
        Section {
            ForEach(model.entries) { item in
                Button {
                    open(item.id, from: instance)
                } label: {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(item.capturedText).foregroundStyle(.primary).lineLimit(3)
                            suggestion(for: item)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("brain-review-item-\(item.id)")
            }
            if let error = model.pageError {
                InlineMessage(text: error, kind: .error)
            }
            if model.isLoadingPage {
                ProgressView("Loading captures…")
            } else if model.hasMore {
                Button(model.pageError == nil ? "Load more" : "Try again") {
                    Task { await loadMore(from: instance) }
                }
                .accessibilityIdentifier("brain-review-load-more")
            } else if model.entries.isEmpty {
                ContentUnavailableView("All caught up", systemImage: "tray", description: Text("There are no captures awaiting review."))
            }
        }
    }

    @ViewBuilder
    private func review(_ id: String, on instance: PortOSInstance) -> some View {
        if let item = model.item {
            Section("Original capture") {
                Text(item.capturedText)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("brain-review-original")
                suggestion(for: item)
            }
            if item.needsReview {
                Section("File in") {
                    Picker("Destination", selection: Binding(get: { model.destination }, set: { model.choose($0) })) {
                        Text("Choose a destination").tag(nil as BrainReviewDestination?)
                        ForEach(BrainReviewDestination.allCases) { destination in
                            Text(destination.label).tag(Optional(destination))
                        }
                    }
                    .accessibilityIdentifier("brain-review-destination")
                    .disabled(model.isSaving)
                }
                if let draft = model.draft {
                    Section {
                        ForEach(draft.fields) { field in
                            editor(for: field, value: draft.values[field.id] ?? "")
                        }
                    } header: {
                        Text("Fields to file")
                    } footer: {
                        if draft.extracted == nil {
                            Text("Fill required fields and shorten any fields that exceed their limits.")
                        }
                    }
                    .disabled(model.isSaving)
                }
            } else {
                Section { InlineMessage(text: "This capture has already left the review queue.") }
            }
        }
        if let error = model.itemError {
            Section {
                InlineMessage(text: error, kind: .error)
                if model.needsStatusCheck, !model.isLoadingItem {
                    Button("Check status") {
                        Task {
                            await model.checkStatus(from: instance, api: appState.api, credentials: appState.credentials)
                        }
                    }
                    .accessibilityIdentifier("brain-review-check-status")
                } else if model.item == nil, !model.isLoadingItem {
                    Button("Reload capture") { open(id, from: instance) }
                }
            }
        }
        if model.isLoadingItem || model.isSaving {
            Section { ProgressView(model.isSaving ? "Checking and filing…" : "Loading capture…") }
        } else if model.item?.needsReview == true {
            Section {
                Button("Review and file") {
                    confirmationRoute = instance.route
                    confirmationID = model.selectedID
                    showingConfirmation = true
                }
                .disabled(!model.canResolve)
                .accessibilityIdentifier("brain-review-confirm")
            }
        }
    }

    private func suggestion(for item: BrainInboxItem) -> some View {
        let suggestedTitle = item.classification?.title
        let text = item.suggestion.map { suggestion in
            [suggestion.label, suggestedTitle].compactMap { $0 }.joined(separator: " · ")
        }
        return Text(text.map { "Suggested \($0)" } ?? "No suggested destination")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private func editor(for field: BrainReviewField, value: String) -> some View {
        let binding = Binding(get: { model.draft?.values[field.id] ?? "" }, set: { model.edit(field.id, text: $0) })
        Group {
            switch field.kind {
            case .text(let limit, let required):
                VStack(alignment: .leading, spacing: 5) {
                    Text(required ? "\(field.label) (required)" : field.label)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(field.label, text: binding, axis: .vertical)
                        .lineLimit(1...6)
                    if value.utf16.count > limit {
                        Text("Limit: \(limit) characters").font(.caption).foregroundStyle(Color.portOffline)
                    }
                }
            case .lines(let limit):
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(field.label) · one per line")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(field.label, text: binding, axis: .vertical)
                        .lineLimit(1...5)
                    if field.value(from: value) == nil {
                        Text("Limit: \(limit) characters per line").font(.caption).foregroundStyle(Color.portOffline)
                    }
                }
            case .choice(let choices):
                Picker(field.label, selection: binding) {
                    ForEach(choices, id: \.self) { Text($0.capitalized).tag($0) }
                }
            case .timestamp:
                Toggle(field.label, isOn: Binding(
                    get: { !binding.wrappedValue.isEmpty },
                    set: { binding.wrappedValue = $0 ? ISO8601DateFormatter().string(from: .now) : "" }
                ))
                if !value.isEmpty {
                    DatePicker(field.label, selection: Binding(
                        get: { BrainReviewField.parseTimestamp(binding.wrappedValue) ?? .now },
                        set: { binding.wrappedValue = ISO8601DateFormatter().string(from: $0) }
                    ))
                }
            }
        }
        .accessibilityIdentifier("brain-review-field-\(field.id)")
    }

    private func open(_ id: String, from instance: PortOSInstance) {
        Task {
            await model.open(id, from: instance, api: appState.api, credentials: appState.credentials)
        }
    }

    private func loadMore(from instance: PortOSInstance) async {
        await model.loadMore(from: instance, api: appState.api, credentials: appState.credentials)
    }
}
