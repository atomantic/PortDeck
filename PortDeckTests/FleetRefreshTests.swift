import SwiftData
import XCTest
@testable import PortDeck

@MainActor
final class FleetRefreshTests: XCTestCase {
    func testRefreshOverlapsDiscoveryAndBoundsTheBatch() async throws {
        let context = try makeContext()
        let instances = (0..<9).map { makeInstance($0, in: context) }
        let fullBatch = expectation(description: "Four hosts entered discovery")
        let transport = DiscoveryGate(ready: fullBatch, batchSize: 4)
        let refresh = FleetRefresh()
        let task = Task {
            await refresh.run(instances, api: PortOSAPIClient(transport: transport), credentials: DemoCredentialStore())
        }
        await fulfillment(of: [fullBatch], timeout: 5)
        XCTAssertEqual(refresh.checking.count, 4)
        await transport.release()
        await task.value

        let requests = await transport.accessCount
        XCTAssertEqual(requests, instances.count)
        let federationReads = await transport.topologyCount
        XCTAssertEqual(federationReads, 0, "Fleet must not download federation details")
        XCTAssertTrue(refresh.checking.isEmpty)
        XCTAssertTrue(instances.allSatisfy { $0.remoteName == "Discovered" && $0.connectionState == .online })
    }

    func testCancelledDiscoveryLeavesPreviousStatusAndSkipsQueuedHosts() async throws {
        let context = try makeContext()
        let instances = (0..<6).map { makeInstance($0, in: context) }
        let fullBatch = expectation(description: "Four hosts entered discovery")
        let transport = DiscoveryGate(ready: fullBatch, batchSize: 4)
        let refresh = FleetRefresh()
        let task = Task {
            await refresh.run(instances, api: PortOSAPIClient(transport: transport), credentials: DemoCredentialStore())
        }
        await fulfillment(of: [fullBatch], timeout: 5)
        task.cancel()
        await transport.release()
        await task.value

        let discoveries = await transport.discoveryCount
        let requests = await transport.topologyCount
        XCTAssertEqual(discoveries, 4)
        XCTAssertEqual(requests, 0)
        XCTAssertTrue(refresh.checking.isEmpty)
        XCTAssertTrue(instances.allSatisfy { $0.connectionState == .offline && $0.remoteName == "Original" })
    }

    func testDiscoveryDiscardsRemovedOrEditedProfileBeforeRequestingTopology() async throws {
        let context = try makeContext()
        let moved = makeInstance(0, in: context)
        let removed = makeInstance(1, in: context)
        let edited = makeInstance(2, in: context)
        try context.save()
        let ready = expectation(description: "Discovery started")
        let transport = DiscoveryGate(ready: ready, batchSize: 3)
        let task = Task {
            await FleetRefresh().run(
                [moved, removed, edited], api: PortOSAPIClient(transport: transport), credentials: DemoCredentialStore()
            )
        }
        await fulfillment(of: [ready], timeout: 5)
        moved.baseURLString = "https://changed.example:5555"
        context.delete(removed)
        edited.markSyncMetadataChanged(at: edited.syncUpdatedAt.addingTimeInterval(1))
        try context.save()
        await transport.release()
        await task.value

        let requests = await transport.accessCount
        XCTAssertEqual(requests, 0)
        XCTAssertEqual(moved.remoteName, "Original")
        XCTAssertEqual(edited.connectionState, .offline)
    }

    func testFleetCheckRequestsAssignableInsteadOfFederationDetails() async throws {
        let context = try makeContext()
        let instance = makeInstance(0, in: context)
        let transport = ScriptedTransport { request in
            switch request.url?.path {
            case "/api/system/health": .init(body: #"{"status":"ok","hostname":"studio","name":"Discovered","authRequired":false}"#)
            case "/api/instances/assignable": .init(body: #"{"instances":[]}"#)
            default: .init(status: 500, body: #"{"message":"unexpected"}"#)
            }
        }
        await FleetRefresh().run([instance], api: PortOSAPIClient(transport: transport), credentials: DemoCredentialStore())

        let paths = await transport.requests.map { $0.url?.path }
        XCTAssertEqual(paths, ["/api/system/health", "/api/instances/assignable"])
        XCTAssertEqual(instance.connectionState, .online)
    }

    func testFleetCheckFallsBackToTopologyWhenAssignableIsMissing() async throws {
        let context = try makeContext()
        let instance = makeInstance(0, in: context)
        let transport = ScriptedTransport { request in
            switch request.url?.path {
            case "/api/system/health": .init(body: #"{"status":"ok","hostname":"studio","name":"Discovered","authRequired":false}"#)
            case "/api/instances/assignable": .init(status: 404, body: #"{"message":"Not found"}"#)
            case "/api/instances": .init(body: #"{"self":null,"peers":[]}"#)
            default: .init(status: 500)
            }
        }
        await FleetRefresh().run([instance], api: PortOSAPIClient(transport: transport), credentials: DemoCredentialStore())

        let paths = await transport.requests.map { $0.url?.path }
        XCTAssertEqual(paths, ["/api/system/health", "/api/instances/assignable", "/api/instances"])
        XCTAssertEqual(instance.connectionState, .online)
        XCTAssertNil(instance.lastError)
    }

    func testFleetCheckDoesNotFallBackForOtherAssignableErrors() async throws {
        let context = try makeContext()
        let instance = makeInstance(0, in: context)
        let transport = ScriptedTransport { request in
            if request.url?.path == "/api/system/health" {
                return .init(body: #"{"status":"ok","hostname":"studio","name":"Discovered","authRequired":false}"#)
            }
            return .init(status: 500, body: #"{"message":"boom"}"#)
        }
        await FleetRefresh().run([instance], api: PortOSAPIClient(transport: transport), credentials: DemoCredentialStore())

        let paths = await transport.requests.map { $0.url?.path }
        XCTAssertEqual(paths, ["/api/system/health", "/api/instances/assignable"])
        XCTAssertNotNil(instance.lastError)
    }

    func testFallbackSkipsTopologyWhenProfileChangesDuringAccessCheck() async throws {
        let context = try makeContext()
        let instance = makeInstance(0, in: context)
        try context.save()
        let transport = EditDuringAccessCheck {
            instance.baseURLString = "https://changed.example:5555"
            instance.markSyncMetadataChanged(at: instance.syncUpdatedAt.addingTimeInterval(1))
            try? context.save()
        }
        await FleetRefresh().run([instance], api: PortOSAPIClient(transport: transport), credentials: DemoCredentialStore())

        let paths = await transport.paths
        XCTAssertEqual(paths, ["/api/system/health", "/api/instances/assignable"])
        XCTAssertEqual(instance.remoteName, "Original")
    }

    func testTopologyAuthenticationChallengeUpgradesUnreportedAuthRequirement() async throws {
        let context = try makeContext()
        let instance = makeInstance(0, in: context)
        let transport = ScriptedTransport { request in
            if request.url?.path == "/api/system/health" {
                return .init(body: #"{"status":"ok","hostname":"studio","name":"Discovered"}"#)
            }
            return .init(status: 401)
        }
        await FleetRefresh().run([instance], api: PortOSAPIClient(transport: transport), credentials: DemoCredentialStore())

        let paths = await transport.requests.map { $0.url?.path }
        XCTAssertEqual(paths, ["/api/system/health", "/api/instances/assignable"])
        XCTAssertEqual(instance.remoteName, "Discovered")
        XCTAssertTrue(instance.authRequired)
        XCTAssertEqual(instance.connectionState, .needsPassword)
    }

    func testRefreshWithoutSavedPasswordExplainsWhereToEnterIt() async throws {
        let context = try makeContext()
        let instance = makeInstance(0, in: context)
        let transport = ScriptedTransport { request in
            if request.url?.path == "/api/system/health" {
                return .init(body: #"{"status":"ok","hostname":"studio","name":"Discovered","authRequired":true}"#)
            }
            return .init(status: 401)
        }
        await FleetRefresh().run([instance], api: PortOSAPIClient(transport: transport), credentials: DemoCredentialStore())

        let paths = await transport.requests.map { $0.url?.path }
        XCTAssertEqual(paths, ["/api/system/health"], "No password is saved, so nothing else may be sent")
        XCTAssertEqual(instance.connectionState, .needsPassword)
        XCTAssertEqual(
            instance.lastError,
            "The password for this instance is missing or was not accepted. Enter it in Fleet → Edit connection."
        )
    }

    func testReachableRefusalsPersistDisplayableErrorWhileStayingOnline() async throws {
        let refusals: [(status: Int, code: String, message: String)] = [
            (403, "FORBIDDEN", "Host control is closed"),
            (429, "AUTH_RATE_LIMITED", "Too many attempts"),
        ]
        for refusal in refusals {
            let context = try makeContext()
            let instance = makeInstance(0, in: context)
            let transport = refusedTopologyTransport(status: refusal.status, code: refusal.code, message: refusal.message)
            await FleetRefresh().run([instance], api: PortOSAPIClient(transport: transport), credentials: DemoCredentialStore())

            let paths = await transport.requests.map { $0.url?.path }
            XCTAssertEqual(paths, ["/api/system/health", "/api/instances/assignable"], "status \(refusal.status)")
            XCTAssertEqual(instance.connectionState, .online, "status \(refusal.status)")
            let error = try XCTUnwrap(instance.lastError, "status \(refusal.status)")
            XCTAssertTrue(error.contains(refusal.message), "status \(refusal.status): \(error)")
        }
    }

    func testSuccessfulRefreshClearsPersistedFleetError() async throws {
        let context = try makeContext()
        let instance = makeInstance(0, in: context)
        let refused = refusedTopologyTransport(status: 403, code: "FORBIDDEN", message: "Host control is closed")
        await FleetRefresh().run([instance], api: PortOSAPIClient(transport: refused), credentials: DemoCredentialStore())
        XCTAssertNotNil(instance.lastError)

        let recovered = ScriptedTransport { request in
            if request.url?.path == "/api/system/health" {
                return .init(body: #"{"status":"ok","hostname":"studio","name":"Discovered","authRequired":false}"#)
            }
            return .init(body: #"{"instances":[]}"#)
        }
        await FleetRefresh().run([instance], api: PortOSAPIClient(transport: recovered), credentials: DemoCredentialStore())

        XCTAssertNil(instance.lastError)
        XCTAssertEqual(instance.connectionState, .online)
    }

    private func refusedTopologyTransport(status: Int, code: String, message: String) -> ScriptedTransport {
        ScriptedTransport { request in
            if request.url?.path == "/api/system/health" {
                return .init(body: #"{"status":"ok","hostname":"studio","name":"Discovered","authRequired":false}"#)
            }
            return .init(status: status, body: #"{"code":"\#(code)","message":"\#(message)"}"#)
        }
    }

    private func makeContext() throws -> ModelContext {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return ModelContext(try ModelContainer(for: PortOSInstance.self, configurations: config))
    }

    private func makeInstance(_ index: Int, in context: ModelContext) -> PortOSInstance {
        let instance = PortOSInstance(
            baseURL: URL(string: "https://studio-\(index).example:5555")!,
            health: PortOSHealth(status: "ok", hostname: "studio", name: "Original", authRequired: false)
        )
        instance.connectionState = .offline
        context.insert(instance)
        return instance
    }
}

/// Edits the profile while the access check is in flight, then answers 404 for assignable.
private actor EditDuringAccessCheck: HTTPTransport {
    private(set) var paths: [String] = []
    private let edit: @MainActor @Sendable () -> Void

    init(edit: @escaping @MainActor @Sendable () -> Void) {
        self.edit = edit
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        paths.append(url.path)
        let status: Int
        let body: String
        if url.path == "/api/system/health" {
            status = 200
            body = #"{"status":"ok","hostname":"studio","name":"Discovered","authRequired":false}"#
        } else {
            await edit()
            status = 404
            body = #"{"message":"Not found"}"#
        }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

/// Holds the initial discovery calls until the test explicitly releases them.
/// Even cancelled requests return a response to exercise stale-result handling.
private actor DiscoveryGate: HTTPTransport {
    private let ready: XCTestExpectation
    private let batchSize: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private(set) var discoveryCount = 0
    private(set) var accessCount = 0
    private(set) var topologyCount = 0

    init(ready: XCTestExpectation, batchSize: Int) {
        self.ready = ready
        self.batchSize = batchSize
    }

    func release() {
        released = true
        waiting.forEach { $0.resume() }
        waiting.removeAll()
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        let body: String
        if url.path == "/api/system/health" {
            discoveryCount += 1
            if discoveryCount == batchSize { ready.fulfill() }
            if !released { await withCheckedContinuation { waiting.append($0) } }
            body = #"{"status":"ok","hostname":"studio","name":"Discovered","authRequired":false}"#
        } else if url.path == "/api/instances/assignable" {
            accessCount += 1
            body = #"{"instances":[]}"#
        } else {
            topologyCount += 1
            body = #"{"self":null,"peers":[]}"#
        }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}
