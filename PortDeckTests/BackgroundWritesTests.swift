import XCTest
@testable import PortDeck

@MainActor
final class BackgroundWritesTests: XCTestCase {
    func testActionRunsAtOnceWithoutAWriteAndTakesNoBackgroundTask() async {
        let system = BackgroundTaskSpy()
        let writes = system.makeWrites()
        let ran = expectation(description: "idle action")

        writes.runWhenIdle { ran.fulfill() }

        await fulfillment(of: [ran], timeout: 1)
        XCTAssertEqual(system.acquired, 0)
    }

    func testActionWaitsForTheLastWriteAndRunsBeforeTheBackgroundTaskEnds() async {
        let system = BackgroundTaskSpy()
        let writes = system.makeWrites()
        writes.begin()
        writes.begin()
        XCTAssertEqual(system.acquired, 1)
        let ran = expectation(description: "idle action")

        writes.runWhenIdle {
            XCTAssertEqual(system.released, 0, "the app could be suspended before the action finished")
            ran.fulfill()
        }
        writes.end()
        await settle()
        XCTAssertEqual(system.log, [])
        writes.end()

        await fulfillment(of: [ran], timeout: 1)
        await settle()
        XCTAssertEqual(system.released, 1)
    }

    func testRunningOutOfTimeEndsTheBackgroundTaskAtOnceAndRunsTheAction() async throws {
        let system = BackgroundTaskSpy()
        let writes = system.makeWrites()
        writes.begin()
        let ran = expectation(description: "idle action")
        writes.runWhenIdle { ran.fulfill() }

        try system.expire()

        XCTAssertEqual(system.released, 1)
        await fulfillment(of: [ran], timeout: 1)
        writes.end()
        await settle()
        XCTAssertEqual(system.released, 1)
    }

    func testReturningEarlyDropsTheWaitingAction() async {
        let system = BackgroundTaskSpy()
        let writes = system.makeWrites()
        writes.begin()

        writes.runWhenIdle { XCTFail("ran after the app returned") }
        writes.cancelIdleAction()
        writes.end()

        await settle()
        XCTAssertEqual(system.released, 1)
    }

    func testReturningAfterTheLastWriteStillDropsAnActionThatHasNotStarted() async {
        let system = BackgroundTaskSpy()
        let writes = system.makeWrites()
        writes.begin()
        writes.runWhenIdle { XCTFail("ran after the app returned") }

        writes.end()
        writes.cancelIdleAction()

        await settle()
        XCTAssertEqual(system.released, 1)
    }

    func testAWriteStartedWhileTheActionRunsKeepsTheSameBackgroundTask() async {
        let system = BackgroundTaskSpy()
        let writes = system.makeWrites()
        let gate = Gate()
        writes.begin()
        writes.runWhenIdle { await gate.wait() }
        writes.end()
        await fulfillment(of: [gate.reached], timeout: 1)

        writes.begin()
        gate.open()
        await settle()

        XCTAssertEqual(system.acquired, 1)
        XCTAssertEqual(system.released, 0)
        writes.end()
        XCTAssertEqual(system.released, 1)
    }

    func testTheBackgroundTaskOutlastsAWriteThatFinishesWhileTheActionRuns() async {
        let system = BackgroundTaskSpy()
        let writes = system.makeWrites()
        let gate = Gate()
        writes.begin()
        writes.runWhenIdle { await gate.wait() }
        writes.end()
        await fulfillment(of: [gate.reached], timeout: 1)

        writes.begin()
        writes.end()
        await settle()
        XCTAssertEqual(system.released, 0)
        gate.open()

        await settle()
        XCTAssertEqual(system.released, 1)
    }

    func testAWriteStartedBeforeTheQueuedActionIsWaitedForToo() async {
        let system = BackgroundTaskSpy()
        let writes = system.makeWrites()
        writes.begin()
        writes.runWhenIdle { system.log.append("action") }

        writes.end()
        writes.begin()
        await settle()
        XCTAssertEqual(system.log, [])
        writes.end()

        await settle()
        XCTAssertEqual(system.log, ["action", "released"])
    }

    func testRunningOutOfTimeWhileTheActionRunsEndsTheBackgroundTaskAtOnce() async throws {
        let system = BackgroundTaskSpy()
        let writes = system.makeWrites()
        let gate = Gate()
        writes.begin()
        writes.runWhenIdle { await gate.wait() }
        writes.end()
        await fulfillment(of: [gate.reached], timeout: 1)

        try system.expire()

        XCTAssertEqual(system.released, 1)
        gate.open()
        await settle()
        XCTAssertEqual(system.released, 1)
    }

    func testLeavingAgainAfterTimeRanOutAsksForANewBackgroundTask() async throws {
        let system = BackgroundTaskSpy()
        let writes = system.makeWrites()
        writes.begin()
        try system.expire()

        writes.runWhenIdle { system.log.append("action") }

        await settle()
        XCTAssertEqual(system.acquired, 2)
        XCTAssertEqual(system.log, ["released"])
        writes.end()
        await settle()
        XCTAssertEqual(system.log, ["released", "action", "released"])
    }

    func testActionRunsAtOnceWhenIOSGrantsNoBackgroundTime() async {
        let system = BackgroundTaskSpy()
        system.refuses = true
        let writes = system.makeWrites()
        writes.begin()
        let ran = expectation(description: "idle action")

        writes.runWhenIdle { ran.fulfill() }

        await fulfillment(of: [ran], timeout: 1)
        writes.end()
    }

    func testReadsTakeNoBackgroundTask() async throws {
        let system = BackgroundTaskSpy()
        let client = client(system) { _ in .init(body: #"{"ok":true}"#) }

        let _: JSONValue = try await client.request(baseURL: baseURL, path: "/api/unit")

        XCTAssertEqual(system.acquired, 0)
    }

    func testOneBackgroundTaskCoversSignInAndTheRetryAfterIt() async throws {
        let system = BackgroundTaskSpy()
        let client = client(system) { request in
            if request.url?.path == "/api/auth/login" {
                return .init(headers: ["Set-Cookie": "portos_auth=fresh; HttpOnly; Path=/"])
            }
            return request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh"
                ? .init(body: #"{"ok":true}"#)
                : .init(status: 401)
        }
        await client.sessions.seed("expired", for: PortOSAPIClient.sessionKey(baseURL))

        let _: JSONValue = try await client.request(baseURL: baseURL, path: "/api/unit", method: "POST", password: "unit-password")

        XCTAssertEqual(system.acquired, 1)
        XCTAssertEqual(system.log, ["/api/unit", "/api/auth/login", "/api/unit", "released"])
    }

    func testFailedWriteEndsItsBackgroundTask() async {
        let system = BackgroundTaskSpy()
        let client = client(system) { _ in .init(status: 500) }

        do {
            let _: JSONValue = try await client.request(baseURL: baseURL, path: "/api/unit", method: "DELETE")
            XCTFail("the write succeeded")
        } catch {}

        XCTAssertEqual(system.acquired, 1)
        XCTAssertEqual(system.released, 1)
    }

    private let baseURL = URL(string: "http://unit.example.invalid:5555")!

    private func client(
        _ system: BackgroundTaskSpy,
        reply: @escaping @Sendable (URLRequest) -> ScriptedTransport.Reply
    ) -> PortOSAPIClient {
        let transport = LoggingTransport(base: ScriptedTransport(reply), system: system)
        return PortOSAPIClient(transport: transport, writes: system.makeWrites())
    }

    /// Lets already queued main-actor work run, to show that nothing else happens.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

/// Keeps an idle action running until the test opens it.
@MainActor
private final class Gate {
    let reached = XCTestExpectation(description: "idle action started")
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation {
            continuation = $0
            reached.fulfill()
        }
    }

    func open() {
        continuation?.resume()
        continuation = nil
    }
}

/// Logs each request's path beside the background task events, to show their order.
private struct LoggingTransport: HTTPTransport {
    let base: ScriptedTransport
    let system: BackgroundTaskSpy

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        await MainActor.run { system.log.append(request.url?.path ?? "") }
        return try await base.data(for: request)
    }
}

/// Stands in for UIKit's background tasks.
@MainActor
private final class BackgroundTaskSpy {
    var refuses = false
    var log: [String] = []
    private(set) var acquired = 0
    private var expiration: (@MainActor () -> Void)?
    var released: Int { log.filter { $0 == "released" }.count }

    func makeWrites() -> BackgroundWrites {
        BackgroundWrites { expired in
            guard !self.refuses else { return nil }
            self.acquired += 1
            self.expiration = expired
            return { self.log.append("released") }
        }
    }

    func expire() throws {
        try XCTUnwrap(expiration)()
    }
}
