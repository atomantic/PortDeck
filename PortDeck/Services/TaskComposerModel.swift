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
    private(set) var submissionRoute: PortOSInstance.Route?
    private(set) var createdTask: CreatedTask?
    private(set) var createdTaskProfileName: String?
    private(set) var createdTaskRoute: PortOSInstance.Route?

    private var loadedRoute: PortOSInstance.Route?
    private(set) var currentRoute: PortOSInstance.Route? {
        didSet { if currentRoute != oldValue { ownership.draftDidChange() } }
    }
    private var lookupID = UUID()
    private var ownership = ComposerSubmissionOwnership()
    private var retainedTargetName: String?

    func canSubmit(to profileID: UUID?) -> Bool {
        !description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isLoading
            && !isSubmitting
            && currentRoute?.id == profileID
            && (selectedTargetID == nil || selectedTargetIsValidated)
    }

    func canSubmit(on route: PortOSInstance.Route?) -> Bool {
        route != nil && currentRoute == route && canSubmit(to: route?.id)
    }

    var selectedTargetName: String? {
        assignableInstances.first { $0.instanceID == selectedTargetID }?.name ?? retainedTargetName
    }

    func load(
        for instance: PortOSInstance,
        api: PortOSAPIClient,
        credentials: any CredentialStore
    ) async {
        guard !Task.isCancelled else { return }
        let route = instance.route
        let requestID = UUID()
        lookupID = requestID
        currentRoute = route
        loadedRoute = nil
        assignableInstances = []
        lookupError = nil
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
            guard !Task.isCancelled, lookupID == requestID, instance.route == route else { return }
            lookupError = error.portOSDescription(instanceName: instance.displayName)
        }
    }

    func submit(
        to instance: PortOSInstance,
        api: PortOSAPIClient,
        credentials: any CredentialStore,
        isCurrentRoute: @MainActor (PortOSInstance.Route) -> Bool = { _ in true }
    ) async {
        let trimmed = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let route = instance.route
        let profileName = instance.displayName
        guard !Task.isCancelled, !trimmed.isEmpty, currentRoute?.id == route.id,
              !isSubmitting, isCurrentRoute(route) else { return }
        submissionRoute = route
        submissionProfileName = profileName
        guard currentRoute == route else {
            submissionError = "The instance address changed. Reload the available runners before sending this task."
            return
        }
        guard selectedTargetID == nil || (loadedRoute == route && selectedTargetIsValidated) else {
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
        createdTask = nil
        createdTaskProfileName = nil
        createdTaskRoute = nil
        defer { ownership.finish(submission) }
        do {
            let password = try credentials.password(for: route.id)
            let task = try await api.createTask(
                description: trimmed,
                targetInstanceID: targetInstanceID,
                baseURL: baseURL,
                password: password
            )
            guard ownership.ownsRequest(submission) else { return }
            createdTask = task
            createdTaskProfileName = profileName
            createdTaskRoute = route
            if ownership.ownsDraft(submission), instance.route == route, isCurrentRoute(route) {
                description = ""
            }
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
