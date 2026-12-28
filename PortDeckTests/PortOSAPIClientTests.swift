import XCTest
import Network
@testable import PortDeck

final class PortOSAPIClientTests: XCTestCase {
    func testDiscoveryUsesPublicHealthWithoutAuthorization() async throws {
        let transport = MockTransport(statusCode: 200, body: """
        {
          "status": "ok",
          "hostname": "studio",
          "instanceId": "instance-1",
          "name": "Studio",
          "authRequired": true,
          "scheme": "https",
          "version": "1.2.3"
        }
        """)
        let client = PortOSAPIClient(transport: transport)
        let health = try await client.discover(baseURL: baseURL)

        XCTAssertEqual(health.name, "Studio")
        XCTAssertTrue(health.authRequired)
        let request = await transport.capturedRequest
        XCTAssertEqual(request?.url?.path, "/api/system/health")
        XCTAssertNil(request?.value(forHTTPHeaderField: "Authorization"))
    }

    func testOlderHealthResponseFallsBackWithoutNewFields() async throws {
        let transport = MockTransport(statusCode: 200, body: """
        { "status": "ok", "hostname": "legacy-host", "version": "1.0.0" }
        """)
        let health = try await PortOSAPIClient(transport: transport).discover(baseURL: baseURL)
        XCTAssertEqual(health.name, "legacy-host")
        XCTAssertFalse(health.authRequired)
        XCTAssertFalse(health.authRequiredWasReported)
    }

    func testTopologySendsOperatorSessionInsteadOfBasic() async throws {
        let transport = MockTransport(statusCode: 200, body: "{ \"self\": null, \"peers\": [] }")
        let client = PortOSAPIClient(transport: transport)
        _ = try await client.topology(baseURL: baseURL, password: "secret")

        let request = await transport.capturedRequest
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), "Bearer session-token")
    }

    func testPaletteManifestRequestsActionsOnlyAndOtherRequestsHaveNoQuery() async throws {
        let manifestTransport = MockTransport(statusCode: 200, body: "{ \"actions\": [] }")
        _ = try await PortOSAPIClient(transport: manifestTransport).paletteManifest(baseURL: baseURL, password: nil)
        let manifestRequest = try await XCTUnwrapAsync(await manifestTransport.capturedRequest)
        XCTAssertEqual(manifestRequest.url?.absoluteString, "https://studio.tail123.ts.net:5555/api/palette/manifest?actionsOnly=1")

        let topologyTransport = MockTransport(statusCode: 200, body: "{ \"self\": null, \"peers\": [] }")
        _ = try await PortOSAPIClient(transport: topologyTransport).topology(baseURL: baseURL, password: nil)
        let topologyRequest = try await XCTUnwrapAsync(await topologyTransport.capturedRequest)
        XCTAssertNil(topologyRequest.url?.query)
        XCTAssertFalse(topologyRequest.url!.absoluteString.contains("?"))
    }

    func testActionsOnlyAndLegacyFullManifestsDecodeToTheSameActions() async throws {
        let actions = """
        [{ "id": "brain_capture", "label": "Capture", "section": "Brain", "description": "Save a thought",
           "parameters": { "type": "object", "properties": {}, "required": [] } }]
        """
        let actionsOnly = MockTransport(statusCode: 200, body: "{ \"actions\": \(actions) }")
        let legacy = MockTransport(statusCode: 200, body: """
        { "nav": [{ "id": "nav.home", "label": "Home", "path": "/" }], "actions": \(actions) }
        """)
        let trimmed = try await PortOSAPIClient(transport: actionsOnly).paletteManifest(baseURL: baseURL, password: nil)
        let full = try await PortOSAPIClient(transport: legacy).paletteManifest(baseURL: baseURL, password: nil)
        XCTAssertEqual(trimmed.actions.map(\.id), ["brain_capture"])
        XCTAssertEqual(trimmed.actions, full.actions)
    }

    func testUnauthorizedResponseMapsToCredentialError() async {
        let transport = MockTransport(statusCode: 401, body: "{ \"error\": \"Unauthorized\" }")
        do {
            _ = try await PortOSAPIClient(transport: transport).topology(baseURL: baseURL, password: "wrong")
            XCTFail("Expected authentication error")
        } catch {
            XCTAssertEqual(error as? PortOSAPIError, .authenticationRequired)
        }
    }

    func testActionPostsPaletteEnvelope() async throws {
        let transport = MockTransport(statusCode: 200, body: """
        { "ok": true, "result": { "ok": true, "summary": "Captured" } }
        """)
        let response = try await PortOSAPIClient(transport: transport).invokeAction(
            id: "brain_capture",
            arguments: ["text": .string("Remember milk")],
            baseURL: baseURL,
            password: nil
        )
        XCTAssertEqual(response.result.summary, "Captured")
        let request = await transport.capturedRequest
        XCTAssertEqual(request?.httpMethod, "POST")
        XCTAssertEqual(request?.url?.path, "/api/palette/action/brain_capture")
        let body = try XCTUnwrap(request?.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let args = try XCTUnwrap(json["args"] as? [String: Any])
        XCTAssertEqual(args["text"] as? String, "Remember milk")
    }

    func testOnlyActionsAndPeerSyncAllowLongRunningResponses() async throws {
        let transport = ScriptedTransport { request in
            switch request.url?.path {
            case "/api/auth/login": .init(headers: ["Set-Cookie": "portos_auth=session; Path=/"])
            case "/api/palette/action/ui_ask": .init(body: #"{"ok":true,"result":{"ok":true}}"#)
            case "/api/instances": .init(body: #"{"self":null,"peers":[]}"#)
            default: .init(body: "{}")
            }
        }
        let client = PortOSAPIClient(transport: transport)

        _ = try await client.invokeAction(id: "ui_ask", arguments: [:], baseURL: baseURL, password: "secret")
        _ = try await client.sync(peerID: "peer-1", baseURL: baseURL, password: "secret")
        _ = try await client.topology(baseURL: baseURL, password: "secret")
        _ = try await client.invokeAction(id: "ui_ask", arguments: [:], baseURL: baseURL, password: nil)

        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.url?.path ?? "" }, [
            "/api/auth/login", "/api/palette/action/ui_ask", "/api/instances/peers/peer-1/sync",
            "/api/instances", "/api/palette/action/ui_ask"
        ])
        XCTAssertEqual(requests.map(\.timeoutInterval), [15, 330, 330, 15, 330])
    }

    func testTimedOutActionOrSyncSaysWorkMayStillBeRunning() async {
        let client = PortOSAPIClient(transport: FailingTransport(code: .timedOut))
        for operation in [
            { _ = try await client.invokeAction(id: "ui_ask", arguments: [:], baseURL: self.baseURL, password: nil) },
            { _ = try await client.sync(peerID: "peer-1", baseURL: self.baseURL, password: nil) }
        ] {
            do {
                try await operation()
                XCTFail("Expected a timeout")
            } catch {
                XCTAssertEqual(error as? PortOSAPIError, .outcomeUnknown)
                XCTAssertTrue(error.localizedDescription.contains("may still be working"))
            }
        }
    }

    func testOtherFailuresStillReportAnUnreachableInstance() async {
        let timedOut = PortOSAPIClient(transport: FailingTransport(code: .timedOut))
        let refused = PortOSAPIClient(transport: FailingTransport(code: .cannotConnectToHost))
        for operation in [
            { _ = try await timedOut.topology(baseURL: self.baseURL, password: nil) },
            { _ = try await timedOut.login(baseURL: self.baseURL, password: "secret") },
            { _ = try await refused.invokeAction(id: "ui_ask", arguments: [:], baseURL: self.baseURL, password: nil) }
        ] {
            do {
                try await operation()
                XCTFail("Expected a network failure")
            } catch {
                guard case .unreachable = error as? PortOSAPIError else {
                    XCTFail("Expected unreachable, got \(error)")
                    continue
                }
            }
        }
    }

    func testRemoteDesktopSessionUsesAuthenticatedInstanceEndpoint() async throws {
        let transport = MockTransport(statusCode: 201, body: """
        { "viewerPath": "/remote-desktop?token=example-token", "expiresAt": "2030-01-01T00:00:00Z" }
        """)
        let client = PortOSAPIClient(transport: transport)

        _ = try await client.createRemoteDesktopSession(baseURL: baseURL, password: "secret")

        let request = await transport.capturedRequest
        XCTAssertEqual(request?.httpMethod, "POST")
        XCTAssertEqual(request?.url?.path, "/api/remote-desktop/sessions")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), "Bearer session-token")
    }

    func testAssignableInstancesUsesAuthenticatedSelectedHostAndEnvelope() async throws {
        let transport = MockTransport(statusCode: 200, body: """
        { "instances": [{ "instanceId": "runner-1", "name": "Studio", "isSelf": true }] }
        """)

        let response = try await PortOSAPIClient(transport: transport)
            .assignableInstances(baseURL: baseURL, password: "secret")

        XCTAssertEqual(response.instances, [AssignableInstance(instanceID: "runner-1", name: "Studio", isSelf: true)])
        let request = await transport.capturedRequest
        XCTAssertEqual(request?.url?.host, "studio.tail123.ts.net")
        XCTAssertEqual(request?.url?.path, "/api/instances/assignable")
        XCTAssertEqual(request?.value(forHTTPHeaderField: "Authorization"), "Bearer session-token")
    }

    func testCreateTaskTrimsAtCallerAndPropagatesExactServerTarget() async throws {
        let transport = MockTransport(statusCode: 200, body: #"{"id":"task-123","status":"pending"}"#)

        let task = try await PortOSAPIClient(transport: transport).createTask(
            description: "Ship the native composer",
            targetInstanceID: "server-runner-9",
            baseURL: baseURL,
            password: "secret"
        )

        XCTAssertEqual(task, CreatedTask(id: "task-123", status: "pending"))
        let request = await transport.capturedRequest
        XCTAssertEqual(request?.httpMethod, "POST")
        XCTAssertEqual(request?.url?.path, "/api/cos/tasks")
        let body = try XCTUnwrap(request?.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["description"] as? String, "Ship the native composer")
        XCTAssertEqual(json["type"] as? String, "user")
        XCTAssertEqual(json["targetInstanceId"] as? String, "server-runner-9")
    }

    func testCreateTaskOmitsTargetForAnyInstance() async throws {
        let transport = MockTransport(statusCode: 200, body: #"{"id":"task-124","status":"pending"}"#)

        _ = try await PortOSAPIClient(transport: transport).createTask(
            description: "Unpinned work",
            targetInstanceID: nil,
            baseURL: baseURL,
            password: nil
        )

        let request = await transport.capturedRequest
        let body = try XCTUnwrap(request?.httpBody)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["targetInstanceId"])
    }

    func testCancellationIsNotConvertedToUnreachable() async {
        let client = PortOSAPIClient(transport: CancellationTransport())

        do {
            _ = try await client.discover(baseURL: baseURL)
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    // MARK: Operator sessions

    func testLoginPostsJSONPasswordWithoutBasicAndReadsPortScopedCookie() async throws {
        let transport = ScriptedTransport { _ in
            .init(headers: ["Set-Cookie": "portos_auth_5555=scoped-token; HttpOnly; SameSite=Strict; Path=/"],
                  body: #"{"authenticated":true}"#)
        }
        let client = PortOSAPIClient(transport: transport)

        let token = try await client.login(baseURL: baseURL, password: "secret")

        XCTAssertEqual(token, "scoped-token")
        let request = try await XCTUnwrapAsync(await transport.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/auth/login")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertFalse(request.httpShouldHandleCookies)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String])
        XCTAssertEqual(json, ["password": "secret"])
        let stored = await client.sessions.token(for: baseURL.absoluteString)
        XCTAssertEqual(stored, "scoped-token")
    }

    func testLoginReadsLegacyCookieAndSkipsClearedOne() async throws {
        for header in [
            "portos_auth=legacy-token; HttpOnly; SameSite=Strict; Path=/",
            "portos_auth=; Max-Age=0; Path=/, portos_auth_5555=scoped%2Btoken; HttpOnly; Path=/"
        ] {
            let transport = ScriptedTransport { _ in .init(headers: ["Set-Cookie": header]) }
            let token = try await PortOSAPIClient(transport: transport).login(baseURL: baseURL, password: "secret")
            XCTAssertEqual(token, header.hasPrefix("portos_auth=legacy") ? "legacy-token" : "scoped+token")
        }
    }

    func testLoginWithoutSessionCookieIsAnError() async {
        let transport = ScriptedTransport { _ in .init(body: #"{"authenticated":true}"#) }
        do {
            try await PortOSAPIClient(transport: transport).login(baseURL: baseURL, password: "secret")
            XCTFail("Expected a missing-session error")
        } catch {
            XCTAssertEqual(error as? PortOSAPIError, .missingSession)
        }
    }

    func testReadsAndWritesSendBearerAfterOneLazyLoginAndNeverBasic() async throws {
        let transport = sessionTransport { request, _ in
            request.url?.path == "/api/cos/tasks"
                ? .init(body: #"{"id":"task-1","status":"pending"}"#)
                : .init(body: #"{"self":null,"peers":[]}"#)
        }
        let client = PortOSAPIClient(transport: transport)

        _ = try await client.topology(baseURL: baseURL, password: "secret")
        _ = try await client.createTask(description: "work", targetInstanceID: nil, baseURL: baseURL, password: "secret")

        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.url?.path ?? "" }, ["/api/auth/login", "/api/instances", "/api/cos/tasks"])
        XCTAssertEqual(requests.dropFirst().map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer t", "Bearer t"])
        XCTAssertFalse(requests.contains { $0.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic") == true })
    }

    func testExpiredSessionTriggersExactlyOneLoginAndOneRetry() async throws {
        let transport = sessionTransport(token: "fresh") { request, bearer in
            bearer == "Bearer fresh" ? .init(body: #"{"self":null,"peers":[]}"#) : .init(status: 401, body: #"{"error":"Authentication required","code":"AUTH_REQUIRED"}"#)
        }
        let client = PortOSAPIClient(transport: transport)
        await client.sessions.seed("expired", for: baseURL.absoluteString)

        _ = try await client.topology(baseURL: baseURL, password: "secret")

        let requests = await transport.requests
        XCTAssertEqual(requests.map { $0.url?.path ?? "" }, ["/api/instances", "/api/auth/login", "/api/instances"])
        XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer expired", nil, "Bearer fresh"])
        let stored = await client.sessions.token(for: baseURL.absoluteString)
        XCTAssertEqual(stored, "fresh")
    }

    func testSecondUnauthorizedResponseSurfacesAuthenticationRequired() async {
        let transport = sessionTransport(token: "fresh") { _, _ in
            .init(status: 401, body: #"{"error":"Authentication required","code":"AUTH_REQUIRED"}"#)
        }
        let client = PortOSAPIClient(transport: transport)
        await client.sessions.seed("expired", for: baseURL.absoluteString)

        do {
            _ = try await client.createTask(description: "work", targetInstanceID: nil, baseURL: baseURL, password: "secret")
            XCTFail("Expected authentication error")
        } catch {
            XCTAssertEqual(error as? PortOSAPIError, .authenticationRequired)
        }
        let logins = await transport.logins
        let paths = await transport.paths
        XCTAssertEqual(logins, 1)
        XCTAssertEqual(paths, ["/api/cos/tasks", "/api/auth/login", "/api/cos/tasks"])
        let stored = await client.sessions.token(for: baseURL.absoluteString)
        XCTAssertNil(stored)
    }

    func testFreshSessionRejectedOnceIsNotRetried() async {
        let transport = sessionTransport { _, _ in .init(status: 401, body: #"{"code":"AUTH_REQUIRED"}"#) }
        do {
            _ = try await PortOSAPIClient(transport: transport).topology(baseURL: baseURL, password: "secret")
            XCTFail("Expected authentication error")
        } catch {
            XCTAssertEqual(error as? PortOSAPIError, .authenticationRequired)
        }
        let paths = await transport.paths
        XCTAssertEqual(paths, ["/api/auth/login", "/api/instances"])
    }

    func testOperatorForbiddenIsNotRetriedNorACredentialFailure() async throws {
        for code in ["HOST_CONTROL_FORBIDDEN", "PEER_SETTINGS_OPERATOR_REQUIRED"] {
            let transport = sessionTransport { _, _ in
                .init(status: 403, body: #"{"error":"Operator session required for this change","code":"\#(code)"}"#)
            }
            let client = PortOSAPIClient(transport: transport)
            do {
                _ = try await client.connect(peerID: "peer-1", baseURL: baseURL, password: "secret")
                XCTFail("Expected forbidden")
            } catch {
                let apiError = try XCTUnwrap(error as? PortOSAPIError)
                XCTAssertEqual(apiError, .forbidden(code: code, message: "Operator session required for this change"))
                XCTAssertNotEqual(apiError, .authenticationRequired)
                XCTAssertEqual(error.localizedDescription, "Operator session required for this change")

                let instance = PortOSInstance(baseURL: baseURL, health: PortOSHealth(status: "ok", hostname: "studio", name: "Studio", authRequired: true))
                instance.markFailure(error)
                XCTAssertEqual(instance.connectionState, .online)
                XCTAssertEqual(instance.lastError, "Operator session required for this change")
            }
            let paths = await transport.paths
            XCTAssertEqual(paths, ["/api/auth/login", "/api/instances/peers/peer-1/connect"])
            let stored = await client.sessions.token(for: baseURL.absoluteString)
            XCTAssertEqual(stored, "t", "A refusal must not discard a valid session")
        }
    }

    func testPasswordFreeHostControlRefusalAsksForAnInstancePassword() async throws {
        let transport = ScriptedTransport { _ in
            .init(status: 403, body: #"{"error":"Host control requires a local connection","code":"HOST_CONTROL_FORBIDDEN"}"#)
        }
        do {
            _ = try await PortOSAPIClient(transport: transport).createTask(
                description: "work", targetInstanceID: nil, baseURL: baseURL, password: nil
            )
            XCTFail("Expected instance-password error")
        } catch {
            XCTAssertEqual(error as? PortOSAPIError, .instancePasswordRequired)
            XCTAssertEqual(error.portOSDescription(instanceName: "Studio"), "Studio has no instance password. On that computer, open PortOS at localhost, set one in Settings → Security, then try again.")
            let instance = PortOSInstance(baseURL: baseURL, health: PortOSHealth(status: "ok", hostname: "studio", name: "Studio", authRequired: false))
            instance.markFailure(error)
            XCTAssertEqual(instance.connectionState, .online)
            XCTAssertEqual(instance.lastError, "Studio has no instance password. On that computer, open PortOS at localhost, set one in Settings → Security, then try again.")
        }
        let request = await transport.requests.first
        XCTAssertNil(request?.value(forHTTPHeaderField: "Authorization"))
        let paths = await transport.paths
        XCTAssertEqual(paths, ["/api/cos/tasks"])
    }

    func testAuthNotEnabledLoginMapsToSetPasswordMessage() async {
        let transport = ScriptedTransport { _ in
            .init(status: 400, body: #"{"error":"Authentication is not enabled","code":"AUTH_NOT_ENABLED"}"#)
        }
        do {
            try await PortOSAPIClient(transport: transport).login(baseURL: baseURL, password: "secret")
            XCTFail("Expected instance-password error")
        } catch {
            XCTAssertEqual(error as? PortOSAPIError, .instancePasswordRequired)
            XCTAssertEqual(error.portOSDescription(instanceName: "Home Lab"), "Home Lab has no instance password. On that computer, open PortOS at localhost, set one in Settings → Security, then try again.")
        }
    }

    func testRateLimitedLoginShowsServerMessage() async {
        let message = "Too many login attempts — try again in a minute"
        let transport = ScriptedTransport { _ in
            .init(status: 429, body: #"{"error":"\#(message)","code":"AUTH_RATE_LIMITED"}"#)
        }
        do {
            _ = try await PortOSAPIClient(transport: transport).topology(baseURL: baseURL, password: "secret")
            XCTFail("Expected rate limit")
        } catch {
            XCTAssertEqual(error as? PortOSAPIError, .rateLimited(message))
            XCTAssertEqual(error.localizedDescription, message)
        }
    }

    func testEndSessionForgetsTokenAndRevokesItWithBearer() async throws {
        let transport = ScriptedTransport { _ in .init(body: #"{"ok":true}"#) }
        let client = PortOSAPIClient(transport: transport)
        await client.sessions.seed("revoked", for: baseURL.absoluteString)

        await client.endSession(baseURL: baseURL)?.value

        let stored = await client.sessions.token(for: baseURL.absoluteString)
        XCTAssertNil(stored)
        let request = try await XCTUnwrapAsync(await transport.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/auth/logout")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer revoked")
        XCTAssertFalse(request.httpShouldHandleCookies)
        let none = await client.endSession(baseURL: baseURL)
        XCTAssertNil(none, "Without a session there is nothing to revoke")
    }

    func testRevokingRemovedSessionDoesNotTouchReplacement() async throws {
        let transport = ScriptedTransport { _ in .init() }
        let client = PortOSAPIClient(transport: transport)
        let key = baseURL.absoluteString
        await client.sessions.seed("old", for: key)
        let removed = try client.sessions.removePersistedToken(for: key)
        await client.sessions.seed("new", for: key)

        await client.revokeSession(baseURL: baseURL, token: removed)?.value
        XCTAssertNil(client.revokeSession(baseURL: baseURL, token: nil))

        let stored = await client.sessions.token(for: key)
        XCTAssertEqual(stored, "new")
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer old")
    }

    func testInterpolatedRouteMethodsRejectInvalidPathIDsWithoutSendingRequests() async throws {
        let invalidIDs = ["list_/../../../cos/tasks", "..", "a/b", "id?x=1", "id#frag", "%2F"]
        let transport = MockTransport(statusCode: 200, body: "{}")
        let client = PortOSAPIClient(transport: transport)

        for invalid in invalidIDs {
            let calls: [() async throws -> Void] = [
                { _ = try await client.invokeAction(id: invalid, arguments: [:], baseURL: self.baseURL, password: nil) },
                { _ = try await client.appendDailyLog(text: "note", date: invalid, source: "ios", baseURL: self.baseURL, password: nil) },
                { _ = try await client.probe(peerID: invalid, baseURL: self.baseURL, password: nil) },
                { _ = try await client.updatePeer(peerID: invalid, enabled: true, baseURL: self.baseURL, password: nil) },
                { _ = try await client.connect(peerID: invalid, baseURL: self.baseURL, password: nil) },
                { _ = try await client.removePeer(peerID: invalid, baseURL: self.baseURL, password: nil) },
                { _ = try await client.sync(peerID: invalid, baseURL: self.baseURL, password: nil) }
            ]
            for call in calls {
                do {
                    try await call()
                    XCTFail("Expected invalidResponse for \(invalid)")
                } catch {
                    XCTAssertEqual(error as? PortOSAPIError, .invalidResponse)
                }
            }
        }

        let capturedRequest = await transport.capturedRequest
        XCTAssertNil(capturedRequest)
    }

    /// Answers login with session `token`; other requests get `reply(request, authorization)`.
    private func sessionTransport(
        token: String = "t",
        reply: @escaping @Sendable (URLRequest, String?) -> ScriptedTransport.Reply
    ) -> ScriptedTransport {
        ScriptedTransport { request in
            if request.url?.path == "/api/auth/login" {
                return .init(headers: ["Set-Cookie": "portos_auth_5555=\(token); HttpOnly; SameSite=Strict; Path=/"])
            }
            return reply(request, request.value(forHTTPHeaderField: "Authorization"))
        }
    }

    private var baseURL: URL { URL(string: "https://studio.tail123.ts.net:5555")! }
}

private func XCTUnwrapAsync<T>(_ value: @autoclosure () async throws -> T?, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
    let resolved = try await value()
    return try XCTUnwrap(resolved, file: file, line: line)
}

private actor CancellationTransport: HTTPTransport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        throw CancellationError()
    }
}

private actor MockTransport: HTTPTransport {
    private let statusCode: Int
    private let body: Data
    private(set) var capturedRequest: URLRequest?

    init(statusCode: Int, body: String) {
        self.statusCode = statusCode
        self.body = Data(body.utf8)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        if request.url?.path == "/api/auth/login", (200...299).contains(statusCode) {
            return OperatorSessionFixture.login(request, token: "session-token")
        }
        capturedRequest = request
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (body, response)
    }
}


final class OriginBoundTransportTests: XCTestCase {
    func testOriginsNormalizeCaseAndDefaultPorts() throws {
        XCTAssertEqual(origin("HTTP://EXAMPLE.COM/path"), origin("http://example.com:80/other"))
        XCTAssertEqual(origin("https://EXAMPLE.com"), origin("https://example.com:443"))
        XCTAssertNotEqual(origin("http://example.com"), origin("https://example.com"))
        XCTAssertNotEqual(origin("http://example.com"), origin("http://example.com:81"))
        XCTAssertNotEqual(origin("http://example.com"), origin("http://other.example.com"))
        XCTAssertNil(origin("file:///private/data"))
    }

    func testCrossOrigin307And308NeverReachDestinationIncludingAfterAllowedHop() async throws {
        let target = try await LocalHTTPFixture.start { _ in .json(#"{"id":"wrong-instance","status":"pending"}"#) }
        defer { target.stop() }

        for status in [307, 308] {
            for changedOriginPart in ["host", "port", "scheme"] {
                for chained in [false, true] {
                    let source = try await LocalHTTPFixture.start { request in
                        if request.path == "/api/auth/login" { return .session }
                        if chained && request.path == "/api/cos/tasks" {
                            return .redirect(status, to: "/same-origin")
                        }
                        if request.path.hasPrefix("/receive") {
                            return .json(#"{"id":"wrong-instance","status":"pending"}"#)
                        }
                        let destination: String
                        switch changedOriginPart {
                        case "host": destination = "http://localhost:\(request.port)/receive?token=private-value"
                        case "scheme": destination = "https://127.0.0.1:\(request.port)/receive?token=private-value"
                        default: destination = "\(target.baseURL)/receive?token=private-value"
                        }
                        return .redirect(status, to: destination)
                    }
                    do {
                        for _ in 0..<2 { // A user retry must start at the configured origin again.
                            do {
                                _ = try await PortOSAPIClient().createTask(
                                    description: "private task body", targetInstanceID: nil,
                                    baseURL: source.baseURL, password: "private-password"
                                )
                                XCTFail("A redirected task must never report success")
                            } catch {
                                XCTAssertEqual(error as? PortOSAPIError, .redirectedOutsideInstance)
                                XCTAssertFalse(error.localizedDescription.contains("private-value"))
                                XCTAssertFalse(error.localizedDescription.contains("127.0.0.1"))
                            }
                        }
                        // Each attempt's fresh client also opens one session at the source.
                        XCTAssertEqual(source.apiRequests.count, chained ? 4 : 2)
                        XCTAssertEqual(source.requests.count - source.apiRequests.count, 2)
                        XCTAssertEqual(source.connectionCount, chained ? 6 : 4)
                        XCTAssertEqual(target.requests.count, 0)
                    }
                    source.stop()
                }
            }
        }
    }

    func testSameOriginRelativeRedirectsRetainCredentialsAndPostBodies() async throws {
        for status in [307, 308] {
            let source = try await LocalHTTPFixture.start { request in
                if request.path == "/api/auth/login" { return .session }
                return request.path == "/api/cos/tasks"
                    ? .redirect(status, to: "/accepted")
                    : .json(#"{"id":"selected-instance","status":"pending"}"#)
            }
            defer { source.stop() }
            let result = try await PortOSAPIClient().createTask(
                description: "selected host task", targetInstanceID: "runner",
                baseURL: source.baseURL, password: "secret"
            )
            XCTAssertEqual(result.id, "selected-instance")
            let requests = source.apiRequests
            XCTAssertEqual(requests.map(\.method), ["POST", "POST"])
            XCTAssertEqual(requests.map(\.path), ["/api/cos/tasks", "/accepted"])
            XCTAssertEqual(requests[0].body, requests[1].body)
            XCTAssertFalse(requests[0].body.isEmpty)
            XCTAssertEqual(requests.map { $0.headers["authorization"] }, Array(repeating: sessionCredential, count: 2))
        }
    }

    func testSameOrigin303KeepsFoundationMethodSemantics() async throws {
        let source = try await LocalHTTPFixture.start { request in
            if request.path == "/api/auth/login" { return .session }
            return request.path == "/api/cos/tasks" ? .redirect(303, to: "/accepted")
                : .json(#"{"id":"selected-instance","status":"pending"}"#)
        }
        defer { source.stop() }
        _ = try await PortOSAPIClient().createTask(
            description: "private", targetInstanceID: nil, baseURL: source.baseURL, password: "secret"
        )
        XCTAssertEqual(source.apiRequests.map(\.method), ["POST", "GET"])
        XCTAssertTrue(source.apiRequests[1].body.isEmpty)
        XCTAssertEqual(source.apiRequests[1].headers["authorization"], sessionCredential)
    }

    func testDirectNativeDiscoveryTopologyCaptureAndTaskRemainUsable() async throws {
        let source = try await LocalHTTPFixture.start { request in
            switch request.path {
            case "/api/auth/login": .session
            case "/api/system/health": .json(#"{"status":"ok","hostname":"selected"}"#)
            case "/api/instances": .json(#"{"self":null,"peers":[]}"#)
            case "/api/brain/daily-log/2026-10-24/append": .json(#"{"date":"2026-10-24","entry":"captured"}"#)
            default: .json(#"{"id":"task","status":"pending"}"#)
            }
        }
        defer { source.stop() }
        let client = PortOSAPIClient()
        let health = try await client.discover(baseURL: source.baseURL)
        XCTAssertEqual(health.hostname, "selected")
        _ = try await client.topology(baseURL: source.baseURL, password: "secret")
        _ = try await client.appendDailyLog(text: "private note", date: "2026-10-24", source: "ios", baseURL: source.baseURL, password: "secret")
        _ = try await client.createTask(description: "work", targetInstanceID: nil, baseURL: source.baseURL, password: nil)
        XCTAssertEqual(source.requests.map(\.path), [
            "/api/system/health", "/api/auth/login", "/api/instances",
            "/api/brain/daily-log/2026-10-24/append", "/api/cos/tasks"
        ])
        XCTAssertEqual(source.requests.map(\.method), ["GET", "POST", "GET", "POST", "POST"])
        XCTAssertEqual(source.requests.map { $0.headers["authorization"] }, [nil, nil, sessionCredential, sessionCredential, nil])
        let login = try XCTUnwrap(JSONSerialization.jsonObject(with: source.requests[1].body) as? [String: String])
        XCTAssertEqual(login, ["password": "secret"])
    }

    func testJournalResponsesAndSessionTokensStayOutOfTheURLCache() async throws {
        // PortOS sends an ETag and no Cache-Control, which URLCache stores.
        let source = try await LocalHTTPFixture.start { request in
            if request.path == "/api/auth/login" { return .session }
            let date = request.path.split(separator: "/").last ?? ""
            return .init(
                status: 200,
                headers: ["Content-Type": "application/json", "ETag": "W/\"\(date)\""],
                body: #"{"date":"\#(date)","entry":"private journal"}"#
            )
        }
        defer { source.stop() }
        func day(_ date: String) -> URLRequest {
            URLRequest(url: source.baseURL.appendingPathComponent("api/brain/daily-log/\(date)"))
        }
        func cached(_ date: String) -> CachedURLResponse? { URLCache.shared.cachedResponse(for: day(date)) }
        defer { URLCache.shared.removeCachedResponse(for: day("2026-10-25")) }

        // No cache on the session covers every request it sends, including login.
        XCTAssertNil(OriginBoundTransport().session.configuration.urlCache)
        _ = try await PortOSAPIClient().dailyLogDay("2026-10-24", baseURL: source.baseURL, password: "secret")
        // Positive control: the same authenticated request is cached by the shared session.
        _ = try await PortOSAPIClient(transport: OriginBoundTransport(session: .shared))
            .dailyLogDay("2026-10-25", baseURL: source.baseURL, password: "secret")

        // The cache stores asynchronously.
        for _ in 0..<200 where cached("2026-10-25") == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(cached("2026-10-25"))
        XCTAssertNil(cached("2026-10-24"))
    }

    func testSetCookieFromAnApiResponseIsNeitherStoredNorSentAgain() async throws {
        // Control: an ephemeral session with default cookie handling (the pre-fix
        // configuration) replays the cookie on the same host and on another port.
        let control = try await cookiesSeenAfterSetCookie(through: OriginBoundTransport(session: URLSession(configuration: .ephemeral)))
        XCTAssertNotNil(control.sameOrigin)
        XCTAssertNotNil(control.otherPort)

        let uncached = try await cookiesSeenAfterSetCookie(through: OriginBoundTransport())
        XCTAssertNil(uncached.sameOrigin)
        XCTAssertNil(uncached.otherPort)
        XCTAssertNil(OriginBoundTransport().session.configuration.httpCookieStorage)
    }

    func testLoginReadsSessionFromSetCookieWithCookieHandlingOff() async throws {
        let source = try await LocalHTTPFixture.start { request in
            request.path == "/api/auth/login" ? .session : nil
        }
        defer { source.stop() }

        let sessions = OperatorSessionFixture.store(InMemoryKeychainItemClient())
        let api = PortOSAPIClient(transport: OriginBoundTransport(), sessions: sessions)
        let token = try await api.login(baseURL: source.baseURL, password: "secret")

        XCTAssertEqual(token, "fixture-session")
        XCTAssertNil(source.requests.first?.headers["cookie"])
    }

    /// Sends a request whose response sets a cookie, then returns the Cookie header seen by
    /// a second request to the same port and by a request to another port on the same host.
    private func cookiesSeenAfterSetCookie(through transport: OriginBoundTransport) async throws -> (sameOrigin: String?, otherPort: String?) {
        let source = try await LocalHTTPFixture.start { request in
            LocalHTTPFixture.Response(
                status: 200,
                headers: ["Content-Type": "application/json", "Set-Cookie": "portos_auth_\(request.port)=leaked; Path=/"],
                body: "{}"
            )
        }
        defer { source.stop() }
        let other = try await LocalHTTPFixture.start { _ in .json("{}") }
        defer { other.stop() }

        _ = try await transport.data(for: URLRequest(url: source.baseURL.appendingPathComponent("api/first")))
        _ = try await transport.data(for: URLRequest(url: source.baseURL.appendingPathComponent("api/second")))
        _ = try await transport.data(for: URLRequest(url: other.baseURL.appendingPathComponent("api/third")))
        return (source.requests.last?.headers["cookie"], other.requests.last?.headers["cookie"])
    }

    func testCancellationDoesNotDisableOriginBoundRetry() async throws {
        let received = expectation(description: "Initial request received")
        let target = try await LocalHTTPFixture.start { _ in .json(#"{"id":"wrong","status":"pending"}"#) }
        defer { target.stop() }
        let source = try await LocalHTTPFixture.start { request in
            if request.path == "/hang" {
                received.fulfill()
                return nil
            }
            if request.path == "/api/auth/login" { return .session }
            return .redirect(307, to: target.baseURL.appendingPathComponent("receive").absoluteString)
        }
        defer { source.stop() }
        let transport = OriginBoundTransport()
        let task = Task {
            try await transport.data(for: URLRequest(url: source.baseURL.appendingPathComponent("hang")))
        }
        await fulfillment(of: [received], timeout: 5)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError || (error as? URLError)?.code == .cancelled)
        }
        do {
            _ = try await PortOSAPIClient(transport: transport).createTask(
                description: "retry", targetInstanceID: nil, baseURL: source.baseURL, password: "secret"
            )
            XCTFail("Retry must still reject an out-of-origin hop")
        } catch {
            XCTAssertEqual(error as? PortOSAPIError, .redirectedOutsideInstance)
        }
        XCTAssertEqual(target.requests.count, 0)
        XCTAssertEqual(source.requests.map(\.path), ["/hang", "/api/auth/login", "/api/cos/tasks"])
    }

    func testPreCancelledTransportCompletesWithoutSendingRequest() async throws {
        let source = try await LocalHTTPFixture.start { _ in .json("{}") }
        defer { source.stop() }
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await OriginBoundTransport().data(for: URLRequest(url: source.baseURL))
        }

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(source.connectionCount, 0)
        XCTAssertTrue(source.requests.isEmpty)
    }

    func testCancellationBeforeNativeTaskRegistrationStillCompletes() async throws {
        let source = try await LocalHTTPFixture.start { _ in .json("{}") }
        defer { source.stop() }
        let registration = OriginBoundTaskRegistration()
        // Deterministically deliver onCancel before the task is registered.
        registration.cancel()
        do {
            let _: (Data, URLResponse) = try await withCheckedThrowingContinuation { continuation in
                let task = URLSession.shared.dataTask(with: source.baseURL) { data, response, error in
                    registration.complete()
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let response {
                        continuation.resume(returning: (data ?? Data(), response))
                    } else {
                        continuation.resume(throwing: PortOSAPIError.invalidResponse)
                    }
                }
                registration.start(task)
            }
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .cancelled)
        }
        XCTAssertEqual(source.connectionCount, 0)
        XCTAssertTrue(source.requests.isEmpty)
    }

    func testFixtureDetectsBodyReplayWithUnrestrictedURLSession() async throws {
        // A positive control for the fixture: reverting the production default to
        // this transport would deliver the body and make the refusal tests fail.
        let target = try await LocalHTTPFixture.start { _ in .json(#"{"id":"wrong","status":"pending"}"#) }
        defer { target.stop() }
        let source = try await LocalHTTPFixture.start { request in
            request.path == "/api/auth/login" ? .session : .redirect(307, to: target.baseURL.absoluteString)
        }
        defer { source.stop() }
        _ = try await PortOSAPIClient(transport: URLSession.shared).createTask(
            description: "replay control", targetInstanceID: nil, baseURL: source.baseURL, password: "secret"
        )
        XCTAssertEqual(target.requests.count, 1)
        XCTAssertEqual(target.requests.first?.method, "POST")
        XCTAssertEqual(target.requests.first?.body, source.apiRequests.first?.body)
        XCTAssertFalse(target.requests[0].body.isEmpty)
    }

    private var sessionCredential: String { "Bearer fixture-session" }
    private func origin(_ value: String) -> HTTPOrigin? { HTTPOrigin(url: URL(string: value)!) }
}

private struct FailingTransport: HTTPTransport {
    let code: URLError.Code

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        throw URLError(code)
    }
}

/// A real TCP fixture: records accepted connections and complete HTTP requests,
/// including bodies. No URLProtocol stub bypasses URLSession's redirect machinery.
private final class LocalHTTPFixture: @unchecked Sendable {
    struct Request {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
        let port: UInt16
    }

    struct Response {
        let status: Int
        let headers: [String: String]
        let body: String

        static func json(_ body: String) -> Self {
            Self(status: 200, headers: ["Content-Type": "application/json"], body: body)
        }
        static func redirect(_ status: Int, to location: String) -> Self {
            Self(status: status, headers: ["Location": location], body: "")
        }
        /// PortOS's login reply: the operator session in a port-scoped cookie.
        static let session = Self(
            status: 200,
            headers: ["Content-Type": "application/json", "Set-Cookie": "portos_auth_5555=fixture-session; HttpOnly; SameSite=Strict; Path=/"],
            body: #"{"authenticated":true}"#
        )
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "PortDeckTests.HTTPFixture")
    private let handler: @Sendable (Request) -> Response?
    private let lock = NSLock()
    private var recordedRequests: [Request] = []
    private var connections: [NWConnection] = []

    var requests: [Request] { lock.withLock { recordedRequests } }
    /// Requests other than the operator-session login.
    var apiRequests: [Request] { requests.filter { $0.path != "/api/auth/login" } }
    var connectionCount: Int { lock.withLock { connections.count } }
    var port: UInt16 { listener.port!.rawValue }
    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)")! }

    private init(handler: @escaping @Sendable (Request) -> Response?) throws {
        listener = try NWListener(using: .tcp, on: .any)
        self.handler = handler
    }

    static func start(handler: @escaping @Sendable (Request) -> Response?) async throws -> LocalHTTPFixture {
        let fixture = try LocalHTTPFixture(handler: handler)
        fixture.listener.newConnectionHandler = { [weak fixture] connection in
            guard let fixture else { connection.cancel(); return }
            fixture.lock.withLock { fixture.connections.append(connection) }
            connection.start(queue: fixture.queue)
            fixture.receive(connection, bytes: Data())
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            fixture.listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    fixture.listener.stateUpdateHandler = nil
                    continuation.resume()
                case .failed(let error):
                    fixture.listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            fixture.listener.start(queue: fixture.queue)
        }
        return fixture
    }

    func stop() {
        listener.cancel()
        let active = lock.withLock { connections }
        active.forEach { $0.cancel() }
    }

    private func receive(_ connection: NWConnection, bytes: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, complete, error in
            guard let self else { return }
            var bytes = bytes
            if let chunk { bytes.append(chunk) }
            if let request = self.parse(bytes) {
                self.lock.withLock { self.recordedRequests.append(request) }
                guard let response = self.handler(request) else { return }
                var text = "HTTP/1.1 \(response.status) Fixture\r\nConnection: close\r\nContent-Length: \(response.body.utf8.count)\r\n"
                for (key, value) in response.headers { text += "\(key): \(value)\r\n" }
                text += "\r\n\(response.body)"
                connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in connection.cancel() })
            } else if !complete && error == nil {
                self.receive(connection, bytes: bytes)
            } else {
                connection.cancel()
            }
        }
    }

    private func parse(_ data: Data) -> Request? {
        guard let boundary = data.range(of: Data("\r\n\r\n".utf8)),
              let header = String(data: data[..<boundary.lowerBound], encoding: .utf8) else { return nil }
        let lines = header.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[String(line[..<colon]).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? 0
        let body = Data(data[boundary.upperBound...])
        guard body.count >= length else { return nil }
        return Request(method: String(first[0]), path: String(first[1]), headers: headers, body: Data(body.prefix(length)), port: port)
    }
}
