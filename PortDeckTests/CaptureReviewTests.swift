import XCTest
@testable import PortDeck

@MainActor
final class CaptureReviewTests: XCTestCase {
    private let date = "2026-11-01"
    private let credentials = ReviewCredentials()
    private let itemID = "A7100000-0000-4000-8000-000000000068"

    func testDailyHistoryPagesByServerRowsAndStopsWhenPageIsEmpty() async {
        let firstDates = (1...20).reversed().map { $0 < 10 ? "2026-11-0\($0)" : "2026-11-\($0)" }
        let transport = ReviewTransport([
            .init(body: historyPage(firstDates, total: 25)),
            .init(body: historyPage([date, "2026-10-31"], total: 25)),
            .init(body: historyPage([], total: 25))
        ])
        let api = PortOSAPIClient(transport: transport)
        let host = instance("history")
        let history = DailyLogHistoryModel()
        history.selectTarget(host.route)
        for _ in 0..<4 {
            await history.loadMore(from: host, api: api, credentials: credentials)
        }

        XCTAssertEqual(history.records.map(\.date), firstDates + ["2026-10-31"])
        XCTAssertFalse(history.hasMore)
        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.url?.query }, ["limit=20&offset=0", "limit=20&offset=20", "limit=20&offset=22"])
        XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "GET" && $0.url?.path == "/api/brain/daily-log" })
    }

    func testEmptyDayAndHistoricalAppendPreserveNewDraft() async throws {
        let transport = ReviewTransport([
            .init(body: #"{"date":"2026-11-01","entry":null}"#),
            .init(body: #"{"date":"2026-11-01","entry":{"content":"Missing detail","segments":[{"text":"Missing detail"}]}}"#, suspended: true)
        ])
        let api = PortOSAPIClient(transport: transport)
        let host = instance("history")
        let history = DailyLogHistoryModel()
        history.selectTarget(host.route)
        let composer = CaptureComposerModel()
        composer.text = "Missing detail"

        await history.loadDay(date, from: host, api: api, credentials: credentials)
        XCTAssertEqual(history.day?.date, date)
        XCTAssertEqual(history.day?.entry, .null)
        XCTAssertEqual(composer.text, "Missing detail")

        let append = Task {
            await history.append(using: composer, captureDate: .now, to: host, api: api, credentials: credentials)
        }
        await transport.waitForRequests(2)
        composer.text = "New unsent draft"
        await transport.release()
        await append.value

        XCTAssertEqual(composer.text, "New unsent draft")
        XCTAssertEqual(history.day?.entry.objectValue?["content"], .string("Missing detail"))
        XCTAssertEqual(history.records.first?.segmentCount, 1)
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST"])
        XCTAssertEqual(requests.map { $0.url?.path }, ["/api/brain/daily-log/\(date)", "/api/brain/daily-log/\(date)/append"])
        XCTAssertTrue(requests.allSatisfy { $0.url?.host == "history.example" })
        XCTAssertEqual(try body(of: requests[1])["text"], .string("Missing detail"))
    }

    func testDailyHistoryDropsLateEntryAfterHostChange() async {
        let transport = ReviewTransport([
            .init(body: #"{"date":"2026-11-01","entry":{"content":"Old host"}}"#, suspended: true),
            .init(body: #"{"date":"2026-11-01","entry":{"content":"New host"}}"#)
        ])
        let api = PortOSAPIClient(transport: transport)
        let old = instance("old")
        let new = instance("new")
        let history = DailyLogHistoryModel()
        history.selectTarget(old.route)
        let pending = Task { await history.loadDay(date, from: old, api: api, credentials: credentials) }
        await transport.waitForRequests(1)
        history.selectTarget(new.route)
        await history.loadDay(date, from: new, api: api, credentials: credentials)
        await transport.release()
        await pending.value
        XCTAssertEqual(history.day?.entry.objectValue?["content"], .string("New host"))
    }

    func testBrainQueueFollowsCursorAndSupportsItemsAliasAndMissingSuggestion() async {
        let transport = ReviewTransport([
            .init(body: #"{"items":[\#(item())],"nextCursor":"another+page"}"#),
            .init(body: #"{"entries":[\#(item())],"nextCursor":null}"#)
        ])
        let api = PortOSAPIClient(transport: transport)
        let host = instance("brain")
        let model = BrainReviewModel()
        model.selectTarget(host.route)
        await model.loadMore(from: host, api: api, credentials: credentials)
        XCTAssertTrue(model.hasMore)
        XCTAssertNil(model.entries.first?.suggestion)
        await model.loadMore(from: host, api: api, credentials: credentials)
        XCTAssertEqual(model.entries.count, 1)
        XCTAssertFalse(model.hasMore)
        let requests = await transport.requests
        let queryItems = requests.map { URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?.queryItems ?? [] }
        XCTAssertEqual(queryItems.first?.map(\.value), ["needs_review", "20"])
        XCTAssertEqual(queryItems.last?.last, URLQueryItem(name: "cursor", value: "another+page"))
        XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "GET" })
    }

    func testBrainResolutionExcludesDoubleTapAndRefreshesQueue() async throws {
        let transport = ReviewTransport([
            .init(body: item()), .init(body: item()),
            .init(body: #"{"inboxLog":\#(item(status: "filed"))}"#, suspended: true),
            .init(body: #"{"entries":[],"nextCursor":null}"#)
        ])
        let api = PortOSAPIClient(transport: transport)
        let host = instance("brain")
        let model = BrainReviewModel()
        model.selectTarget(host.route)
        await model.open(itemID, from: host, api: api, credentials: credentials)
        XCTAssertFalse(model.canResolve)
        model.choose(.people)
        model.edit("name", text: "A corrected name")
        let pending = Task { await model.resolve(on: host, api: api, credentials: credentials) }
        await transport.waitForRequests(3)
        await model.resolve(on: host, api: api, credentials: credentials)
        await transport.release()
        await pending.value

        XCTAssertNil(model.selectedID)
        XCTAssertEqual(model.notice, "Filed in People.")
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "POST", "GET"])
        XCTAssertEqual(requests[2].url?.path, "/api/brain/review/resolve")
        let posted = try body(of: requests[2])
        XCTAssertEqual(posted["inboxLogId"], .string(itemID))
        XCTAssertEqual(posted["destination"], .string("people"))
        XCTAssertEqual(posted["editedExtracted"]?.objectValue?["name"], .string("A corrected name"))
    }

    func testCompetingBrainResolutionIsReReadAndCannotBeSubmittedAgain() async {
        let transport = ReviewTransport([
            .init(body: item()), .init(body: item()),
            .init(status: 409, body: #"{"error":"Already filed"}"#),
            .init(body: item(status: "filed")),
            .init(body: #"{"entries":[]}"#)
        ])
        let api = PortOSAPIClient(transport: transport)
        let host = instance("brain")
        let model = BrainReviewModel()
        model.selectTarget(host.route)
        await model.open(itemID, from: host, api: api, credentials: credentials)
        model.choose(.ideas)
        await model.resolve(on: host, api: api, credentials: credentials)
        XCTAssertEqual(model.item?.status, "filed")
        XCTAssertFalse(model.canResolve)
        XCTAssertTrue(model.entries.isEmpty)
        await model.resolve(on: host, api: api, credentials: credentials)
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "POST", "GET", "GET"])
    }

    func testUncertainBrainSaveRequiresSuccessfulStatusReadAndPreservesEdits() async {
        let transport = ReviewTransport([
            .init(body: item()), .init(body: item()),
            .init(status: 503, body: "{}"),
            .init(status: 503, body: "{}"),
            .init(body: item())
        ])
        let api = PortOSAPIClient(transport: transport)
        let host = instance("brain")
        let model = BrainReviewModel()
        model.selectTarget(host.route)
        await model.open(itemID, from: host, api: api, credentials: credentials)
        model.choose(.projects)
        model.edit("nextAction", text: "Call tomorrow")
        await model.resolve(on: host, api: api, credentials: credentials)
        XCTAssertTrue(model.needsStatusCheck)
        XCTAssertFalse(model.canResolve)
        await model.resolve(on: host, api: api, credentials: credentials)
        await model.checkStatus(from: host, api: api, credentials: credentials)
        XCTAssertTrue(model.canResolve)
        XCTAssertEqual(model.draft?.values["nextAction"], "Call tomorrow")
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "POST", "GET", "GET"])
    }

    func testBrainPreflightPreservesEditsAndRequiresReconfirmationAfterChange() async {
        let transport = ReviewTransport([
            .init(body: item()), .init(body: item(capturedText: "Peer edited this capture"))
        ])
        let api = PortOSAPIClient(transport: transport)
        let host = instance("brain")
        let model = BrainReviewModel()
        model.selectTarget(host.route)
        await model.open(itemID, from: host, api: api, credentials: credentials)
        model.choose(.memories)
        model.edit("title", text: "My memory")
        await model.resolve(on: host, api: api, credentials: credentials)
        XCTAssertTrue(model.canResolve)
        XCTAssertEqual(model.draft?.values["title"], "My memory")
        XCTAssertEqual(model.draft?.values["content"], "Peer edited this capture")
        XCTAssertNotNil(model.itemError)
        let requests = await transport.requests
        XCTAssertTrue(requests.allSatisfy { $0.httpMethod == "GET" })
    }

    func testBrainHostSwitchDiscardsLateDetailAndMissingCaptureCannotBeFiled() async {
        let transport = ReviewTransport([
            .init(body: item(), suspended: true),
            .init(status: 404, body: "{}"),
            .init(body: #"{"entries":[]}"#)
        ])
        let api = PortOSAPIClient(transport: transport)
        let old = instance("old")
        let new = instance("new")
        let model = BrainReviewModel()
        model.selectTarget(old.route)
        let pending = Task { await model.open(itemID, from: old, api: api, credentials: credentials) }
        await transport.waitForRequests(1)
        model.selectTarget(new.route)
        await model.open(itemID, from: new, api: api, credentials: credentials)
        await transport.release()
        await pending.value

        XCTAssertNil(model.item)
        XCTAssertFalse(model.canResolve)
        XCTAssertEqual(model.itemError, "This capture is no longer available.")
    }

    private func item(status: String = "needs_review", capturedText: String = "An original thought") -> String {
        JSONValue.object([
            "id": .string(itemID), "status": .string(status), "capturedText": .string(capturedText)
        ]).compactJSON
    }

    private func historyPage(_ dates: [String], total: Int) -> String {
        JSONValue.object([
            "total": .number(Double(total)),
            "records": .array(dates.map { .object(["date": .string($0), "segmentCount": .number(2)]) })
        ]).compactJSON
    }

    private func body(of request: URLRequest) throws -> [String: JSONValue] {
        try JSONDecoder().decode([String: JSONValue].self, from: XCTUnwrap(request.httpBody))
    }

    private func instance(_ host: String) -> PortOSInstance {
        PortOSInstance(
            baseURL: URL(string: "https://\(host).example:5555")!,
            health: PortOSHealth(status: "ok", hostname: host, instanceID: host, name: host, authRequired: false)
        )
    }
}

private struct ReviewCredentials: CredentialStore {
    func password(for instanceID: UUID) throws -> String? { nil }
    func setPassword(_ password: String, for instanceID: UUID) throws {}
    func removePassword(for instanceID: UUID) throws {}
    func migratePasswords(for instanceIDs: [UUID], toICloud: Bool) throws {}
}

private actor ReviewTransport: HTTPTransport {
    struct Reply {
        var status = 200
        let body: String
        var suspended = false
    }

    let replies: [Reply]
    private(set) var requests: [URLRequest] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var waiters: [(Int, CheckedContinuation<Void, Never>)] = []

    init(_ replies: [Reply]) {
        self.replies = replies
    }

    func waitForRequests(_ count: Int) async {
        if requests.count >= count { return }
        await withCheckedContinuation { waiters.append((count, $0)) }
    }

    func release() {
        gate?.resume()
        gate = nil
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let index = requests.count
        requests.append(request)
        let ready = waiters.filter { $0.0 <= requests.count }
        waiters.removeAll { $0.0 <= requests.count }
        ready.forEach { $0.1.resume() }
        guard replies.indices.contains(index) else { throw URLError(.badServerResponse) }
        let reply = replies[index]
        if reply.suspended { await withCheckedContinuation { gate = $0 } }
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: nil)!
        return (Data(reply.body.utf8), response)
    }
}
