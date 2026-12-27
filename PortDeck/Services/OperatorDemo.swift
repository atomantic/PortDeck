import Foundation

/// Fixture state is private to the offline transport and independent for each demo host.
struct OperatorDemo: Sendable {
    /// When true, every task list load after the first gains a row, so a refresh is observable.
    let refreshChanges: Bool

    init(refreshChanges: Bool = false) {
        self.refreshChanges = refreshChanges
    }

    private final class State: @unchecked Sendable {
        struct TaskFixture {
            let description: String
            let runner: String?
            var reads = 0

            func row(id: String) -> [String: Any] {
                var metadata: [String: Any] = [:]
                metadata["targetInstanceId"] = runner
                if reads > 1 { metadata["taskOutcomeNote"] = "The rollout checklist is ready for review." }
                return [
                    "id": id,
                    "status": reads > 1 ? "completed" : "pending",
                    "description": description,
                    "metadata": metadata
                ]
            }
        }

        struct Host {
            var createdTasks: [String: TaskFixture] = [:]
            var snoozed: [String: String] = [:]
            var sawExpiredCursor = false
            var staleItemRemoved = false
            var taskListLoads = 0
        }

        let lock = NSLock()
        var hosts: [String: Host] = [:]
    }

    private let state = State()

    func response(for request: URLRequest) -> (Int, String)? {
        guard let url = request.url, let host = url.host,
              let method = request.httpMethod else { return nil }
        let path = url.path
        guard path == "/api/cos/tasks" || path.hasPrefix("/api/cos/tasks/") ||
                path == "/api/review/queue" || path == "/api/review/queue/triage" else { return nil }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let params = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] } ?? [:]

        return state.lock.withLock {
            var fixtures = state.hosts[host, default: .init()]
            let response: (Int, String)?
            if path.hasPrefix("/api/cos/tasks") {
                response = tasks(
                    method: method, path: path, host: host, query: query, params: params, fixtures: &fixtures
                )
            } else {
                response = review(
                    method: method, path: path, host: host, query: query, params: params, fixtures: &fixtures
                )
            }
            state.hosts[host] = fixtures
            return response
        }
    }

    private func tasks(
        method: String, path: String, host: String, query: [URLQueryItem], params: [String: String],
        fixtures: inout State.Host
    ) -> (Int, String)? {
        let tasksPath = "/api/cos/tasks"
        let sharedID = "demo-task-shared"
        let missingID = "demo-task-missing"
        let refreshedID = "demo-task-refreshed"
        let sample = sharedTask(on: host, id: sharedID)
        if method == "POST", path == tasksPath {
            guard let description = params["description"], !description.contains("[demo error]") else { return nil }
            let id = String(format: "demo-task-%03d", fixtures.createdTasks.count + 1)
            fixtures.createdTasks[id] = State.TaskFixture(description: description, runner: params["targetInstanceId"])
            return json(200, ["id": id, "status": "pending"])
        }
        let archived: [String: Any] = [
            "id": missingID, "description": "Check an archived rehearsal task",
            "completedAt": "2026-10-20T09:00:00.000Z"
        ]
        let older: [String: Any] = [
            "id": "demo-task-older", "description": "Draft the rehearsal agenda", "status": "completed",
            "metadata": ["completedAt": "2026-10-12T09:00:00.000Z"]
        ]
        if method == "GET", path == tasksPath + "/user" {
            fixtures.taskListLoads += 1
            let refreshed: [[String: Any]] = refreshChanges && fixtures.taskListLoads > 1
                ? [["id": "demo-task-refreshed", "description": "Pulled task from the refreshed queue", "status": "pending"]]
                : []
            let created = fixtures.createdTasks.keys.sorted().compactMap { id in fixtures.createdTasks[id]?.row(id: id) }
            let finished = created.filter { $0["status"] as? String == "completed" }.reversed().map { row in
                var row = row
                row["completedAt"] = "2026-10-24T09:00:00.000Z"
                return row
            }
            let recent = finished + [archived]
            return json(200, [
                "tasks": [sample] + created.filter { $0["status"] as? String != "completed" } + refreshed,
                "recentCompleted": recent,
                "completedCount": recent.count + 1
            ])
        }
        if method == "GET", path == tasksPath, query.contains(URLQueryItem(name: "view", value: "completed")) {
            return json(200, ["items": [older], "total": 1, "nextCursor": NSNull()])
        }
        if method == "GET", path.hasPrefix(tasksPath + "/") {
            let id = String(path.dropFirst(tasksPath.count + 1))
            if id == sharedID { return json(200, ["task": sample]) }
            if id == older["id"] as? String { return json(200, ["task": older]) }
            if var task = fixtures.createdTasks[id] {
                task.reads += 1
                fixtures.createdTasks[id] = task
                return json(200, ["task": task.row(id: id)])
            }
            return json(404, ["code": "NOT_FOUND", "message": "Task not found"])
        }
        return nil
    }

    private func sharedTask(on host: String, id: String) -> [String: Any] {
        let title = if host.hasPrefix("home-lab") {
            "Verify last night's backup"
        } else if host.hasPrefix("field-kit") {
            "Inventory the field kit"
        } else {
            "Rehearse the studio rollout"
        }
        return ["id": id, "description": title, "status": "in_progress"]
    }

    private func review(
        method: String, path: String, host: String, query: [URLQueryItem], params: [String: String],
        fixtures: inout State.Host
    ) -> (Int, String)? {
        let queuePath = "/api/review/queue"
        let staleID = "todo:old-rehearsal"
        guard !host.hasPrefix("field-kit") else {
            return json(404, ["code": "NOT_FOUND", "message": "Review endpoint unavailable"])
        }
        if method == "POST", path == queuePath + "/triage", let id = params["id"] {
            if id == staleID {
                fixtures.staleItemRemoved = true
                return json(404, ["code": "NOT_FOUND", "message": "This review item has moved."])
            }
            switch params["operation"] {
            case "snooze": fixtures.snoozed[id] = params["snoozedUntil"]
            case "unsnooze": fixtures.snoozed[id] = nil
            default: return json(400, ["code": "VALIDATION_ERROR", "message": "Invalid operation"])
            }
            return json(200, ["id": id, "triaged": true])
        }
        guard method == "GET", path == queuePath else { return nil }
        let snoozed = query.first { $0.name == "view" }?.value == "snoozed"
        let atlas = host.hasPrefix("atlas-studio")
        let cursor = query.first { $0.name == "cursor" }?.value
        if cursor == "expired-demo" {
            fixtures.sawExpiredCursor = true
            return json(409, ["code": "CURSOR_EXPIRED", "message": "Review queue snapshot expired"])
        }
        var entries = atlas
            ? [
                ("threads:ship-note", "threads", "Review the federation handoff", "Confirm which peers should receive the first rollout."),
                (staleID, "todo", "Reschedule the studio rehearsal", "The rehearsal slot may already have changed."),
                ("cos:review-build", "cos", "Review the nightly build", "The verification run found two warnings.")
            ]
            : [("todo:backup", "todo", "Review the backup window", "Confirm the overnight backup schedule.")]
        entries.removeAll { $0.0 == staleID && fixtures.staleItemRemoved }
        let rows = entries.compactMap { id, source, title, summary -> [String: Any]? in
            let until = fixtures.snoozed[id]
            guard snoozed == (until != nil) else { return nil }
            var item: [String: Any] = [
                "id": id, "source": source, "title": title, "summary": summary,
                "triageOperations": [["id": snoozed ? "unsnooze" : "snooze", "available": true]]
            ]
            if let until { item["triage"] = ["snoozedUntil": until] }
            return item
        }
        let sources: [String: [String: String]] = [
            "threads": ["label": "Commitments", "availability": "available"],
            "todo": ["label": "To-dos", "availability": "available"],
            "cos": ["label": "Chief of Staff", "availability": "available"],
            "backup": ["label": "Backups", "availability": atlas ? "unavailable" : "available"]
        ]
        let page = cursor == nil && atlas && !snoozed ? Array(rows.prefix(2)) : (cursor == nil ? rows : Array(rows.dropFirst(2)))
        var payload: [String: Any] = ["items": page, "sources": sources, "partial": atlas]
        if cursor == nil && page.count < rows.count {
            payload["nextCursor"] = fixtures.sawExpiredCursor ? "valid-demo+snapshot/2" : "expired-demo"
        }
        return json(200, payload)
    }

    private func json(_ status: Int, _ value: [String: Any]) -> (Int, String) {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: .sortedKeys) else {
            return (500, #"{"message":"Invalid demo fixture"}"#)
        }
        return (status, String(decoding: data, as: UTF8.self))
    }
}
