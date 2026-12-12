import UserNotifications
import XCTest
@testable import PortDeck

@MainActor
final class PostPracticeTests: XCTestCase {
    func testRetryAfterLostReceiptUsesSameBytesAndOriginalHost() async throws {
        let suite = "PostPracticeTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let run = try makeRun()
        let arrived = expectation(description: "POST accepted by server")
        let server = PracticeServer(receipt: .dropFirst(arrived))
        let client = PortOSAPIClient(transport: server)
        var store = PostPracticeRunStore(defaults: defaults)
        XCTAssertTrue(store.stage(run, for: run.route))

        let first = Task { [store] in
            try await store.submit(run, for: run.route, api: client, password: nil)
        }
        await fulfillment(of: [arrived], timeout: 2)
        let duplicate = try await store.submit(run, for: run.route, api: client, password: nil)
        XCTAssertFalse(duplicate)
        await server.dropReceipt()
        do {
            _ = try await first.value
            XCTFail("Expected lost response")
        } catch {
            XCTAssertEqual(store.pending[run.profileID]?.id, run.id)
        }

        store = PostPracticeRunStore(defaults: defaults)
        let afterRelaunch = try XCTUnwrap(store.pending[run.profileID])
        let changed = PortOSInstance.Route(id: run.profileID, endpoint: "https://second.example")
        let wrongHost = try await store.submit(afterRelaunch, for: changed, api: client, password: nil)
        XCTAssertFalse(wrongHost)
        let wrongProfile = PortOSInstance.Route(id: UUID(), endpoint: run.endpoint)
        let wrongID = try await store.submit(afterRelaunch, for: wrongProfile, api: client, password: nil)
        XCTAssertFalse(wrongID)
        let confirmed = try await store.submit(afterRelaunch, for: run.route, api: client, password: nil)
        XCTAssertTrue(confirmed)
        XCTAssertNil(store.pending[run.profileID])

        let requests = await server.requests
        let accepted = await server.accepted
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(accepted, [run.id])
        XCTAssertEqual(requests.map { $0.url?.host }, ["original.example", "original.example"])
        XCTAssertEqual(requests.map(\.httpBody), [run.body, run.body])
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "POST"])
        XCTAssertEqual(requests.map { $0.url?.path }, Array(repeating: "/api/meatspace/post/training/runs", count: 2))
    }

    func testDrillUsesReturnedQuestionsAndDiscardDoesNotSubmit() async throws {
        let url = try XCTUnwrap(URL(string: "https://original.example"))
        let route = PortOSInstance.Route(id: UUID(), endpoint: url.absoluteString)
        let server = PracticeServer()
        let api = PortOSAPIClient(transport: server)
        let progress = try await api.postPracticeProgress(baseURL: url, password: nil)
        XCTAssertEqual(progress.totals.practiceEntries, 7)
        let drill = try await api.startPostMultiplication(baseURL: url, password: nil)
        var session = PostPracticeSession(route: route, profileName: "Studio", drill: drill)
        XCTAssertEqual(session.currentQuestion?.prompt, "3 x 8")
        session.record(answer: 24)
        XCTAssertNil(session.completedRun)
        session.record(answer: 21)
        let result = try XCTUnwrap(PendingPostPractice(session: session))
        XCTAssertEqual(result.correctCount, 1)
        XCTAssertEqual(result.questionCount, 2)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: result.body) as? [String: Any])
        XCTAssertEqual(json["mode"] as? String, "training")
        let attempts = try XCTUnwrap(json["attempts"] as? [[String: Any]])
        XCTAssertEqual(attempts.first?["module"] as? String, "mental-math")
        XCTAssertNotNil(attempts.first?["id"] as? String)
        XCTAssertNotEqual(attempts.first?["id"] as? String, json["id"] as? String)

        let store = PostPracticeRunStore(defaults: nil)
        XCTAssertFalse(store.stage(result, for: .init(id: route.id, endpoint: "https://second.example")))
        let requests = await server.requests
        XCTAssertEqual(requests.map { $0.url?.path }, ["/api/meatspace/post/progress", "/api/meatspace/post/drill"])
        XCTAssertEqual(requests.first?.url?.query, "days=30")
        let drillRequest = try XCTUnwrap(requests.last?.httpBody)
        let input = try XCTUnwrap(JSONSerialization.jsonObject(with: drillRequest) as? [String: Any])
        XCTAssertEqual(input["type"] as? String, "multiplication")
    }

    func testMissingTrainingSupportKeepsRunForExplicitRetry() async throws {
        let run = try makeRun()
        let server = PracticeServer(receipt: .unsupported)
        let store = PostPracticeRunStore(defaults: nil)
        XCTAssertTrue(store.stage(run, for: run.route))
        do {
            _ = try await store.submit(run, for: run.route, api: .init(transport: server), password: nil)
            XCTFail("Expected unsupported endpoint")
        } catch {
            XCTAssertEqual(error.postPracticeDescription(instanceName: "Studio"),
                           "POST practice is unavailable on Studio. Update PortOS on that instance and try again.")
            XCTAssertEqual(store.pending[run.profileID]?.body, run.body)
        }
    }

    func testReminderRoutesByProfileWithoutChangingActiveSelection() throws {
        let destination = PostPracticeReminderDestination(profileID: UUID(), profileName: "Studio")
        let request = PostPracticeReminderScheduler.request(destination: destination, minutes: 19 * 60 + 30)
        let time = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
        XCTAssertTrue(time.repeats)
        XCTAssertEqual(time.dateComponents.hour, 19)
        XCTAssertEqual(time.dateComponents.minute, 30)
        XCTAssertNotEqual(request.identifier, DailyLogReminderScheduler.notificationIdentifier)
        XCTAssertEqual(PostPracticeReminderScheduler.destination(for: request), destination)
        XCTAssertNil(PostPracticeReminderScheduler.destination(for: DailyLogReminderScheduler.notificationRequest(at: .now)))
        let suite = "PostPracticeReminderTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppState(defaults: defaults)
        let active = UUID()
        app.selectedInstanceID = active
        app.selectedTab = .capture
        app.openPostPractice(destination)
        XCTAssertEqual(app.postPracticeReminderDestination, destination)
        XCTAssertEqual(app.selectedInstanceID, active)
        XCTAssertEqual(app.selectedTab, .fleet)
    }

    func testDeniedOrDemoReminderDoesNotReplaceScheduledProfile() async throws {
        let suite = "PostPracticeReminderTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let scheduler = PracticeReminderSchedulerSpy()
        let settings = PostPracticeReminderSettings(defaults: defaults, scheduler: scheduler)
        let original = PostPracticeReminderDestination(profileID: UUID(), profileName: "Studio")
        try await settings.set(destination: original, time: .now)
        scheduler.denied = true
        let other = PostPracticeReminderDestination(profileID: UUID(), profileName: "Home")
        do {
            try await settings.set(destination: other, time: .now)
            XCTFail("Expected denied permission")
        } catch {
            XCTAssertEqual(settings.configuration?.destination, original)
        }
        let demo = AppState(defaults: defaults, isOfflineDemo: true, postPracticeReminders: scheduler)
        try await demo.postPracticeReminder.set(destination: other, time: .now)
        XCTAssertNil(demo.postPracticeReminder.configuration)
        XCTAssertEqual(scheduler.scheduled, [original])
        XCTAssertEqual(PostPracticeReminderSettings(defaults: defaults).configuration?.destination, original)
    }

    private func makeRun() throws -> PendingPostPractice {
        let route = PortOSInstance.Route(id: UUID(), endpoint: "https://original.example")
        var session = PostPracticeSession(
            route: route, profileName: "Studio",
            drill: .init(type: "multiplication", config: nil, questions: [.init(prompt: "2 x 3", expected: 6)])
        )
        session.record(answer: 6)
        return try XCTUnwrap(PendingPostPractice(session: session))
    }
}

private actor PracticeServer: HTTPTransport {
    enum Receipt {
        case normal
        case dropFirst(XCTestExpectation)
        case unsupported
    }

    private let receipt: Receipt
    private(set) var requests: [URLRequest] = []
    private(set) var accepted: Set<UUID> = []
    private var gate: CheckedContinuation<Void, Never>?

    init(receipt: Receipt = .normal) { self.receipt = receipt }

    func dropReceipt() {
        gate?.resume()
        gate = nil
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        requests.append(request)
        let payload: (Int, String)
        switch url.path {
        case "/api/meatspace/post/progress":
            payload = (200, #"{"totals":{"practiceEntries":7}}"#)
        case "/api/meatspace/post/drill":
            payload = (200, #"{"type":"multiplication","questions":[{"prompt":"3 x 8","expected":24},{"prompt":"2 x 9","expected":18}]}"#)
        default:
            if case .unsupported = receipt {
                payload = (404, #"{"message":"Not found"}"#)
            } else {
                struct Run: Decodable { let id: UUID }
                let run = try JSONDecoder().decode(Run.self, from: XCTUnwrap(request.httpBody))
                let first = accepted.insert(run.id).inserted
                if first, case .dropFirst(let arrived) = receipt {
                    await withCheckedContinuation { continuation in
                        gate = continuation
                        arrived.fulfill()
                    }
                    throw URLError(.networkConnectionLost)
                }
                payload = (201, #"{"id":"\#(run.id.uuidString)","mode":"training","attemptCount":1}"#)
            }
        }
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: payload.0, httpVersion: nil, headerFields: nil))
        return (Data(payload.1.utf8), response)
    }
}

@MainActor
private final class PracticeReminderSchedulerSpy: PostPracticeReminderScheduling {
    var denied = false
    private(set) var scheduled: [PostPracticeReminderDestination] = []

    func schedule(destination: PostPracticeReminderDestination, minutes: Int) async throws {
        if denied { throw PostPracticeReminderError.notificationsDisabled }
        scheduled.append(destination)
    }

    func remove() {}
}
