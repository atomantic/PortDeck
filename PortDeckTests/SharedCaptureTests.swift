import Security
import XCTest
@testable import PortDeck

@MainActor
final class SharedCaptureTests: XCTestCase {
    private func profile() -> PortOSInstance {
        PortOSInstance(baseURL: URL(string: "https://host.invalid:5555")!, localLabel: "Studio",
                       health: PortOSHealth(status: "ok", hostname: "host", name: "Studio", authRequired: false))
    }

    func testURLAndNoteStaySeparateAndExistingBookmarkIsReported() async throws {
        let client = InMemoryKeychainItemClient()
        let store = SharedDraftStore(client: client, group: "test")
        let draft = try SharedDraft(text: " https://example.org/ideas ", note: " why this matters ")
        try await store.save(draft)
        let item = try XCTUnwrap(client.calls.first { $0.operation == .add }?.query)
        XCTAssertEqual(item[kSecAttrAccessGroup as String] as? String, "test")
        XCTAssertEqual(item[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertEqual(item[kSecAttrSynchronizable as String] as? Bool, false)
        let transport = ScriptedTransport { _ in
            .init(body: #"{"inboxLog":{"id":"saved"},"message":"Already saved in Links."}"#)
        }
        let model = SharedCapture(draft)
        let host = profile()
        for _ in 0..<2 {
            await model.send(to: host.route, lookup: { host }, api: PortOSAPIClient(transport: transport),
                             credentials: DemoCredentialStore(), store: store)
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/brain/capture")
        let body = try JSONDecoder().decode([String: String].self, from: XCTUnwrap(request.httpBody))
        XCTAssertEqual(body, ["text": "https://example.org/ideas", "note": "why this matters"])
        XCTAssertTrue(model.receipt?.contains("Already saved in Links.") == true)
        let pending = try await store.pending()
        XCTAssertTrue(pending.isEmpty)
    }

    func testDiscardExpirationRemovedAndRepointedHostNeverSend() async throws {
        let store = SharedDraftStore(client: InMemoryKeychainItemClient(), group: "test")
        let expired = try SharedDraft(text: "expired", now: Date(timeIntervalSince1970: 0))
        let valid = try SharedDraft(text: "current")
        try await store.save(expired)
        try await store.save(valid)
        let pending = try await store.pending()
        XCTAssertEqual(pending, [valid])
        let host = profile()
        let original = host.route
        let apiTransport = ScriptedTransport { _ in .init() }
        let api = PortOSAPIClient(transport: apiTransport)
        let model = SharedCapture(valid)
        await model.send(to: original, lookup: { nil }, api: api, credentials: DemoCredentialStore(), store: store)
        host.baseURLString = "https://other.invalid"
        await model.send(to: original, lookup: { host }, api: api, credentials: DemoCredentialStore(), store: store)
        try await store.discard(valid.id)
        await model.send(to: host.route, lookup: { host }, api: api, credentials: DemoCredentialStore(), store: store)
        let calls = await apiTransport.requests
        XCTAssertTrue(calls.isEmpty)
        XCTAssertNil(model.receipt)
    }

    func testLostResponseLeavesAnAttemptedTextDraftUntilExplicitRetry() async throws {
        let transport = LostShareResponse()
        let host = profile()
        let draft = try SharedDraft(text: "Selected text")
        let store = SharedDraftStore(client: InMemoryKeychainItemClient(), group: "test")
        try await store.save(draft)
        let model = SharedCapture(draft)
        await model.send(to: host.route, lookup: { host }, api: PortOSAPIClient(transport: transport),
                         credentials: DemoCredentialStore(), store: store)
        XCTAssertNil(model.receipt)
        XCTAssertNotNil(model.failure)
        let remaining = try await store.pending()
        XCTAssertEqual(remaining.first?.attempted, true)
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        let data = try XCTUnwrap(requests.first?.httpBody)
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: data), ["text": "Selected text"])
    }

    func testValidationAndPathComponents() async throws {
        XCTAssertNil(SharedDraft.link("file:///etc/hosts"))
        XCTAssertNil(SharedDraft.link("https://name:secret@example.org"))
        XCTAssertThrowsError(try SharedDraft(text: " "))
        XCTAssertThrowsError(try SharedDraft(text: String(repeating: "🌻", count: 5001)))
        XCTAssertThrowsError(try SharedDraft(text: "https://example.org", note: String(repeating: "x", count: 2001)))
        XCTAssertThrowsError(try SharedDraft(text: "selection", note: "note"))
        for invalid in ["", "..", ".", "x/../y", "%2F", "id?query", "id#fragment"] {
            XCTAssertThrowsError(try PortOSAPIClient.pathID(invalid))
        }
        XCTAssertEqual(try PortOSAPIClient.pathID("job:12-4"), "job:12-4")
    }

    func testNativeHandoffOnlyUsesTheDedicatedDraftGroup() async throws {
        let group = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "DraftAccessGroup") as? String)
        XCTAssertTrue(group.hasSuffix("net.shadowpuppet.PortDeck.shared-drafts"))
        let service = "PortDeckTests.\(UUID())"
        // Skips an unsigned local build, which cannot reach the access group.
        _ = try requireNativeKeychainAccessGroups(service: service, synchronizable: false)
        let reader = SharedDraftStore(group: group, service: service)
        let draft = try SharedDraft(text: "Native draft fixture")
        try await SharedDraftStore(group: group, service: service).save(draft)
        let drafts = try await reader.pending()
        try await reader.discard(draft.id)
        XCTAssertEqual(drafts, [draft])
    }
}

private actor LostShareResponse: HTTPTransport {
    private(set) var requests: [URLRequest] = []
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        throw URLError(.timedOut)
    }
}
