import Security
import XCTest
@testable import PortDeck

@MainActor
final class CaptureDraftStoreTests: XCTestCase {
    private let client = InMemoryKeychainItemClient()
    private var store: CaptureDraftStore { CaptureDraftStore(client: client, service: "test", accessGroup: "group") }

    func testSaveRestoresTextDestinationAndDictationInADeviceOnlyItem() async throws {
        let composer = launch()
        composer.text = "First"
        composer.saveDraft()
        composer.text = "Dictated note"
        composer.usedDictation = true
        composer.selection = .init(profileID: nil, destination: .dailyLog, date: .now)
        composer.saveDraft()

        let item = try XCTUnwrap(client.attributes(service: "test", account: "draft", synchronizable: false, accessGroup: "group"))
        XCTAssertEqual(item[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertNil(client.attributes(service: "test", account: "draft", synchronizable: true))

        let restored = CaptureComposerModel()
        XCTAssertEqual(restored.restoreDraft(from: store), .dailyLog)
        XCTAssertEqual(restored.text, "Dictated note")
        XCTAssertTrue(restored.usedDictation)
        XCTAssertNil(restored.message)

        let transport = DraftTransport(store: store, body: #"{"date":"2026-10-24","entry":"Dictated note"}"#)
        await send(restored, destination: .dailyLog, transport: transport)
        let source = await transport.source
        XCTAssertEqual(source, "voice")
        XCTAssertNil(try store.load())
    }

    func testClearedDraftDoesNotComeBack() throws {
        let composer = launch()
        composer.text = "Discard me"
        composer.saveDraft()
        composer.text = "  \n"
        XCTAssertNil(try store.load())
    }

    func testRestoreKeepsTextAlreadyInTheEditor() throws {
        try store.save(CaptureDraft(text: "Old", destination: .dailyLog, usedDictation: true, sendInProgress: false))
        let composer = CaptureComposerModel()
        composer.text = "Newer"
        XCTAssertNil(composer.restoreDraft(from: store))
        XCTAssertEqual(composer.text, "Newer")
        XCTAssertFalse(composer.usedDictation)
    }

    func testSendMarksTheDraftInProgressAndSuccessDeletesIt() async throws {
        let composer = launch()
        composer.text = "Send me"
        let transport = DraftTransport(store: store, body: #"{"ok":true,"result":{}}"#)
        await send(composer, transport: transport)
        let duringSend = await transport.storedDuringSend
        XCTAssertEqual(duringSend?.sendInProgress, true)
        XCTAssertEqual(duringSend?.text, "Send me")
        XCTAssertNil(try store.load())
    }

    func testTextTypedDuringASendIsNotMarkedAsSent() async throws {
        let composer = launch()
        composer.text = "Send me"
        let transport = DraftTransport(store: store, body: #"{"ok":true,"result":{}}"#) { [store] in
            await MainActor.run {
                composer.text = "Typed later"
                composer.saveDraft()
                XCTAssertEqual(try? store.load()?.sendInProgress, false)
            }
        }
        await send(composer, transport: transport)
        XCTAssertEqual(try store.load()?.text, "Typed later")
    }

    func testFailedSendKeepsTheDraftNoLongerInProgress() async throws {
        let composer = launch()
        composer.text = "Keep me"
        await send(composer, transport: DraftTransport(store: store, body: #"{"ok":false,"result":{}}"#))
        XCTAssertEqual(try store.load()?.text, "Keep me")
        XCTAssertEqual(try store.load()?.sendInProgress, false)
    }

    func testUnconfirmedSendIsStillAskedAboutAfterRelaunch() async throws {
        let composer = launch()
        composer.text = "Maybe sent"
        // An unreadable success response leaves the outcome unknown.
        await send(composer, transport: DraftTransport(store: store, body: "not json"))
        XCTAssertEqual(try store.load()?.sendInProgress, true)

        let restored = launch()
        let instance = PortOSInstance(
            baseURL: URL(string: "https://capture.example:5555")!,
            health: PortOSHealth(status: "ok", hostname: "capture", instanceID: "capture", name: "Capture", authRequired: true)
        )
        XCTAssertTrue(restored.needsSendConfirmation(to: instance, destination: .brain, date: .now))
        restored.text = "Edited"
        XCTAssertFalse(restored.needsSendConfirmation(to: instance, destination: .brain, date: .now))
        restored.saveDraft()
        XCTAssertFalse(launch().needsSendConfirmation(to: instance, destination: .brain, date: .now))
    }

    func testInterruptedSendWarnsOnEveryLaunchUntilResolved() throws {
        try store.save(CaptureDraft(text: "Maybe sent", destination: .brain, usedDictation: false, sendInProgress: true))
        for _ in 0..<2 {
            let composer = launch()
            XCTAssertEqual(composer.text, "Maybe sent")
            XCTAssertEqual(composer.message?.0.contains("may already have been sent"), true)
            composer.saveDraft()
        }
    }

    func testFailedReadKeepsTheStoredDraftAndRetries() throws {
        try store.save(CaptureDraft(text: "Locked", destination: .brain, usedDictation: false, sendInProgress: false))
        client.failures = [.init(operation: .read, status: errSecInteractionNotAllowed)]
        let composer = launch()
        composer.saveDraft()
        XCTAssertEqual(composer.text, "")
        XCTAssertEqual(composer.restoreDraft(from: store), .brain)
        XCTAssertEqual(composer.text, "Locked")
    }

    func testFailedWriteKeepsTheEditorAndReportsIt() throws {
        let composer = launch()
        composer.text = "Still here"
        client.failures = [.init(operation: .add, status: errSecInteractionNotAllowed)]
        composer.saveDraft()
        XCTAssertEqual(composer.text, "Still here")
        XCTAssertEqual(composer.message?.1, .error)
        XCTAssertNil(try store.load())
    }

    func testWithoutAStoreNothingTouchesTheKeychain() async {
        let composer = CaptureComposerModel()
        XCTAssertNil(composer.restoreDraft(from: nil))
        composer.text = "Demo"
        composer.saveDraft()
        await send(composer, transport: DraftTransport(store: nil, body: #"{"ok":true,"result":{}}"#))
        XCTAssertTrue(client.calls.isEmpty)
    }

    func testNativeKeychainRoundTrip() throws {
        let service = "net.shadowpuppet.PortDeckTests.capture-draft.\(UUID().uuidString)"
        let groups = try requireNativeKeychainAccessGroups(service: service, synchronizable: false)
        let native = CaptureDraftStore(service: service, accessGroup: groups.privateGroup)
        defer { try? native.clear() }

        try native.save(CaptureDraft(text: "One", destination: .brain, usedDictation: false, sendInProgress: false))
        let updated = CaptureDraft(text: "Two", destination: .dailyLog, usedDictation: true, sendInProgress: true)
        try native.save(updated)
        XCTAssertEqual(try native.load(), updated)
        try native.clear()
        XCTAssertNil(try native.load())
    }

    private func launch() -> CaptureComposerModel {
        let composer = CaptureComposerModel()
        _ = composer.restoreDraft(from: store)
        return composer
    }

    private func send(_ composer: CaptureComposerModel, destination: CaptureDestination = .brain, transport: DraftTransport) async {
        let date = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 10, day: 24, hour: 12))!
        let instance = PortOSInstance(
            baseURL: URL(string: "https://capture.example:5555")!,
            health: PortOSHealth(status: "ok", hostname: "capture", instanceID: "capture", name: "Capture", authRequired: true)
        )
        await composer.submit(to: instance, destination: destination, date: date,
                              api: PortOSAPIClient(transport: transport), credentials: CaptureCredentials())
    }
}

/// Records what the store holds while the capture request is in flight.
private actor DraftTransport: HTTPTransport {
    let store: CaptureDraftStore?
    let body: String
    private(set) var storedDuringSend: CaptureDraft?
    private(set) var source: String?

    private let duringSend: (@Sendable () async -> Void)?

    init(store: CaptureDraftStore?, body: String, duringSend: (@Sendable () async -> Void)? = nil) {
        self.store = store
        self.body = body
        self.duringSend = duringSend
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        if request.url?.path == "/api/auth/login" { return OperatorSessionFixture.login(request, token: "capture-session") }
        storedDuringSend = try store?.load()
        await duringSend?()
        let json = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        source = json?["source"] as? String
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
}
