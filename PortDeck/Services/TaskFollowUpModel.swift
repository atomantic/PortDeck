import Foundation
import Observation

struct QueueTaskReference: Hashable, Sendable {
    let route: PortOSInstance.Route
    let taskID: String
}

struct QueuedCoSTask: Decodable, Identifiable, Sendable {
    let id: String
    let status: String?
    let description: String?
    let metadata: [String: JSONValue]?
    let result: JSONValue?
    let error: JSONValue?

    var displayStatus: String {
        switch status {
        case "pending": "Pending"
        case "in_progress": "In progress"
        case "completed": "Completed"
        case "blocked": "Blocked"
        case "failed": "Failed"
        case "cancelled", "canceled": "Cancelled"
        case let value? where !value.isEmpty: value.replacingOccurrences(of: "_", with: " ").capitalized
        default: "Unknown"
        }
    }

    var runnerID: String? {
        metadata?["claimedBy"]?.stringValue ?? metadata?["targetInstanceId"]?.stringValue
    }

    var outcome: String? {
        metadata?["taskOutcomeNote"]?.stringValue
            ?? metadata?["taskOutcome"]?.objectValue?["reason"]?.stringValue
            ?? Self.resultText(result)
    }

    var failure: String? {
        metadata?["blocker"]?.stringValue
            ?? metadata?["blockedReason"]?.stringValue
            ?? Self.resultText(error)
    }

    private static func resultText(_ value: JSONValue?) -> String? {
        guard let value, value != .null else { return nil }
        return value.stringValue ?? value.summary ?? value.objectValue?["message"]?.stringValue ?? value.prettyPrinted
    }
}

struct CoSTaskPage: Decodable, Sendable {
    struct UserQueue: Decodable, Sendable {
        let tasks: [QueuedCoSTask]
    }

    struct Pagination: Decodable, Sendable {
        let userTotal: Int
    }

    let user: UserQueue
    let pagination: Pagination
}

private struct CoSTaskDetailResponse: Decodable {
    let task: QueuedCoSTask?
}

extension PortOSAPIClient {
    func queuedUserTasks(offset: Int, baseURL: URL, password: String?) async throws -> CoSTaskPage {
        try await request(
            baseURL: baseURL,
            path: "/api/cos/tasks",
            queryItems: [
                URLQueryItem(name: "limit", value: "20"),
                URLQueryItem(name: "offset", value: String(offset))
            ],
            password: password
        )
    }

    func queuedTaskDetail(id: String, baseURL: URL, password: String?) async throws -> QueuedCoSTask? {
        let response: CoSTaskDetailResponse = try await request(
            baseURL: baseURL,
            path: "/api/cos/tasks/\(Self.pathID(id))",
            password: password
        )
        if let task = response.task, task.id != id { throw PortOSAPIError.invalidResponse }
        return response.task
    }
}

@MainActor
@Observable
final class TaskFollowUpModel {
    private(set) var route: PortOSInstance.Route?
    private(set) var tasks: [QueuedCoSTask] = []
    private(set) var canLoadMore = false
    private(set) var isLoading = false
    private(set) var error: String?

    private var nextOffset = 0
    private var requestID = UUID()

    func load(
        for instance: PortOSInstance,
        more: Bool = false,
        api: PortOSAPIClient,
        credentials: any CredentialStore
    ) async {
        let route = instance.route
        guard !Task.isCancelled, !more || (self.route == route && canLoadMore && !isLoading) else { return }
        if self.route != route {
            self.route = route
            tasks = []
            canLoadMore = false
            nextOffset = 0
        }
        let id = UUID()
        requestID = id
        let offset = more ? nextOffset : 0
        isLoading = true
        error = nil
        defer { if requestID == id { isLoading = false } }

        do {
            guard let baseURL = instance.baseURL else { throw PortOSAPIError.invalidResponse }
            let password = try credentials.password(for: route.id)
            let page = try await api.queuedUserTasks(offset: offset, baseURL: baseURL, password: password)
            try Task.checkCancellation()
            guard requestID == id, instance.route == route else { return }
            if !more { tasks = [] }
            var existing = Set(tasks.map(\.id))
            tasks.append(contentsOf: page.user.tasks.filter { existing.insert($0.id).inserted })
            nextOffset = offset + page.user.tasks.count
            canLoadMore = !page.user.tasks.isEmpty && nextOffset < page.pagination.userTotal
        } catch {
            guard !(error is CancellationError), !Task.isCancelled, requestID == id, instance.route == route else { return }
            self.error = error.portOSDescription(instanceName: instance.displayName)
        }
    }
}
