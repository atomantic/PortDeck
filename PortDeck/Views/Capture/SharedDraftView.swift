import SwiftData
import SwiftUI

struct SharedDraftView: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \PortOSInstance.addedAt) private var instances: [PortOSInstance]
    @State private var model: SharedCapture
    @State private var destination: PortOSInstance.Route?
    @State private var confirmRetry = false
    @State private var confirmDiscard = false
    @State private var discardError: String?
    let finished: () -> Void

    init(draft: SharedDraft, finished: @escaping () -> Void) {
        _model = State(initialValue: SharedCapture(draft))
        self.finished = finished
    }

    private var target: PortOSInstance? { instances.first { $0.route == destination } }

    var body: some View {
        NavigationStack {
            Form {
                if let receipt = model.receipt {
                    Section {
                        Label("Accepted by PortOS", systemImage: "checkmark.circle.fill")
                        Text(receipt)
                        Button("Done", action: finished)
                    }
                } else {
                    Section {
                        Text(model.draft.text).textSelection(.enabled)
                        if let note = model.draft.note { Text(note).foregroundStyle(.secondary) }
                    } header: {
                        Text("Shared draft · On this device")
                    } footer: {
                        if SharedDraft.link(model.draft.text) != nil { Text(SharedDraft.warning) }
                    }
                    Section {
                        Picker("Send to", selection: $destination) {
                            Text("Choose an instance").tag(PortOSInstance.Route?.none)
                            ForEach(instances) { profile in
                                Text(profile.displayName).tag(Optional(profile.route))
                            }
                        }
                        if let target {
                            Text(target.baseURLString).font(.footnote).foregroundStyle(.secondary)
                        } else {
                            Text("Choose a destination or add one in Fleet first.")
                        }
                        if model.draft.attempted {
                            Text("An earlier send may have reached PortOS. Check Brain before retrying to avoid a duplicate.")
                                .foregroundStyle(.orange)
                        }
                        Button(model.draft.attempted ? "Retry capture" : "Send to Brain") {
                            if model.draft.attempted { confirmRetry = true } else { send() }
                        }
                        .accessibilityIdentifier("shared-send")
                        .disabled(target == nil || model.draft.expired)
                        if model.sending { ProgressView("Sending…") }
                    } footer: {
                        Text("Pending drafts expire 24 hours after sharing. Open PortOS again to review them.")
                    }
                    Button("Discard draft", role: .destructive) { confirmDiscard = true }
                }
                if let error = model.failure ?? discardError {
                    Text(error).foregroundStyle(.red)
                }
            }
            .disabled(model.sending)
            .navigationTitle("Shared with PortOS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if model.receipt == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Later") { dismiss() }.disabled(model.sending)
                    }
                }
            }
            .confirmationDialog("Send this draft again?", isPresented: $confirmRetry) {
                Button("Send again") { send() }
            }
            .confirmationDialog("Discard this local draft?", isPresented: $confirmDiscard) {
                Button("Discard", role: .destructive) {
                    Task {
                        do {
                            try await SharedDraftStore.live.discard(model.draft.id)
                            finished()
                        } catch { discardError = error.localizedDescription }
                    }
                }
            }
        }
        .interactiveDismissDisabled(model.sending)
        .onAppear {
            if destination == nil {
                destination = instances.first { $0.localID == app.selectedInstanceID }?.route
            }
        }
    }

    private func send() {
        guard let route = destination else { return }
        Task {
            await model.send(to: route, lookup: { instances.first { $0.route == route } },
                             api: app.api, credentials: app.credentials)
        }
    }
}
