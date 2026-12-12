import XCTest
@testable import PortDeck

@MainActor
final class MediaJobMonitorTests: XCTestCase {
    func testQueueUsesServerOrderAndFollowsJobUntilConfirmedTerminalStatus() async throws {
        let route = PortOSInstance.Route(id: UUID(), endpoint: "https://studio.example")
        let queue = #"[{"id":"new","kind":"video","status":"running"},{"id":"job","kind":"image","status":"queued"},{"id":"failed","kind":"image","status":"failed"}]"#
        let queued = #"{"id":"job","kind":"image","status":"queued","statusMsg":"Waiting for GPU"}"#
        let running = #"{"id":"job","kind":"image","status":"running","progress":0.52}"#
        let completed = #"{"id":"job","kind":"image","status":"completed","progress":1}"#
        let server = MediaServer(responses: [(200, queue), (200, queued), (200, running), (200, completed)])
        let monitor = MediaJobMonitor()
        let api = PortOSAPIClient(transport: server)
        let target = MediaJobMonitor.Target.job(route, "job")
        var active = true
        await monitor.follow(.queue(route), api: api, instanceName: "Studio", password: { nil }, isCurrent: { active }) { _ in
            active = false
        }
        XCTAssertEqual(monitor.queue?.jobs.map(\.id), ["new", "job", "failed"])
        XCTAssertNil(monitor.queue?.jobs[1].displayProgress)
        XCTAssertNil(monitor.detail)

        var observed: [MediaJob.State] = []
        active = true
        await monitor.follow(target, api: api, instanceName: "Studio", password: { nil }, isCurrent: { active }) { delay in
            XCTAssertEqual(delay, .seconds(12))
            guard case .job(let job) = monitor.detail?.value, let state = job.state else { return }
            observed.append(state)
            if state == .queued {
                XCTAssertNil(job.displayProgress)
                XCTAssertEqual(job.statusMsg, "Waiting for GPU")
            } else {
                XCTAssertEqual(job.displayProgress, 0.52)
            }
        }
        XCTAssertEqual(observed, [.queued, .running])
        guard case .job(let final) = monitor.detail?.value else { return XCTFail("Expected completed detail") }
        XCTAssertEqual(final.state, .completed)
        await monitor.follow(target, api: api, instanceName: "Studio", password: { nil }, isCurrent: { true }) { _ in
            XCTFail("Completed jobs should no longer poll")
            throw CancellationError()
        }
        let requests = await server.requests
        XCTAssertEqual(requests.map(\.httpMethod), Array(repeating: "GET", count: 4))
        XCTAssertEqual(requests.first?.url?.query, "limit=10")
        XCTAssertEqual(requests.map { $0.url?.path }, ["/api/media-jobs/queue"] + Array(repeating: "/api/media-jobs/job", count: 3))
    }

    func testSameIDOnTwoHostsHasIndependentFailureAndUnavailability() async throws {
        let one = PortOSInstance.Route(id: UUID(), endpoint: "https://one.example")
        let two = PortOSInstance.Route(id: UUID(), endpoint: "https://two.example")
        let failure = #"{"id":"job","kind":"video","status":"failed","statusMsg":"Render failed"}"#
        let server = MediaServer(responses: [(200, failure), (404, #"{"message":"Not found"}"#)])
        let api = PortOSAPIClient(transport: server)
        let monitor = MediaJobMonitor()
        await monitor.follow(.job(one, "job"), api: api, instanceName: "One", password: { nil }, isCurrent: { true }) { _ in
            XCTFail("Failed jobs should no longer poll")
            throw CancellationError()
        }
        XCTAssertEqual(monitor.detail?.target, .job(one, "job"))
        guard case .job(let failed) = monitor.detail?.value else { return XCTFail("Expected failed detail") }
        XCTAssertEqual(failed.state, .failed)
        await monitor.follow(.job(two, "job"), api: api, instanceName: "Two", password: { nil }, isCurrent: { true }) { _ in
            XCTFail("Unavailable jobs should no longer poll")
            throw CancellationError()
        }
        XCTAssertEqual(monitor.detail?.target, .job(two, "job"))
        XCTAssertEqual(monitor.detail?.value, .unavailable)
        let requests = await server.requests
        XCTAssertEqual(requests.map { $0.url?.host }, ["one.example", "two.example"])
    }

    func testBacksOffAfterErrorsAndStopsOnBackground() async throws {
        let route = PortOSInstance.Route(id: UUID(), endpoint: "https://studio.example")
        let server = MediaServer(responses: [(503, "{}"), (503, "{}")])
        let monitor = MediaJobMonitor()
        let api = PortOSAPIClient(transport: server)
        var active = true
        var delays: [Duration] = []
        await monitor.follow(.queue(route), api: api, instanceName: "Studio", password: { nil }, isCurrent: { active }) { delay in
            delays.append(delay)
            if delays.count == 2 { active = false }
        }
        await monitor.follow(.queue(route), api: api, instanceName: "Studio", password: { nil }, isCurrent: { active })
        XCTAssertEqual(delays, [.seconds(24), .seconds(48)])
        XCTAssertNotNil(monitor.lastError)
        let requests = await server.requests
        XCTAssertEqual(requests.count, 2)
    }
}

private actor MediaServer: HTTPTransport {
    private var responses: [(Int, String)]
    private(set) var requests: [URLRequest] = []

    init(responses: [(Int, String)]) { self.responses = responses }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        guard !responses.isEmpty else { throw CancellationError() }
        let url = try XCTUnwrap(request.url)
        let (status, body) = responses.removeFirst()
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        return (Data(body.utf8), response)
    }
}
