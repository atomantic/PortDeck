import Security
import XCTest
@testable import PortDeck

final class OperatorSessionStoreTests: XCTestCase {
    private let key = "https://studio.tail123.ts.net:5555"
    private let service = OperatorSessionKeychain.defaultService

    func testTokenIsPersistedDeviceOnlyAndNeverSynchronizable() async throws {
        let keychain = InMemoryKeychainItemClient()
        let store = OperatorSessionFixture.store(keychain)

        await store.seed("device-session", for: key)

        let item = try XCTUnwrap(keychain.attributes(service: service, account: key, synchronizable: false))
        XCTAssertEqual(item[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        XCTAssertEqual(item[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertNil(keychain.attributes(service: service, account: key, synchronizable: true))
        XCTAssertFalse(keychain.calls.contains { $0.query[kSecAttrSynchronizable as String] as? Bool == true })
    }

    func testPersistedSessionSurvivesRelaunch() async {
        let keychain = InMemoryKeychainItemClient()
        await OperatorSessionFixture.store(keychain).seed("relaunch-session", for: key)

        let relaunched = OperatorSessionFixture.store(keychain)
        let token = await relaunched.token(for: key)
        XCTAssertEqual(token, "relaunch-session")
    }

    func testRemoveDeletesPersistedTokenAndReturnsItForRevocation() async {
        let keychain = InMemoryKeychainItemClient()
        let store = OperatorSessionFixture.store(keychain)
        await store.seed("old-session", for: key)

        let removed = await store.remove(for: key)

        XCTAssertEqual(removed, "old-session")
        let remaining = await store.token(for: key)
        XCTAssertNil(remaining)
        XCTAssertNil(keychain.data(account: key))
    }

    func testSynchronousRemovalDeletesUncachedItemAndReportsKeychainFailure() throws {
        let keychain = InMemoryKeychainItemClient()
        keychain.seed(service: service, account: key, data: Data("persisted".utf8), synchronizable: false)
        let store = OperatorSessionFixture.store(keychain)

        XCTAssertEqual(try store.removePersistedToken(for: key), "persisted")
        XCTAssertNil(keychain.data(account: key))
        keychain.failures = [.init(operation: .delete, status: errSecInteractionNotAllowed)]
        XCTAssertThrowsError(try store.removePersistedToken(for: key))
    }

    func testSynchronousRemovalClearsCachedAndMemoryOnlyTokens() async throws {
        let keychain = InMemoryKeychainItemClient()
        for store in [OperatorSessionFixture.store(keychain), OperatorSessionStore()] {
            await store.seed("fleetsession", for: key)
            await store.seed("unrelated", for: "other")
            XCTAssertEqual(try store.removePersistedToken(for: key), "fleetsession")
            let current = await store.token(for: key)
            let unrelated = await store.token(for: "other")
            XCTAssertNil(current)
            XCTAssertNil(keychain.data(account: key))
            XCTAssertEqual(unrelated, "unrelated")
        }
    }

    func testRestorePutsRemovedTokenBackInMemoryAndKeychain() async throws {
        let keychain = InMemoryKeychainItemClient()
        for store in [OperatorSessionFixture.store(keychain), OperatorSessionStore()] {
            await store.seed("kept-session", for: key)
            XCTAssertEqual(try store.removePersistedToken(for: key), "kept-session")

            store.restorePersistedToken("kept-session", for: key)

            let current = await store.token(for: key)
            XCTAssertEqual(current, "kept-session")
        }
        XCTAssertEqual(keychain.data(account: key), Data("kept-session".utf8))
    }

    func testRestoreNeverOverwritesNewerSession() async {
        let keychain = InMemoryKeychainItemClient()
        for store in [OperatorSessionFixture.store(keychain), OperatorSessionStore()] {
            await store.seed("newer", for: key)
            store.restorePersistedToken("older", for: key)
            let current = await store.token(for: key)
            XCTAssertEqual(current, "newer")
        }
        // A newer token that this store has not cached yet.
        let uncached = OperatorSessionFixture.store(keychain)
        uncached.restorePersistedToken("older", for: key)
        let current = await uncached.token(for: key)
        XCTAssertEqual(current, "newer")
        XCTAssertEqual(keychain.data(account: key), Data("newer".utf8))
    }

    func testRestoreYieldsToPendingLogin() async throws {
        let keychain = InMemoryKeychainItemClient()
        let store = OperatorSessionFixture.store(keychain)
        let gate = LoginGate()
        let login = Task { try await store.login(for: key) { await gate.run() } }
        await gate.waitUntilStarted()

        store.restorePersistedToken("older", for: key)
        XCTAssertNil(keychain.data(account: key))
        await gate.release(with: "newer")
        _ = try await login.value

        let current = await store.token(for: key)
        XCTAssertEqual(current, "newer")
        XCTAssertEqual(keychain.data(account: key), Data("newer".utf8))
    }

    func testSynchronousRemovalPreventsPendingLoginFromRestoringToken() async throws {
        let keychain = InMemoryKeychainItemClient()
        let store = OperatorSessionFixture.store(keychain)
        let gate = LoginGate()
        let api = PortOSAPIClient(transport: gate, sessions: store)
        let url = try XCTUnwrap(URL(string: key))
        let request = Task { try await api.topology(baseURL: url, password: "secret") }
        await gate.waitUntilStarted()

        XCTAssertNil(try store.removePersistedToken(for: key))
        await gate.release(with: "late-session")
        do {
            _ = try await request.value
            XCTFail("A superseded login must not authorize a request")
        } catch is CancellationError {}

        let current = await store.token(for: key)
        XCTAssertNil(current)
        XCTAssertNil(keychain.data(account: key))
    }

    func testStaleInvalidationKeepsNewerSession() async {
        let store = OperatorSessionFixture.store(InMemoryKeychainItemClient())
        await store.seed("newer", for: key)

        await store.invalidate("older", for: key)
        var current = await store.token(for: key)
        XCTAssertEqual(current, "newer")

        await store.invalidate("newer", for: key)
        current = await store.token(for: key)
        XCTAssertNil(current)
    }

    func testUnavailableKeychainKeepsSessionInMemory() async {
        let keychain = InMemoryKeychainItemClient()
        keychain.failures = [
            .init(operation: .read, status: errSecMissingEntitlement),
            .init(operation: .update, status: errSecMissingEntitlement)
        ]
        let store = OperatorSessionFixture.store(keychain)

        let missing = await store.token(for: key)
        XCTAssertNil(missing)
        await store.seed("memory-session", for: key)
        let token = await store.token(for: key)
        XCTAssertEqual(token, "memory-session")
    }

    func testLoginSupersededByRemovalIsNotPersisted() async throws {
        let store = OperatorSessionFixture.store(InMemoryKeychainItemClient())
        let gate = LoginGate()

        let login = Task { try await store.login(for: key) { await gate.run() } }
        await gate.waitUntilStarted()
        await store.remove(for: key)
        await gate.release(with: "late-session")
        let token = try await login.value

        XCTAssertEqual(token, "late-session")
        let stored = await store.token(for: key)
        XCTAssertNil(stored, "A login superseded by removal must not be persisted")
    }

    /// Login replies with a session cookie; the rename endpoint replies with `renameStatus`.
    /// The logout runs in its own task, so failure tests wait on `loggedOut` instead of sleeping.
    private func loginTransport(
        renameStatus: Int = 200,
        loggedOut: XCTestExpectation? = nil
    ) -> ScriptedTransport {
        ScriptedTransport { request in
            switch request.url?.path {
            case "/api/auth/logout":
                loggedOut?.fulfill()
                return .init()
            case "/api/auth/login":
                return .init(
                    headers: ["Set-Cookie": "portos_auth_5555=new-session; HttpOnly; SameSite=Strict; Path=/"],
                    body: #"{"authenticated":true}"#
                )
            case "/api/instances/self":
                return .init(status: renameStatus, body: #"{"name":"studio"}"#)
            default:
                return .init()
            }
        }
    }

    func testRenameFailureEndsSessionOpenedByEditLogin() async throws {
        let keychain = InMemoryKeychainItemClient()
        let store = OperatorSessionFixture.store(keychain)
        let logout = expectation(description: "logout sent")
        let transport = loginTransport(renameStatus: 500, loggedOut: logout)
        let api = PortOSAPIClient(transport: transport, sessions: store)
        let url = try XCTUnwrap(URL(string: key))

        do {
            try await api.withOpenedSession(baseURL: url, password: "secret") {
                _ = try await api.renameSelf(name: "studio", baseURL: url, password: "secret")
            }
            XCTFail("A failed rename must throw")
        } catch PortOSAPIError.server(let status, _) {
            XCTAssertEqual(status, 500, "The scripted rename failure must be the error that propagates")
        }
        let renames = await transport.paths.filter { $0 == "/api/instances/self" }
        XCTAssertEqual(renames.count, 1, "The rename must have been attempted before cleanup")

        await fulfillment(of: [logout], timeout: 5)
        let paths = await transport.paths
        XCTAssertEqual(paths.filter { $0 == "/api/auth/login" }.count, 1)
        XCTAssertEqual(paths.filter { $0 == "/api/auth/logout" }.count, 1, "The opened session must be revoked on the server")
        let token = await store.token(for: key)
        XCTAssertNil(token)
        XCTAssertNil(keychain.data(account: key))
    }

    func testPersistenceFailureEndsSessionOpenedByEditLogin() async throws {
        let keychain = InMemoryKeychainItemClient()
        let store = OperatorSessionFixture.store(keychain)
        let logout = expectation(description: "logout sent")
        let transport = loginTransport(loggedOut: logout)
        let api = PortOSAPIClient(transport: transport, sessions: store)
        let url = try XCTUnwrap(URL(string: key))

        do {
            try await api.withOpenedSession(baseURL: url, password: "secret") {
                throw CocoaError(.fileWriteUnknown)
            }
            XCTFail("A failed profile save must throw")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteUnknown, "The injected save error must propagate unchanged")
        }

        await fulfillment(of: [logout], timeout: 5)
        let paths = await transport.paths
        XCTAssertEqual(paths.filter { $0 == "/api/auth/logout" }.count, 1)
        let token = await store.token(for: key)
        XCTAssertNil(token)
        XCTAssertNil(keychain.data(account: key))
    }

    func testCancelledEditEndsSessionOpenedByEditLogin() async throws {
        let keychain = InMemoryKeychainItemClient()
        let store = OperatorSessionFixture.store(keychain)
        let logout = expectation(description: "logout sent")
        let transport = loginTransport(loggedOut: logout)
        let api = PortOSAPIClient(transport: transport, sessions: store)
        let url = try XCTUnwrap(URL(string: key))

        let edit = Task {
            try await api.withOpenedSession(baseURL: url, password: "secret") {
                withUnsafeCurrentTask { $0?.cancel() }
                try Task.checkCancellation()
            }
        }
        do {
            try await edit.value
            XCTFail("A cancelled edit must throw")
        } catch is CancellationError {}

        await fulfillment(of: [logout], timeout: 5)
        let paths = await transport.paths
        XCTAssertEqual(paths.filter { $0 == "/api/auth/logout" }.count, 1, "Logout must still be sent in a cancelled task")
        let token = await store.token(for: key)
        XCTAssertNil(token)
        XCTAssertNil(keychain.data(account: key))
    }

    func testFailedEditKeepsSessionThatReplacedItDuringTheEdit() async throws {
        let keychain = InMemoryKeychainItemClient()
        let store = OperatorSessionFixture.store(keychain)
        let logout = expectation(description: "logout sent")
        let transport = loginTransport(loggedOut: logout)
        let api = PortOSAPIClient(transport: transport, sessions: store)
        let url = try XCTUnwrap(URL(string: key))

        do {
            try await api.withOpenedSession(baseURL: url, password: "secret") {
                await store.seed("replacement", for: key)
                throw CocoaError(.fileWriteUnknown)
            }
            XCTFail("A failed profile save must throw")
        } catch {}

        await fulfillment(of: [logout], timeout: 5)
        let revoked = await transport.requests.filter { $0.url?.path == "/api/auth/logout" }
        XCTAssertEqual(revoked.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer new-session"],
                       "Only this edit's own token may be revoked")
        let token = await store.token(for: key)
        XCTAssertEqual(token, "replacement", "Cleanup must not remove a session that replaced this edit's login")
        XCTAssertEqual(keychain.data(account: key).flatMap { String(data: $0, encoding: .utf8) }, "replacement")
    }

    func testSuccessfulEditKeepsSessionOpenedByLogin() async throws {
        let keychain = InMemoryKeychainItemClient()
        let store = OperatorSessionFixture.store(keychain)
        let transport = loginTransport()
        let api = PortOSAPIClient(transport: transport, sessions: store)
        let url = try XCTUnwrap(URL(string: key))

        try await api.withOpenedSession(baseURL: url, password: "secret") {
            _ = try await api.renameSelf(name: "studio", baseURL: url, password: "secret")
        }

        let paths = await transport.paths
        XCTAssertEqual(paths.filter { $0 == "/api/auth/logout" }.count, 0)
        let token = await store.token(for: key)
        XCTAssertEqual(token, "new-session")
        XCTAssertEqual(keychain.data(account: key).flatMap { String(data: $0, encoding: .utf8) }, "new-session")
    }

    func testAccessGroupIsolatesCollidingSharedDraftsItemsAndFailsClosedWhenMissing() throws {
        let client = InMemoryKeychainItemClient()
        let privateGroup = "TEAM.net.shadowpuppet.PortDeck"
        let sharedGroup = "TEAM.net.shadowpuppet.PortDeck.shared-drafts"
        let keychain = OperatorSessionKeychain(client: client, service: service, accessGroup: privateGroup)
        let poisoned = Data("shared-draft-session".utf8)
        client.seed(service: service, account: key, data: poisoned, synchronizable: false, accessGroup: sharedGroup)

        XCTAssertNil(try keychain.token(for: key))
        try keychain.setToken("private-session", for: key)
        XCTAssertEqual(try keychain.token(for: key), "private-session")
        XCTAssertEqual(client.attributes(service: service, account: key, synchronizable: false, accessGroup: sharedGroup)?[kSecValueData as String] as? Data, poisoned)

        try keychain.removeToken(for: key)
        XCTAssertNil(try keychain.token(for: key))
        XCTAssertEqual(client.attributes(service: service, account: key, synchronizable: false, accessGroup: sharedGroup)?[kSecValueData as String] as? Data, poisoned)
        XCTAssertTrue(client.calls.allSatisfy { $0.query[kSecAttrAccessGroup as String] as? String == privateGroup })

        for missing in [nil, ""] as [String?] {
            let unconfiguredClient = InMemoryKeychainItemClient()
            let unconfigured = OperatorSessionKeychain(client: unconfiguredClient, service: service, accessGroup: missing)
            XCTAssertThrowsError(try unconfigured.token(for: key)) { error in
                guard case CredentialStoreError.missingAccessGroup = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertThrowsError(try unconfigured.setToken("x", for: key)) { error in
                guard case CredentialStoreError.missingAccessGroup = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertThrowsError(try unconfigured.removeToken(for: key)) { error in
                guard case CredentialStoreError.missingAccessGroup = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertTrue(unconfiguredClient.calls.isEmpty)
        }
    }

    func testNativeAccessGroupIsolationAndLegacyDefaultGroupCompatibility() throws {
        let uniqueService = "OperatorSessionStoreTests.\(UUID().uuidString)"
        let (_, draftGroup) = try requireNativeKeychainAccessGroups(service: uniqueService, synchronizable: false)
        let client = SystemKeychainItemClient()

        let poisoned = Data("shared-draft-session".utf8)
        let draftQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: draftGroup,
            kSecAttrService as String: uniqueService,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: false
        ]
        var draftInsert = draftQuery
        draftInsert[kSecValueData as String] = poisoned
        draftInsert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        XCTAssertEqual(client.add(draftInsert), errSecSuccess)

        let legacyKey = "https://legacy.tail123.ts.net:5555"
        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: uniqueService,
            kSecAttrAccount as String: legacyKey,
            kSecAttrSynchronizable as String: false
        ]
        var legacyInsert = legacyQuery
        legacyInsert[kSecValueData as String] = Data("legacy-session".utf8)
        legacyInsert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        XCTAssertEqual(client.add(legacyInsert), errSecSuccess)

        let keychain = OperatorSessionKeychain(client: client, service: uniqueService)
        defer {
            _ = client.delete(draftQuery)
            _ = client.delete(legacyQuery)
            _ = try? keychain.removeToken(for: key)
            _ = try? keychain.removeToken(for: legacyKey)
        }

        XCTAssertEqual(try keychain.token(for: legacyKey), "legacy-session")
        try keychain.setToken("legacy-session-updated", for: legacyKey)
        XCTAssertEqual(try keychain.token(for: legacyKey), "legacy-session-updated")

        XCTAssertNil(try keychain.token(for: key))
        try keychain.setToken("private-session", for: key)
        XCTAssertEqual(try keychain.token(for: key), "private-session")
        try keychain.removeToken(for: key)

        var draftRead = draftQuery
        draftRead[kSecReturnData as String] = true
        draftRead[kSecMatchLimit as String] = kSecMatchLimitOne
        let result = client.copyMatching(draftRead)
        XCTAssertEqual(result.status, errSecSuccess)
        XCTAssertEqual(result.item as? Data, poisoned)
    }
}

/// Shared operator-session doubles for transport-level tests.
enum OperatorSessionFixture {
    static func store(_ keychain: InMemoryKeychainItemClient) -> OperatorSessionStore {
        OperatorSessionStore(keychain: OperatorSessionKeychain(client: keychain))
    }

    /// PortOS's login response: a port-scoped `HttpOnly` session cookie.
    static func login(_ request: URLRequest, token: String, cookieName: String? = nil) -> (Data, URLResponse) {
        let name = cookieName ?? "portos_auth_\(request.url?.port ?? 5555)"
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: [
                "Content-Type": "application/json",
                "Set-Cookie": "\(name)=\(token); HttpOnly; SameSite=Strict; Path=/"
            ]
        )!
        return (Data(#"{"authenticated":true}"#.utf8), response)
    }
}

/// Replies per request from a closure and records every request it received.
actor ScriptedTransport: HTTPTransport {
    struct Reply {
        var status = 200
        var headers: [String: String] = [:]
        var body = "{}"
    }

    private let handler: @Sendable (URLRequest) -> Reply
    private(set) var requests: [URLRequest] = []

    init(_ handler: @escaping @Sendable (URLRequest) -> Reply) {
        self.handler = handler
    }

    var paths: [String] { requests.map { $0.url?.path ?? "" } }
    var logins: Int { requests.filter { $0.url?.path == "/api/auth/login" }.count }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        requests.append(request)
        let reply = handler(request)
        var headers = reply.headers
        headers["Content-Type"] = headers["Content-Type"] ?? "application/json"
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: headers)!
        return (Data(reply.body.utf8), response)
    }
}

private actor LoginGate: HTTPTransport {
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard request.url?.path == "/api/auth/login" else {
            XCTFail("Unexpected request after cleanup")
            throw PortOSAPIError.invalidResponse
        }
        return OperatorSessionFixture.login(request, token: await run())
    }

    private var calls = 0
    private var started: [CheckedContinuation<Void, Never>] = []
    private var pending: CheckedContinuation<String, Never>?

    func run() async -> String {
        calls += 1
        started.forEach { $0.resume() }
        started.removeAll()
        return await withCheckedContinuation { pending = $0 }
    }

    func waitUntilStarted() async {
        if calls > 0 { return }
        await withCheckedContinuation { started.append($0) }
    }

    func release(with token: String) {
        pending?.resume(returning: token)
        pending = nil
    }
}
