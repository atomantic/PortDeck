import XCTest
@testable import PortDeck

@MainActor
final class CaptureComposerModelTests: XCTestCase {
    func testOuterRejectionPreservesBrainDraft() async throws {
        try await assertRejected(body: #"{"ok":false,"result":{"ok":true,"summary":"Server refused capture"}}"#)
    }

    func testToolRejectionPreservesBrainDraft() async throws {
        try await assertRejected(body: #"{"ok":true,"result":{"ok":false,"summary":"Server refused capture"}}"#)
    }

    func testBrainRejectionWithoutUsefulSummaryHasFallback() async {
        for result in [#"{"ok":false}"#, #"{"ok":false,"summary":"  "}"#] {
            let model = draft()
            await submit(model, body: "{\"ok\":true,\"result\":\(result)}")
            assertRetained(model)
            XCTAssertNil(model.acceptedCapture)
            XCTAssertEqual(model.message?.0, "Could not capture to Brain.")
        }
    }

    func testAcceptedPaletteResponsesWithoutSummaryUseBrainFallback() async throws {
        for result in [#"{"ok":true}"#, "{}"] {
            let model = draft()
            let transport = CaptureTransport(status: 200, body: "{\"ok\":true,\"result\":\(result)}")
            await model.submit(to: instance, destination: .brain, date: date,
                               api: PortOSAPIClient(transport: transport), credentials: CaptureCredentials())
            XCTAssertEqual(model.message?.0, "Captured to Brain.")
            XCTAssertEqual(model.message?.1, .success)
            XCTAssertEqual(model.acceptedCapture?.summary, "Captured to Brain.")
            XCTAssertEqual(model.text, "")
            XCTAssertEqual(model.transcript, "")
            XCTAssertFalse(model.usedDictation)
            XCTAssertFalse(model.isSubmitting)
            try await assertRequest(transport)
        }
    }

    func testEmptyDraftAndInvalidURLLeaveDraftAndExistingReceiptUnchanged() async {
        for invalidURL in [false, true] {
            let model = draft()
            await submit(model, body: #"{"ok":true,"result":{"summary":"Already saved"}}"#)
            let originalSelection = model.selection
            let originalProfileID = model.acceptedCapture?.profileID
            model.text = invalidURL ? "New draft" : " \n\t "
            model.transcript = "New transcript"
            model.usedDictation = true
            let originalText = model.text
            let profile = instance
            if invalidURL {
                profile.baseURLString = "http://["
                XCTAssertNil(profile.baseURL)
            }
            let transport = CaptureTransport(status: 200, body: "{}")
            await model.submit(to: profile, destination: .dailyLog, date: date.addingTimeInterval(86_400),
                               api: PortOSAPIClient(transport: transport), credentials: CaptureCredentials(fails: true))

            let requestCount = await transport.requestCount
            XCTAssertEqual(requestCount, 0)
            XCTAssertEqual(model.text, originalText)
            XCTAssertEqual(model.transcript, "New transcript")
            XCTAssertTrue(model.usedDictation)
            XCTAssertEqual(model.selection, originalSelection)
            XCTAssertEqual(model.acceptedCapture?.profileID, originalProfileID)
            XCTAssertEqual(model.acceptedCapture?.summary, "Already saved")
            XCTAssertEqual(model.message?.0, "Already saved")
            XCTAssertEqual(model.message?.1, .success)
            XCTAssertFalse(model.isSubmitting)
        }
    }

    func testAcceptedAndLegacyPaletteResponsesClearBrainDraft() async throws {
        for result in [#"{"ok":true,"summary":"Saved"}"#, #"{"summary":"Saved"}"#] {
            let model = draft()
            let transport = CaptureTransport(status: 200, body: "{\"ok\":true,\"result\":\(result)}")
            await model.submit(to: instance, destination: .brain, date: date,
                               api: PortOSAPIClient(transport: transport), credentials: CaptureCredentials())
            XCTAssertEqual(model.text, "")
            XCTAssertEqual(model.transcript, "")
            XCTAssertFalse(model.usedDictation)
            XCTAssertFalse(model.isSubmitting)
            XCTAssertEqual(model.message?.0, "Saved")
            XCTAssertEqual(model.message?.1, .success)
            try await assertRequest(transport)
        }
    }

    func testHTTPAuthenticationAndDecodingFailuresRetainDraft() async {
        for destination in CaptureDestination.allCases {
            for response in [(503, #"{"error":"Unavailable"}"#), (401, #"{"error":"Unauthorized"}"#), (200, "not json")] {
                let model = draft()
                await submit(model, destination: destination, status: response.0, body: response.1)
                assertRetained(model)
                XCTAssertNil(model.acceptedCapture)
                XCTAssertFalse(model.message?.0.isEmpty ?? true)
            }
        }
    }

    func testLostConfirmationKeepsTheDraftAndAsksBeforeSendingAgain() async {
        let failures: [CaptureFailure] = [
            .network(.networkConnectionLost), .network(.timedOut), .network(.cannotDecodeContentData),
            .response(200, "not json"), .response(502, #"{"error":"TAILCAT_UNREACHABLE"}"#),
            .response(504, "Gateway Timeout")
        ]
        for destination in CaptureDestination.allCases {
            let place = destination == .dailyLog ? "Daily Log" : "Brain"
            for failure in failures {
                let model = draft()
                let profile = instance
                await send(model, to: profile, destination: destination, failure: failure)
                assertRetained(model)
                XCTAssertEqual(model.message?.0,
                               "No confirmation from Capture. This may already be saved. Check \(place) before sending again.")
                XCTAssertTrue(model.needsSendConfirmation(to: profile, destination: destination, date: date))
                // A later refusal does not settle whether the first send arrived.
                await send(model, to: profile, destination: destination, failure: .network(.cannotConnectToHost))
                XCTAssertTrue(model.needsSendConfirmation(to: profile, destination: destination, date: date))
            }
        }
    }

    func testFailuresThatSentNothingDoNotAsk() async {
        let failures: [CaptureFailure] = [
            .network(.cannotConnectToHost), .network(.cannotFindHost), .network(.notConnectedToInternet),
            .login(.timedOut), .login(.networkConnectionLost), .response(502, #"{"error":"Bad gateway"}"#)
        ]
        for destination in CaptureDestination.allCases {
            for failure in failures {
                let model = draft()
                let profile = instance
                await send(model, to: profile, destination: destination, failure: failure)
                assertRetained(model)
                XCTAssertFalse(model.message?.0.contains("may already be saved") ?? true)
                XCTAssertFalse(model.needsSendConfirmation(to: profile, destination: destination, date: date))
                if case .response = failure { continue }
                XCTAssertTrue(model.message?.0.hasPrefix("Could not reach") ?? false)
            }
        }
    }

    func testEditingOrRetargetingAnUnconfirmedDraftStopsAsking() async {
        let profile = instance
        let other = instance
        let nextDay = date.addingTimeInterval(86_400)
        let original = CaptureComposerModel.Selection(
            profileID: profile.localID, destination: .dailyLog, date: date, endpoint: profile.baseURLString
        )
        let changes: [(CaptureComposerModel) -> Void] = [
            { $0.text = "Edited"; $0.text = "  Remember this \n" },
            { $0.selection = .init(profileID: other.localID, destination: .dailyLog, date: self.date, endpoint: other.baseURLString)
              $0.selection = original },
            { $0.selection = .init(profileID: profile.localID, destination: .brain, date: self.date, endpoint: profile.baseURLString)
              $0.selection = original },
            { $0.selection = .init(profileID: profile.localID, destination: .dailyLog, date: nextDay, endpoint: profile.baseURLString)
              $0.selection = original }
        ]
        for change in changes {
            let model = draft()
            await send(model, to: profile, destination: .dailyLog, failure: .network(.timedOut))
            XCTAssertFalse(model.needsSendConfirmation(to: other, destination: .dailyLog, date: date))
            XCTAssertFalse(model.needsSendConfirmation(to: profile, destination: .brain, date: date))
            XCTAssertFalse(model.needsSendConfirmation(to: profile, destination: .dailyLog, date: nextDay))
            XCTAssertTrue(model.needsSendConfirmation(to: profile, destination: .dailyLog, date: date))
            change(model)
            XCTAssertFalse(model.needsSendConfirmation(to: profile, destination: .dailyLog, date: date))
        }
    }

    func testWhitespaceOnlyEditStillAsks() async {
        let model = draft()
        let profile = instance
        await send(model, to: profile, destination: .brain, failure: .network(.timedOut))
        model.text = "Remember this"
        XCTAssertTrue(model.needsSendConfirmation(to: profile, destination: .brain, date: date))
    }

    func testDailyLogHistoryAppendAsksForTheSameDayOnly() async {
        let model = draft()
        let profile = instance
        let api = PortOSAPIClient(transport: FailingCaptureTransport(failure: .network(.networkConnectionLost)))
        let response = await model.append(to: profile, captureDate: date, displayedDay: "2026-10-01",
                                          api: api, credentials: CaptureCredentials())
        XCTAssertNil(response)
        assertRetained(model)
        XCTAssertTrue(model.message?.0.contains("Check Daily Log") ?? false)
        XCTAssertTrue(model.needsSendConfirmation(to: profile, destination: .dailyLog, date: date, displayedDay: "2026-10-01"))
        XCTAssertFalse(model.needsSendConfirmation(to: profile, destination: .dailyLog, date: date, displayedDay: "2026-10-02"))
        // A second unconfirmed day does not release the first.
        _ = await model.append(to: profile, captureDate: date, displayedDay: "2026-10-02",
                               api: api, credentials: CaptureCredentials())
        for day in ["2026-10-01", "2026-10-02"] {
            XCTAssertTrue(model.needsSendConfirmation(to: profile, destination: .dailyLog, date: date, displayedDay: day))
        }
    }

    private func send(_ model: CaptureComposerModel, to profile: PortOSInstance,
                      destination: CaptureDestination, failure: CaptureFailure) async {
        await model.submit(to: profile, destination: destination, date: date,
                           api: PortOSAPIClient(transport: FailingCaptureTransport(failure: failure)),
                           credentials: CaptureCredentials())
    }

    func testCredentialFailureRetainsDraftWithoutRequest() async {
        let model = draft()
        let transport = CaptureTransport(status: 200, body: "{}")
        await model.submit(to: instance, destination: .brain, date: date,
                           api: PortOSAPIClient(transport: transport), credentials: CaptureCredentials(fails: true))
        assertRetained(model)
        let request = await transport.request
        XCTAssertNil(request)
    }

    func testTypedAndDictatedDailyLogUseStructuredAppendAndClearOnSuccess() async throws {
        for dictated in [false, true] {
            let model = draft()
            model.usedDictation = dictated
            let transport = gatedTransport(destination: .dailyLog, suspended: false)
            await model.submit(to: instance, destination: .dailyLog, date: date,
                               api: PortOSAPIClient(transport: transport), credentials: CaptureCredentials())
            XCTAssertEqual(model.text, "")
            XCTAssertEqual(model.transcript, "")
            XCTAssertFalse(model.usedDictation)
            XCTAssertEqual(model.message?.0, "Added to the daily log for 2026-10-24.")
            XCTAssertEqual(model.message?.1, .success)
            try await assertSnapshot(transport, destination: .dailyLog, dictated: dictated)
        }
    }

    func testDailyLogResponseForAnotherDayRetainsDraft() async {
        let model = draft()
        await submit(model, destination: .dailyLog, body: #"{"date":"2026-10-23","entry":"Remember this"}"#)
        assertRetained(model)
        XCTAssertNil(model.acceptedCapture)
    }

    func testSuspendedAcceptanceClearsUntouchedDraftAndPostsOriginalSnapshotExactlyOnce() async throws {
        for destination in CaptureDestination.allCases {
            for dictated in [false, true] {
                let model = draft()
                model.usedDictation = dictated
                let profile = instance
                let transport = gatedTransport(destination: destination)
                let api = PortOSAPIClient(transport: transport)
                let credentials = CaptureCredentials(expectedProfileID: profile.localID)
                let submission = Task {
                    await model.submit(to: profile, destination: destination, date: date,
                                       api: api, credentials: credentials)
                }
                await transport.waitUntilRequestStarts()
                XCTAssertTrue(model.isSubmitting)
                // A second send cannot create another request while the first owns submission.
                await model.submit(to: profile, destination: .brain, date: date,
                                   api: api, credentials: credentials)
                await transport.releaseRequest()
                await submission.value

                XCTAssertEqual(model.text, "")
                XCTAssertEqual(model.transcript, "")
                XCTAssertFalse(model.usedDictation)
                XCTAssertFalse(model.isSubmitting)
                XCTAssertEqual(model.acceptedCapture?.profileID, profile.localID)
                XCTAssertEqual(model.acceptedCapture?.destination, destination)
                XCTAssertEqual(model.acceptedCapture?.date, "2026-10-24")
                try await assertSnapshot(transport, destination: destination, dictated: dictated)
            }
        }
    }

    func testSameProfileTypingAndDictationPreserveNewDraftAfterAcceptance() async {
        for dictated in [false, true] {
            let model = draft()
            model.usedDictation = false
            let profile = instance
            let transport = gatedTransport()
            let submission = Task {
                await model.submit(to: profile, destination: .brain, date: date,
                                   api: PortOSAPIClient(transport: transport), credentials: CaptureCredentials())
            }
            await transport.waitUntilRequestStarts()
            if dictated {
                model.receiveTranscript("A newly dictated draft")
                model.usedDictation = true
            } else {
                model.text = "A newly typed draft"
            }
            let newText = model.text
            let newTranscript = model.transcript
            await transport.releaseRequest()
            await submission.value

            XCTAssertEqual(model.text, newText)
            XCTAssertEqual(model.transcript, newTranscript)
            XCTAssertEqual(model.usedDictation, dictated)
            XCTAssertEqual(model.acceptedCapture?.summary, "Saved")
            XCTAssertEqual(model.message?.1, .success)
        }
    }

    func testEachChangedThenRestoredDraftFieldStillBelongsToNewRevision() async {
        let edits: [(CaptureComposerModel) -> Void] = [
            { $0.text = "Temporary edit"; $0.text = "  Remember this \n" },
            { $0.transcript = "Temporary transcript"; $0.transcript = "Remember this" },
            { $0.usedDictation = false; $0.usedDictation = true }
        ]
        for edit in edits {
            let model = draft()
            let transport = gatedTransport()
            let submission = Task {
                await model.submit(to: instance, destination: .brain, date: date,
                                   api: PortOSAPIClient(transport: transport), credentials: CaptureCredentials())
            }
            await transport.waitUntilRequestStarts()
            edit(model)
            await transport.releaseRequest()
            await submission.value

            XCTAssertEqual(model.text, "  Remember this \n")
            XCTAssertEqual(model.transcript, "Remember this")
            XCTAssertTrue(model.usedDictation)
            XCTAssertEqual(model.message?.1, .success)
        }
    }

    func testProfileDestinationAndDateSwitchesPreserveDraftAndOriginalReceipt() async throws {
        for change in 0..<3 {
            for restoreSelection in [false, true] {
                let model = draft()
                let profile = instance
                let original = CaptureComposerModel.Selection(profileID: profile.localID, destination: .dailyLog, date: date)
                let transport = gatedTransport(destination: .dailyLog)
                let submission = Task {
                    await model.submit(to: profile, destination: .dailyLog, date: date,
                                       api: PortOSAPIClient(transport: transport), credentials: CaptureCredentials())
                }
                await transport.waitUntilRequestStarts()
                model.selection = .init(
                    profileID: change == 0 ? UUID() : profile.localID,
                    destination: change == 1 ? .brain : .dailyLog,
                    date: change == 2 ? date.addingTimeInterval(86_400) : date
                )
                if restoreSelection { model.selection = original }
                model.text = "New target draft"
                await transport.releaseRequest()
                await submission.value

                XCTAssertEqual(model.text, "New target draft")
                XCTAssertEqual(model.transcript, "Remember this")
                XCTAssertTrue(model.usedDictation)
                XCTAssertEqual(model.acceptedCapture?.profileID, profile.localID)
                XCTAssertEqual(model.acceptedCapture?.profileName, "Capture")
                XCTAssertEqual(model.acceptedCapture?.destination, .dailyLog)
                XCTAssertEqual(model.acceptedCapture?.date, "2026-10-24")
                XCTAssertEqual(model.acceptedCapture?.attribution, "Capture · Daily Log for 2026-10-24")
                XCTAssertEqual(model.acceptedCapture?.summary, "Added to the daily log for 2026-10-24.")
                try await assertSnapshot(transport, destination: .dailyLog, dictated: true)
                // Selection changes after completion also retain the accepted receipt.
                model.selection = .init(profileID: UUID(), destination: .brain, date: date)
                XCTAssertEqual(model.acceptedCapture?.attribution, "Capture · Daily Log for 2026-10-24")
            }
        }
    }

    func testSelectionChangeWithoutTextEditPreservesSubmittedDraftAsCurrentDraft() async {
        let model = draft()
        let profile = instance
        let transport = gatedTransport()
        let submission = Task {
            await model.submit(to: profile, destination: .brain, date: date,
                               api: PortOSAPIClient(transport: transport), credentials: CaptureCredentials())
        }
        await transport.waitUntilRequestStarts()
        let original = model.selection
        model.selection = .init(profileID: UUID(), destination: .dailyLog, date: date)
        model.selection = original
        await transport.releaseRequest()
        await submission.value

        XCTAssertEqual(model.text, "  Remember this \n")
        XCTAssertEqual(model.transcript, "Remember this")
        XCTAssertTrue(model.usedDictation)
    }

    func testChangedThenRestoredSelectionKeepsInFlightSlotAndOriginalReceiptAcrossAllRoutes() async {
        for destination in CaptureDestination.allCases {
            for dictated in [false, true] {
                let model = draft()
                model.usedDictation = dictated
                let profile = instance
                let transport = gatedTransport(destination: destination)
                let api = PortOSAPIClient(transport: transport)
                let submission = Task {
                    await model.submit(to: profile, destination: destination, date: date,
                                       api: api, credentials: CaptureCredentials())
                }
                await transport.waitUntilRequestStarts()
                let original = model.selection
                model.selection = .init(profileID: UUID(), destination: .dailyLog, date: date.addingTimeInterval(86_400))
                model.selection = original
                XCTAssertTrue(model.isSubmitting)
                await model.submit(to: profile, destination: destination, date: date,
                                   api: api, credentials: CaptureCredentials())
                await transport.releaseRequest()
                await submission.value

                XCTAssertEqual(model.text, "  Remember this \n")
                XCTAssertEqual(model.transcript, "Remember this")
                XCTAssertEqual(model.usedDictation, dictated)
                XCTAssertFalse(model.isSubmitting)
                XCTAssertEqual(model.acceptedCapture?.profileID, profile.localID)
                XCTAssertEqual(model.acceptedCapture?.destination, destination)
                XCTAssertEqual(model.acceptedCapture?.date, "2026-10-24")
                XCTAssertEqual(model.message?.1, .success)
                let count = await transport.requestCount
                XCTAssertEqual(count, 1)
            }
        }
    }

    private func gatedTransport(destination: CaptureDestination = .brain, suspended: Bool = true) -> CaptureTransport {
        let body = destination == .dailyLog
            ? #"{"date":"2026-10-24","entry":"Remember this"}"#
            : #"{"ok":true,"result":{"ok":true,"summary":"Saved"}}"#
        return CaptureTransport(status: 200, body: body, suspended: suspended)
    }

    private func assertSnapshot(_ transport: CaptureTransport, destination: CaptureDestination, dictated: Bool) async throws {
        let count = await transport.requestCount
        XCTAssertEqual(count, 1)
        if destination == .dailyLog {
            let request = await transport.request
            XCTAssertEqual(request?.url?.host, "capture.example")
            XCTAssertEqual(request?.url?.path, "/api/brain/daily-log/2026-10-24/append")
            XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), "Bearer capture-session")
            let body = try XCTUnwrap(request?.httpBody)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(json["text"] as? String, "Remember this")
            XCTAssertEqual(json["source"] as? String, dictated ? "voice" : "text")
        } else {
            try await assertRequest(transport)
        }
    }

    private func assertRejected(body: String) async throws {
        let model = draft()
        let transport = CaptureTransport(status: 200, body: body)
        await model.submit(to: instance, destination: .brain, date: date,
                           api: PortOSAPIClient(transport: transport), credentials: CaptureCredentials())
        assertRetained(model)
        XCTAssertEqual(model.message?.0, "Server refused capture")
        try await assertRequest(transport)
    }

    private func assertRetained(_ model: CaptureComposerModel, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(model.text, "  Remember this \n", file: file, line: line)
        XCTAssertEqual(model.transcript, "Remember this", file: file, line: line)
        XCTAssertTrue(model.usedDictation, file: file, line: line)
        XCTAssertEqual(model.message?.1, .error, file: file, line: line)
        XCTAssertFalse(model.isSubmitting, file: file, line: line)
    }

    private func assertRequest(_ transport: CaptureTransport) async throws {
        let request = await transport.request
        XCTAssertEqual(request?.url?.host, "capture.example")
        XCTAssertEqual(request?.url?.path, "/api/palette/action/brain_capture")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), "Bearer capture-session")
        let body = try XCTUnwrap(request?.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let args = try XCTUnwrap(json["args"] as? [String: Any])
        XCTAssertEqual(args["text"] as? String, "Remember this")
    }

    private func submit(_ model: CaptureComposerModel, destination: CaptureDestination = .brain, status: Int = 200, body: String) async {
        await model.submit(to: instance, destination: destination, date: date,
                           api: PortOSAPIClient(transport: CaptureTransport(status: status, body: body)), credentials: CaptureCredentials())
    }

    private func draft() -> CaptureComposerModel {
        let model = CaptureComposerModel()
        model.text = "  Remember this \n"
        model.transcript = "Remember this"
        model.usedDictation = true
        return model
    }

    private var date: Date {
        Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 10, day: 24, hour: 12))!
    }
    private var instance: PortOSInstance {
        PortOSInstance(baseURL: URL(string: "https://capture.example:5555")!,
                       health: PortOSHealth(status: "ok", hostname: "capture", instanceID: "capture", name: "Capture", authRequired: true))
    }
}

struct CaptureCredentials: CredentialStore {
    var fails = false
    var expectedProfileID: UUID?
    func password(for instanceID: UUID) throws -> String? {
        if fails { throw CredentialStoreError.invalidData }
        return expectedProfileID == nil || expectedProfileID == instanceID ? "fake-password" : "wrong-profile"
    }
    func setPassword(_ password: String, for instanceID: UUID) throws {}
    func removePassword(for instanceID: UUID) throws {}
    func migratePasswords(for instanceIDs: [UUID], toICloud: Bool) throws {}
}

private enum CaptureFailure {
    case network(URLError.Code)
    case login(URLError.Code)
    case response(Int, String)
}

private struct FailingCaptureTransport: HTTPTransport {
    let failure: CaptureFailure

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let isLogin = request.url?.path == "/api/auth/login"
        if case .login(let code) = failure { throw URLError(code) }
        if isLogin { return OperatorSessionFixture.login(request, token: "capture-session") }
        switch failure {
        case .network(let code), .login(let code): throw URLError(code)
        case .response(let status, let body):
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
        }
    }
}

private actor CaptureTransport: HTTPTransport {
    let status: Int
    let body: String
    let suspended: Bool
    private(set) var request: URLRequest?
    private(set) var requestCount = 0
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var release: CheckedContinuation<Void, Never>?

    init(status: Int, body: String, suspended: Bool = false) {
        self.status = status
        self.body = body
        self.suspended = suspended
    }

    func waitUntilRequestStarts() async {
        if request != nil { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseRequest() {
        release?.resume()
        release = nil
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        // The operator-session login is not a capture request.
        if request.url?.path == "/api/auth/login" { return OperatorSessionFixture.login(request, token: "capture-session") }
        self.request = request
        requestCount += 1
        if suspended && requestCount == 1 {
            await withCheckedContinuation { continuation in
                release = continuation
                startWaiters.forEach { $0.resume() }
                startWaiters.removeAll()
            }
        }
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
}
