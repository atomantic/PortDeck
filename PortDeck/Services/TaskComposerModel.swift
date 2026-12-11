import Foundation
import Observation

@MainActor
@Observable
final class TaskComposerModel {
    var description = DemoMode.isEnabled ? DemoData.taskDescription : "" {
        didSet { if description != oldValue { ownership.draftDidChange() } }
    }
    var selectedTargetID: String? {
        didSet {
            if selectedTargetID != oldValue { ownership.draftDidChange() }
            if let selectedTargetID,
               let runner = assignableInstances.first(where: { $0.instanceID == selectedTargetID }) {
                retainedTargetName = runner.name
            } else if selectedTargetID == nil {
                retainedTargetName = nil
            }
        }
    }
    private(set) var assignableInstances: [AssignableInstance] = []
    private(set) var isLoading = false
    var isSubmitting: Bool { ownership.isSubmitting }
    private(set) var lookupError: String?
    private(set) var submissionError: String?
    private(set) var submissionProfileName: String?
    private(set) var createdTask: CreatedTask?
    private(set) var createdTaskProfileName: String?

    private var loadedRoute: PortOSInstance.Route?
    private var currentProfileID: UUID? {
        didSet { if currentProfileID != oldValue { ownership.draftDidChange() } }
    }
    private var lookupID = UUID()
    private var ownership = ComposerSubmissionOwnership()
    private var retainedTargetName: String?

    func canSubmit(to profileID: UUID?) -> Bool {
        !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isLoading
            && !isSubmitting
            && currentProfileID == profileID
            && (selectedTargetID == nil || selectedTargetIsValidated)
    }

    var selectedTargetName: String? {
        assignableInstances.first { $0.instanceID == selectedTargetID }?.name ?? retainedTargetName
    }

    func load(
        for instance: PortOSInstance,
        api: PortOSAPIClient,
        credentials: any CredentialStore
    ) async {
        let requestID = UUID()
        lookupID = requestID
        let route = instance.route
        currentProfileID = route.id
        loadedRoute = nil
        assignableInstances = []
        lookupError = nil
        submissionError = nil
        submissionProfileName = nil
        createdTask = nil
        createdTaskProfileName = nil
        isLoading = true
        defer {
            if lookupID == requestID { isLoading = false }
        }

        do {
            guard let baseURL = instance.baseURL else { throw PortOSAPIError.invalidResponse }
            let password = try credentials.password(for: instance.localID)
            let response = try await api.assignableInstances(baseURL: baseURL, password: password)
            try Task.checkCancellation()
            guard lookupID == requestID, instance.route == route else { return }
            let valid = response.instances.filter {
                !$0.instanceID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            assignableInstances = Self.uniqued(valid)
            if let selectedTargetID,
               !assignableInstances.contains(where: { $0.instanceID == selectedTargetID }) {
                self.selectedTargetID = nil
            }
            loadedRoute = route
        } catch is CancellationError {
            return
        } catch {
            guard lookupID == requestID, instance.route == route else { return }
            lookupError = error.portOSDescription(instanceName: instance.displayName)
        }
    }

    func submit(
        to instance: PortOSInstance,
        api: PortOSAPIClient,
        credentials: any CredentialStore
    ) async {
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let profileID = instance.localID
        let profileName = instance.displayName
        guard !trimmed.isEmpty, currentProfileID == profileID, !isSubmitting else { return }
        guard selectedTargetID == nil || (loadedRoute == instance.route && selectedTargetIsValidated) else {
            submissionError = "Reload the available runners before sending this pinned task."
            return
        }
        guard let baseURL = instance.baseURL else {
            submissionError = PortOSAPIError.invalidResponse.localizedDescription
            return
        }

        guard let submission = ownership.begin() else { return }
        let targetInstanceID = selectedTargetID
        submissionError = nil
        submissionProfileName = nil
        createdTask = nil
        createdTaskProfileName = nil
        defer { ownership.finish(submission) }
        do {
            let password = try credentials.password(for: profileID)
            let task = try await api.createTask(
                description: trimmed,
                targetInstanceID: targetInstanceID,
                baseURL: baseURL,
                password: password
            )
            guard ownership.ownsRequest(submission) else { return }
            createdTask = task
            createdTaskProfileName = profileName
            if ownership.ownsDraft(submission) { description = "" }
        } catch is CancellationError {
            return
        } catch {
            guard ownership.ownsRequest(submission) else { return }
            submissionError = error.portOSDescription(instanceName: profileName)
            submissionProfileName = profileName
        }
    }

    private var selectedTargetIsValidated: Bool {
        guard let selectedTargetID else { return true }
        return assignableInstances.contains { $0.instanceID == selectedTargetID }
    }

    private static func uniqued(_ instances: [AssignableInstance]) -> [AssignableInstance] {
        var seen = Set<String>()
        return instances.filter { seen.insert($0.instanceID).inserted }
    }
}
