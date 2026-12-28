import SwiftData
import SwiftUI

struct EditInstanceView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Bindable var instance: PortOSInstance
    let onSaved: () -> Void

    @State private var localLabel: String
    @State private var remoteName: String
    @State private var endpoint: String
    @State private var password = ""
    @State private var needsPassword = false
    @State private var isSaving = false
    @State private var errorMessage: String?

    init(instance: PortOSInstance, onSaved: @escaping () -> Void) {
        self.instance = instance
        self.onSaved = onSaved
        _localLabel = State(initialValue: instance.localLabel)
        _remoteName = State(initialValue: instance.remoteName)
        _endpoint = State(initialValue: instance.baseURLString)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Local label", text: $localLabel)
                    if instance.usesTailcat {
                        Label("Private Tailcat connection", systemImage: "lock.shield")
                    } else {
                        TextField("Endpoint", text: $endpoint)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                } header: {
                    Text("This app")
                } footer: {
                    Text(instance.usesTailcat
                         ? "The server identity is pinned by your private pairing. To pair a different identity, remove this profile and add the new connection."
                         : "The local label follows your fleet sync setting. The endpoint must be a reachable HTTP or HTTPS URL.")
                }

                Section {
                    TextField("Server display name", text: $remoteName)
                    SecureField("PortOS password", text: $password)
                        .textContentType(.password)
                } header: {
                    Text("PortOS server")
                } footer: {
                    Text("Changing the server display name updates /api/instances/self. Passwords use the local Keychain unless optional iCloud sync is enabled.")
                }

                if let errorMessage {
                    Section { InlineMessage(text: errorMessage, kind: .error) }
                }
            }
            .disabled(isSaving)
            .onChange(of: endpoint) { password = "" }
            .navigationTitle("Edit Instance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(isSaving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }
                        .disabled(isSaving || endpoint.isEmpty || remoteName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .task {
                do { password = try appState.credentials.password(for: instance.localID) ?? "" }
                catch { errorMessage = error.localizedDescription }
            }
            .interactiveDismissDisabled(isSaving)
        }
    }

    @MainActor
    private func save() async {
        guard !isSaving else { return }
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }
        var sentPassword: String?
        do {
            let baseURL = try PortOSEndpoint.normalize(endpoint)
            guard instance.usesTailcat || !TailcatEndpoint.isTailcat(baseURL) else {
                throw TailcatError.invalidEndpoint
            }
            let health = try await appState.api.discover(baseURL: baseURL)
            var requiresPassword = health.authRequiredWasReported
                ? health.authRequired : (instance.authRequired || needsPassword)
            if instance.usesTailcat && !requiresPassword { throw TailcatError.passwordRequired }
            if requiresPassword && password.isEmpty {
                needsPassword = true
                throw PortOSAPIError.authenticationRequired
            }
            if !requiresPassword && !health.authRequiredWasReported {
                do {
                    _ = try await appState.api.topology(baseURL: baseURL, password: nil)
                } catch PortOSAPIError.authenticationRequired where !password.isEmpty {
                    // The login below tries the entered password.
                    requiresPassword = true
                }
            }
            sentPassword = requiresPassword ? password : nil
            // A session belongs to one endpoint and password. Saving ends the old one
            // (best-effort logout); the login below validates the password and opens
            // the replacement that the rename and later requests use.
            if let previousURL = instance.baseURL {
                await appState.api.endSession(baseURL: previousURL)
            }
            // The session opened here is ended if the rename or the save throws.
            try await appState.api.withOpenedSession(
                baseURL: baseURL, password: requiresPassword ? password : nil
            ) {
                let trimmedRemoteName = remoteName.trimmingCharacters(in: .whitespacesAndNewlines)
                var confirmedName: String?
                if trimmedRemoteName != instance.remoteName {
                    let identity = try await appState.api.renameSelf(
                        name: trimmedRemoteName,
                        baseURL: baseURL,
                        password: requiresPassword ? password : nil
                    )
                    confirmedName = identity.name ?? trimmedRemoteName
                }
                try await appState.saveFleetProfile(
                    instance, password: requiresPassword ? password : nil, modelContext: modelContext
                ) {
                    instance.baseURLString = baseURL.absoluteString
                    instance.localLabel = localLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                    instance.apply(health: health)
                    instance.authRequired = requiresPassword
                    if let confirmedName { instance.remoteName = confirmedName }
                    instance.markSyncMetadataChanged()
                }
            }
            onSaved()
            dismiss()
            await appState.syncFleetIfEnabled(modelContext: modelContext)
        } catch {
            if case PortOSAPIError.authenticationRequired = error {
                needsPassword = true
                errorMessage = PortOSAPIError.passwordFailureMessage(sentPassword: sentPassword)
            } else {
                errorMessage = error.portOSDescription(instanceName: instance.displayName)
            }
        }
    }
}
