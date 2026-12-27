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

    var displayStatus: String { Self.displayName(status: status) }

    static func displayName(status: String?) -> String {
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

/// The fields a task list row shows. Full prompts and results stay on the detail request.
struct TaskListRow: Decodable, Identifiable, Sendable {
    let id: String
    var status: String?
    let description: String?
    /// PortOS writes `toISOString()`, so string order is time order.
    let completedAt: String?

    var isFinished: Bool { status == "completed" }
    var displayStatus: String { QueuedCoSTask.displayName(status: status) }

    private enum CodingKeys: String, CodingKey {
        case id, status, description, completedAt, metadata
    }

    private struct Metadata: Decodable {
        let completedAt: String?
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        status = try values.decodeIfPresent(String.self, forKey: .status)
        description = try values.decodeIfPresent(String.self, forKey: .description)
        // Compact rows carry the date at the top level; full task records nest it in metadata.
        completedAt = try values.decodeIfPresent(String.self, forKey: .completedAt)
            ?? (try? values.decodeIfPresent(Metadata.self, forKey: .metadata))?.completedAt
    }
}

/// `GET /api/cos/tasks/user`. PortOS before 2.138.0 sends every task under `tasks` and no `recentCompleted`.
struct UserTaskList: Decodable, Sendable {
    let tasks: [TaskListRow]
    let recentCompleted: [TaskListRow]?
    let completedCount: Int?
}

struct CompletedTaskPage: Decodable, Sendable {
    let items: [TaskListRow]
    let nextCursor: String?
}

private struct CoSTaskDetailResponse: Decodable {
    let task: QueuedCoSTask?
}

extension PortOSAPIClient {
    func userTaskList(baseURL: URL, password: String?) async throws -> UserTaskList {
        try await request(baseURL: baseURL, path: "/api/cos/tasks/user", password: password)
    }

    func completedUserTasks(cursor: String?, baseURL: URL, password: String?) async throws -> CompletedTaskPage {
        var queryItems = [
            URLQueryItem(name: "view", value: "completed"),
            URLQueryItem(name: "source", value: "user"),
            URLQueryItem(name: "limit", value: "20")
        ]
        if let cursor { queryItems.append(URLQueryItem(name: "cursor", value: cursor)) }
        return try await request(baseURL: baseURL, path: "/api/cos/tasks", queryItems: queryItems, password: password)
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
    /// Every unfinished task, in queue order.
    private(set) var openTasks: [TaskListRow] = []
    /// Completed tasks, newest first.
    private(set) var finishedTasks: [TaskListRow] = []
    private(set) var canLoadMore = false
    private(set) var isLoading = false
    private(set) var error: String?

    private var nextCursor: String?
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
            openTasks = []
            finishedTasks = []
            canLoadMore = false
            nextCursor = nil
        }
        let id = UUID()
        requestID = id
        isLoading = true
        error = nil
        defer { if requestID == id { isLoading = false } }

        do {
            guard let baseURL = instance.baseURL else { throw PortOSAPIError.invalidResponse }
            let password = try credentials.password(for: route.id)
            if more {
                let page = try await api.completedUserTasks(cursor: nextCursor, baseURL: baseURL, password: password)
                try Task.checkCancellation()
                guard requestID == id, instance.route == route else { return }
                var shown = Set(finishedTasks.map(\.id))
                let older = page.items.filter { shown.insert($0.id).inserted }
                // A task can finish after the first load; it moves out of Open.
                openTasks.removeAll { shown.contains($0.id) }
                finishedTasks = Self.newestFirst(finishedTasks + older)
                nextCursor = page.nextCursor
                canLoadMore = nextCursor != nil
            } else {
                let list = try await api.userTaskList(baseURL: baseURL, password: password)
                try Task.checkCancellation()
                guard requestID == id, instance.route == route else { return }
                let recent = (list.recentCompleted ?? []).map { row in
                    var row = row
                    row.status = "completed"
                    return row
                }
                openTasks = list.tasks.filter { !$0.isFinished }
                finishedTasks = Self.newestFirst(list.tasks.filter(\.isFinished) + recent)
                nextCursor = nil
                // Older PortOS already sent its whole list, so there is nothing more to page.
                canLoadMore = list.recentCompleted.map { (list.completedCount ?? 0) > $0.count } ?? false
            }
        } catch {
            guard !(error is CancellationError), !Task.isCancelled, requestID == id, instance.route == route else { return }
            self.error = error.portOSDescription(instanceName: instance.displayName)
        }
    }

    private static func newestFirst(_ rows: [TaskListRow]) -> [TaskListRow] {
        rows.sorted { ($0.completedAt ?? "") > ($1.completedAt ?? "") }
    }
}
