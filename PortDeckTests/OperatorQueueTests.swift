import XCTest
@testable import PortDeck

@MainActor
final class OperatorQueueTests: XCTestCase {
    func testTaskListShowsOpenAndNewestFinishedThenPagesOlderWithoutRepeatsAndDecodesNestedDetail() async throws {
        let transport = OperatorTransport { request, count in
            let path = request.url?.path
            switch (path, count) {
            case ("/api/cos/tasks/user", _):
                return (200, #"{"tasks":[{"id":"open-b","status":"blocked"},{"id":"open-a","status":"paused_by_peer"}],"completedCount":4,"recentCompleted":[{"id":"just-done","completedAt":"2026-10-24T12:00:00.000Z"},{"id":"done-earlier","completedAt":"2026-10-20T12:00:00.000Z"}]}"#)
            case ("/api/cos/tasks", 1):
                return (200, #"{"items":[{"id":"just-done","status":"completed","metadata":{"completedAt":"2026-10-24T12:00:00.000Z"}},{"id":"old-1","status":"completed","metadata":{"completedAt":"2026-10-02T12:00:00.000Z"}}],"nextCursor":"old-1"}"#)
            case ("/api/cos/tasks", _):
                return (200, #"{"items":[{"id":"old-2","status":"completed","metadata":{"completedAt":"2026-10-10T12:00:00.000Z"}},{"id":"open-a","status":"completed","metadata":{"completedAt":"2026-10-25T12:00:00.000Z"}}],"nextCursor":null}"#)
            case ("/api/cos/tasks/task-20", 3):
                return (200, #"{"task":{"id":"task-20","status":"pending","metadata":{"targetInstanceId":"peer-1"}},"source":"user"}"#)
            case ("/api/cos/tasks/task-20", _):
                return (200, #"{"task":{"id":"task-20","status":"completed","metadata":{"targetInstanceId":"peer-1","taskOutcome":{"reason":"Backup verified."}}},"source":"user"}"#)
            default:
                return (404, #"{"code":"NOT_FOUND","message":"Task not found"}"#)
            }
        }
        let api = PortOSAPIClient(transport: transport)
        let instance = profile("atlas.example")
        let model = TaskFollowUpModel()
        let credentials = OperatorCredentials()

        await model.load(for: instance, api: api, credentials: credentials)
        XCTAssertEqual(model.openTasks.map(\.id), ["open-b", "open-a"])
        XCTAssertEqual(model.openTasks.map(\.displayStatus), ["Blocked", "Paused By Peer"])
        XCTAssertEqual(model.finishedTasks.map(\.id), ["just-done", "done-earlier"])
        XCTAssertEqual(model.finishedTasks.map(\.displayStatus), ["Completed", "Completed"])
        XCTAssertTrue(model.canLoadMore)
        await model.load(for: instance, more: true, api: api, credentials: credentials)
        XCTAssertEqual(model.finishedTasks.map(\.id), ["just-done", "done-earlier", "old-1"])
        XCTAssertTrue(model.canLoadMore)
        await model.load(for: instance, more: true, api: api, credentials: credentials)
        XCTAssertEqual(model.finishedTasks.map(\.id), ["open-a", "just-done", "done-earlier", "old-2", "old-1"])
        XCTAssertEqual(model.openTasks.map(\.id), ["open-b"])
        XCTAssertFalse(model.canLoadMore)

        let baseURL = try XCTUnwrap(instance.baseURL)
        let pending = try await api.queuedTaskDetail(id: "task-20", baseURL: baseURL, password: nil)
        XCTAssertEqual(pending?.displayStatus, "Pending")
        XCTAssertEqual(pending?.runnerID, "peer-1")
        let completed = try await api.queuedTaskDetail(id: "task-20", baseURL: baseURL, password: nil)
        XCTAssertEqual(completed?.outcome, "Backup verified.")
        XCTAssertEqual(completed?.displayStatus, "Completed")
        do {
            _ = try await api.queuedTaskDetail(id: "missing", baseURL: baseURL, password: nil)
            XCTFail("Expected the missing task to return 404")
        } catch PortOSAPIError.server(status: 404, message: _) {}

        let requests = await transport.requests
        XCTAssertEqual(requests.first?.url?.path, "/api/cos/tasks/user")
        XCTAssertNil(requests.first?.url?.query)
        let pageQueries = requests.dropFirst().prefix(2).map { query($0) }
        XCTAssertEqual(pageQueries.map { $0.first { $0.name == "cursor" }?.value }, [nil, "old-1"])
        for items in pageQueries {
            XCTAssertTrue(items.contains(URLQueryItem(name: "view", value: "completed")))
            XCTAssertTrue(items.contains(URLQueryItem(name: "source", value: "user")))
            XCTAssertTrue(items.contains(URLQueryItem(name: "limit", value: "20")))
        }
        XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "GET" && $0.url?.host == "atlas.example" })
    }

    func testOlderPortOSFullQueueWithoutRecentCompletedSplitsGroupsNewestFirst() async {
        let transport = OperatorTransport { _, _ in
            (200, #"{"type":"user","tasks":[{"id":"oldest","status":"completed","metadata":{"completedAt":"2026-10-01T12:00:00.000Z"}},{"id":"open","status":"pending","metadata":{}},{"id":"newest","status":"completed","metadata":{"completedAt":"2026-10-24T12:00:00.000Z"}}],"grouped":{}}"#)
        }
        let model = TaskFollowUpModel()

        await model.load(for: profile("atlas.example"), api: PortOSAPIClient(transport: transport), credentials: OperatorCredentials())

        XCTAssertNil(model.error)
        XCTAssertEqual(model.openTasks.map(\.id), ["open"])
        XCTAssertEqual(model.finishedTasks.map(\.id), ["newest", "oldest"])
        XCTAssertFalse(model.canLoadMore)
    }

    func testTaskResponseFromOldHostDoesNotReplaceSameTaskIDOnNewHost() async {
        let transport = OperatorTransport(suspendFirst: true) { request, _ in
            let host = request.url?.host ?? ""
            return (200, #"{"tasks":[{"id":"same-id","description":"\#(host)","status":"pending"}]}"#)
        }
        let atlas = profile("atlas.example")
        let home = profile("home.example")
        let model = TaskFollowUpModel()
        let api = PortOSAPIClient(transport: transport)
        let credentials = OperatorCredentials()
        let old = Task { await model.load(for: atlas, api: api, credentials: credentials) }
        await transport.waitForFirstRequest()
        await model.load(for: home, api: api, credentials: credentials)
        await transport.releaseFirstRequest()
        await old.value

        XCTAssertEqual(model.route, home.route)
        XCTAssertEqual(model.openTasks.first?.description, "home.example")
        XCTAssertNotEqual(
            QueueTaskReference(route: atlas.route, taskID: "same-id"),
            QueueTaskReference(route: home.route, taskID: "same-id")
        )
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
    }

    func testExpiredReviewCursorRestartsAndMakesPartialSourcesVisible() async {
        let transport = OperatorTransport { _, count in
            switch count {
            case 0:
                (200, #"{"items":[{"id":"old","title":"Old snapshot","source":"todo"}],"sources":{},"partial":false,"nextCursor":"expired+/="}"#)
            case 1:
                (409, #"{"code":"CURSOR_EXPIRED","message":"Review queue snapshot expired"}"#)
            case 2:
                (200, #"{"items":[{"id":"current","title":"New snapshot","source":"todo"}],"sources":{"brain":{"label":"Brain Inbox","availability":"unavailable","error":"Offline"}},"partial":true,"nextCursor":"fresh+/="}"#)
            default:
                (200, #"{"items":[{"id":"next","title":"Next review","source":"todo"}],"sources":{"brain":{"label":"Brain Inbox","availability":"unavailable","error":"Offline"}},"partial":true}"#)
            }
        }
        let model = ReviewQueueModel()
        let instance = profile("atlas.example")
        let api = PortOSAPIClient(transport: transport)
        let credentials = OperatorCredentials()
        await model.load(for: instance, tab: .today, api: api, credentials: credentials)
        await model.load(for: instance, tab: .today, more: true, api: api, credentials: credentials)

        XCTAssertEqual(model.rows.map(\.id), ["current"])
        XCTAssertEqual(model.sources["brain"]?.issueDescription, "unavailable")
        XCTAssertEqual(model.sourceLabel(for: "brain"), "Brain Inbox")
        XCTAssertTrue(model.partial)
        XCTAssertNil(model.loadError)

        await model.load(for: instance, tab: .today, more: true, api: api, credentials: credentials)
        XCTAssertEqual(model.rows.map(\.id), ["current", "next"])
        let requests = await transport.requests
        XCTAssertEqual(requests.map { query($0).first { $0.name == "cursor" }?.value }, [nil, "expired+/=", nil, "fresh+/="])
        XCTAssertEqual(requests.filter { query($0).contains { $0.name == "cursor" } }.count, 2)
        XCTAssertTrue(requests.filter { query($0).contains { $0.name == "cursor" } }.allSatisfy {
            $0.url?.absoluteString.contains("%2B") == true
        })
        XCTAssertTrue(requests.allSatisfy {
            query($0).contains(URLQueryItem(name: "view", value: "today"))
                && query($0).contains(URLQueryItem(name: "limit", value: "20"))
        })
    }

    func testStaleReviewOperationReloadsOnceAndCapabilityGuardsPosts() async {
        let transport = OperatorTransport { _, count in
            switch count {
            case 0:
                (200, #"{"items":[{"id":"todo:row","title":"A review","source":"todo","triageOperations":[{"id":"snooze","available":true},{"id":"unsnooze","available":false}]}],"sources":{},"partial":false}"#)
            case 1:
                (404, #"{"code":"NOT_FOUND","message":"This review item has moved."}"#)
            default:
                (200, #"{"items":[],"sources":{},"partial":false}"#)
            }
        }
        let model = ReviewQueueModel()
        let instance = profile("atlas.example")
        let api = PortOSAPIClient(transport: transport)
        let credentials = OperatorCredentials()
        await model.load(for: instance, tab: .today, api: api, credentials: credentials)
        await model.triage(
            rowID: "todo:row", operation: .unsnooze, until: nil, for: instance, tab: .today,
            api: api, credentials: credentials
        )
        let before = await transport.requests
        XCTAssertEqual(before.count, 1)

        await model.triage(
            rowID: "todo:row", operation: .snooze, until: .now.addingTimeInterval(3_600),
            for: instance, tab: .today, api: api, credentials: credentials
        )
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertTrue(model.triageError?.contains("This review item has moved.") == true)
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST", "GET"])
        guard requests.count == 3 else { return }
        XCTAssertEqual(requests[1].url?.path, "/api/review/queue/triage")
        let body = requests[1].httpBody.flatMap {
            (try? JSONSerialization.jsonObject(with: $0)) as? [String: String]
        }
        XCTAssertEqual(body?["id"], "todo:row")
        XCTAssertEqual(body?["operation"], "snooze")
        XCTAssertNotNil(body?["snoozedUntil"].flatMap { ISO8601DateFormatter().date(from: $0) })
    }

    func testReviewHostSwitchDoesNotReplaceTheSnoozedQueueWithDelayedTodayResults() async {
        let transport = OperatorTransport(suspendFirst: true) { request, _ in
            let host = request.url?.host ?? ""
            return (200, #"{"items":[{"id":"same","title":"\#(host)","source":"todo"}],"sources":{},"partial":false}"#)
        }
        let atlas = profile("atlas.example")
        let home = profile("home.example")
        let model = ReviewQueueModel()
        let api = PortOSAPIClient(transport: transport)
        let credentials = OperatorCredentials()
        let old = Task { await model.load(for: atlas, tab: .today, api: api, credentials: credentials) }
        await transport.waitForFirstRequest()
        await model.load(for: home, tab: .snoozed, api: api, credentials: credentials)
        await transport.releaseFirstRequest()
        await old.value

        XCTAssertEqual(model.scope, ReviewQueueScope(route: home.route, tab: .snoozed))
        XCTAssertEqual(model.rows.first?.title, "home.example")
        let requests = await transport.requests
        XCTAssertEqual(requests.map { query($0).first { $0.name == "view" }?.value }, ["today", "snoozed"])
    }

    func testUnsnoozeOmitsTimestampAndReloadsSnoozed() async {
        let transport = OperatorTransport { _, count in
            switch count {
            case 0:
                (200, #"{"items":[{"id":"todo:row","title":"A review","source":"todo","triageOperations":[{"id":"unsnooze","available":true}]}],"sources":{},"partial":false}"#)
            case 1:
                (200, #"{"triaged":true}"#)
            default:
                (200, #"{"items":[],"sources":{},"partial":false}"#)
            }
        }
        let model = ReviewQueueModel()
        let instance = profile("atlas.example")
        let api = PortOSAPIClient(transport: transport)
        let credentials = OperatorCredentials()
        await model.load(for: instance, tab: .snoozed, api: api, credentials: credentials)
        await model.triage(
            rowID: "todo:row", operation: .unsnooze, until: nil, for: instance, tab: .snoozed,
            api: api, credentials: credentials
        )

        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST", "GET"])
        guard requests.count == 3 else { return }
        let body = requests[1].httpBody.flatMap {
            (try? JSONSerialization.jsonObject(with: $0)) as? [String: String]
        }
        XCTAssertEqual(body, ["operation": "unsnooze", "id": "todo:row"])
        XCTAssertTrue(query(requests[2]).contains(URLQueryItem(name: "view", value: "snoozed")))
        XCTAssertTrue(model.rows.isEmpty)
    }

    private func profile(_ host: String) -> PortOSInstance {
        PortOSInstance(
            baseURL: URL(string: "https://\(host):5555")!,
            health: PortOSHealth(status: "ok", hostname: host, instanceID: host, name: host, authRequired: false)
        )
    }

    private func query(_ request: URLRequest) -> [URLQueryItem] {
        request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
    }
}

private final class OperatorCredentials: CredentialStore, @unchecked Sendable {
    func password(for instanceID: UUID) throws -> String? { nil }
    func setPassword(_ password: String, for instanceID: UUID) throws {}
    func removePassword(for instanceID: UUID) throws {}
    func migratePasswords(for instanceIDs: [UUID], toICloud: Bool) throws {}
}

private actor OperatorTransport: HTTPTransport {
    private(set) var requests: [URLRequest] = []
    private let suspendFirst: Bool
    private let response: @Sendable (URLRequest, Int) -> (Int, String)
    private var firstWaiter: CheckedContinuation<Void, Never>?
    private var firstRelease: CheckedContinuation<Void, Never>?

    init(suspendFirst: Bool = false, response: @escaping @Sendable (URLRequest, Int) -> (Int, String)) {
        self.suspendFirst = suspendFirst
        self.response = response
    }

    func waitForFirstRequest() async {
        if requests.isEmpty {
            await withCheckedContinuation { firstWaiter = $0 }
        }
    }

    func releaseFirstRequest() {
        firstRelease?.resume()
        firstRelease = nil
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let count = requests.count
        requests.append(request)
        if suspendFirst && count == 0 {
            firstWaiter?.resume()
            firstWaiter = nil
            await withCheckedContinuation { firstRelease = $0 }
        }
        let (status, body) = response(request, count)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (Data(body.utf8), response)
    }
}
