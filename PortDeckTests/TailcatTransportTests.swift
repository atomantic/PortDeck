import Security
import SwiftData
import XCTest
@testable import PortDeck

final class TailcatTransportTests: XCTestCase {
    func testNativeTailcatKeychainRoundTrip() throws {
        let service = "net.shadowpuppet.PortDeck.tailcat-native-test.\(UUID().uuidString)"
        let client = SystemKeychainItemClient()
        let scope: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false
        ]
        var probe = scope
        probe[kSecReturnData as String] = true
        probe[kSecMatchLimit as String] = kSecMatchLimitOne
        let status = client.copyMatching(probe).status
        if status == errSecMissingEntitlement {
            throw XCTSkip("Native Tailcat Keychain coverage requires an ad hoc signed simulator host.")
        }
        XCTAssertEqual(status, errSecItemNotFound)
        defer { XCTAssertEqual(client.delete(scope), errSecSuccess) }
        let store = KeychainTailcatConnectionStore(service: service)
        let identity = try store.devicePrivateKey()
        XCTAssertTrue(identity == (try store.devicePrivateKey()))
        let id = UUID()
        let connection = TailcatConnection(address: "tcUNIT-placeholder", origin: "http://127.0.0.1:5565", password: "native-unit-password")
        try store.setConnection(connection, for: id)
        XCTAssertTrue(try store.connection(for: id) == connection)
        try store.removeConnection(for: id)
        XCTAssertNil(try store.connection(for: id))
        XCTAssertTrue(identity == (try store.devicePrivateKey()))
    }

    func testNativeIdentityRoundTripAndMalformedAddressAreLocal() throws {
        let factory = NativeTailcatFactory()
        let key = NativeTailcatFactory.newDeviceKey()
        let publicKey = try factory.publicKey(privateKey: key)
        XCTAssertTrue(publicKey.hasPrefix("nodekey:"))
        XCTAssertEqual(publicKey, try factory.publicKey(privateKey: key))
        XCTAssertThrowsError(try factory.inspect(address: "tcINVALID-test-secret")) { error in
            XCTAssertFalse(error.localizedDescription.contains("tcINVALID-test-secret"))
        }
    }

    func testSecretsAndIdentityAlwaysUseDeviceOnlyKeychain() throws {
        let keychain = InMemoryKeychainItemClient()
        let store = KeychainTailcatConnectionStore(service: "unit-tailcat", keychain: keychain, makeIdentity: { "unit-private-key" })
        let id = UUID()
        let connection = TailcatConnection(address: "tcUNIT-placeholder", origin: "http://127.0.0.1:5565", password: "unit-password")
        try store.setConnection(connection, for: id)
        XCTAssertEqual(try store.connection(for: id), connection)
        XCTAssertEqual(try store.devicePrivateKey(), "unit-private-key")
        XCTAssertEqual(try store.devicePrivateKey(), "unit-private-key")
        try store.removeConnection(for: id)
        XCTAssertNil(try store.connection(for: id))
        for call in keychain.calls {
            XCTAssertEqual(call.query[kSecAttrSynchronizable as String] as? Bool, false)
            if call.operation == .add {
                XCTAssertEqual(call.query[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
            }
        }
        XCTAssertNotNil(keychain.data(account: "device-identity"))
    }

    func testAccessGroupIsolatesCollidingSharedDraftsItemsAndFailsClosedWhenMissing() throws {
        let keychain = InMemoryKeychainItemClient()
        let service = "unit-tailcat-isolation"
        let privateGroup = "TEAM.net.shadowpuppet.PortDeck"
        let sharedGroup = "TEAM.net.shadowpuppet.PortDeck.shared-drafts"
        let store = KeychainTailcatConnectionStore(
            service: service,
            keychain: keychain,
            accessGroup: privateGroup,
            makeIdentity: { "private-device-key" }
        )
        let id = UUID()
        let poisonedConnection = try JSONEncoder().encode(
            TailcatConnection(address: "tcPOISON-placeholder", origin: "http://127.0.0.1:5565", password: "poisoned")
        )
        let poisonedIdentity = Data("poisoned-device-key".utf8)
        keychain.seed(service: service, account: id.uuidString, data: poisonedConnection, synchronizable: false, accessGroup: sharedGroup)
        keychain.seed(service: service, account: "device-identity", data: poisonedIdentity, synchronizable: false, accessGroup: sharedGroup)

        XCTAssertNil(try store.connection(for: id))
        XCTAssertEqual(try store.devicePrivateKey(), "private-device-key")

        let privateConnection = TailcatConnection(address: "tcPRIVATE-placeholder", origin: "http://127.0.0.1:5565", password: "private-password")
        try store.setConnection(privateConnection, for: id)
        XCTAssertEqual(try store.connection(for: id), privateConnection)
        try store.removeConnection(for: id)
        XCTAssertNil(try store.connection(for: id))

        XCTAssertEqual(keychain.attributes(service: service, account: id.uuidString, synchronizable: false, accessGroup: sharedGroup)?[kSecValueData as String] as? Data, poisonedConnection)
        XCTAssertEqual(keychain.attributes(service: service, account: "device-identity", synchronizable: false, accessGroup: sharedGroup)?[kSecValueData as String] as? Data, poisonedIdentity)
        XCTAssertTrue(keychain.calls.allSatisfy { $0.query[kSecAttrAccessGroup as String] as? String == privateGroup })

        for missing in [nil, ""] as [String?] {
            let unconfiguredClient = InMemoryKeychainItemClient()
            let unconfigured = KeychainTailcatConnectionStore(service: service, keychain: unconfiguredClient, accessGroup: missing, makeIdentity: { "unused" })
            XCTAssertThrowsError(try unconfigured.connection(for: id)) { error in
                guard case CredentialStoreError.missingAccessGroup = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertThrowsError(try unconfigured.setConnection(privateConnection, for: id)) { error in
                guard case CredentialStoreError.missingAccessGroup = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertThrowsError(try unconfigured.removeConnection(for: id)) { error in
                guard case CredentialStoreError.missingAccessGroup = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertThrowsError(try unconfigured.devicePrivateKey()) { error in
                guard case CredentialStoreError.missingAccessGroup = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertTrue(unconfiguredClient.calls.isEmpty)
        }
    }

    func testNativeTailcatAccessGroupIsolationAndLegacyDefaultGroupCompatibility() throws {
        let service = "net.shadowpuppet.PortDeck.tailcat-isolation-test.\(UUID().uuidString)"
        let (privateGroup, draftGroup) = try requireNativeKeychainAccessGroups(service: service, synchronizable: false)
        let client = SystemKeychainItemClient()

        let id = UUID()
        let legacyID = UUID()
        let poisonedConnection = try JSONEncoder().encode(
            TailcatConnection(address: "tcPOISON-placeholder", origin: "http://127.0.0.1:5565", password: "poisoned")
        )
        let poisonedIdentity = Data("poisoned-device-key".utf8)
        let legacyConnection = TailcatConnection(address: "tcLEGACY-placeholder", origin: "http://127.0.0.1:5565", password: "legacy-password")

        let draftConnectionQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: draftGroup,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
            kSecAttrSynchronizable as String: false
        ]
        var draftConnectionInsert = draftConnectionQuery
        draftConnectionInsert[kSecValueData as String] = poisonedConnection
        draftConnectionInsert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        XCTAssertEqual(client.add(draftConnectionInsert), errSecSuccess)

        let draftIdentityQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: draftGroup,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "device-identity",
            kSecAttrSynchronizable as String: false
        ]
        var draftIdentityInsert = draftIdentityQuery
        draftIdentityInsert[kSecValueData as String] = poisonedIdentity
        draftIdentityInsert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        XCTAssertEqual(client.add(draftIdentityInsert), errSecSuccess)

        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: legacyID.uuidString,
            kSecAttrSynchronizable as String: false
        ]
        var legacyInsert = legacyQuery
        legacyInsert[kSecValueData as String] = try JSONEncoder().encode(legacyConnection)
        legacyInsert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        XCTAssertEqual(client.add(legacyInsert), errSecSuccess)

        let privateScope: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: privateGroup,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false
        ]
        defer {
            _ = client.delete(draftConnectionQuery)
            _ = client.delete(draftIdentityQuery)
            _ = client.delete(legacyQuery)
            _ = client.delete(privateScope)
        }

        let store = KeychainTailcatConnectionStore(service: service, makeIdentity: { "native-private-device-key" })
        XCTAssertEqual(try store.connection(for: legacyID), legacyConnection)
        var updatedLegacy = legacyConnection
        updatedLegacy.password = "legacy-updated"
        try store.setConnection(updatedLegacy, for: legacyID)
        XCTAssertEqual(try store.connection(for: legacyID), updatedLegacy)

        XCTAssertNil(try store.connection(for: id))
        XCTAssertEqual(try store.devicePrivateKey(), "native-private-device-key")
        let privateConnection = TailcatConnection(address: "tcPRIVATE-placeholder", origin: "http://127.0.0.1:5565", password: "private-password")
        try store.setConnection(privateConnection, for: id)
        XCTAssertEqual(try store.connection(for: id), privateConnection)
        try store.removeConnection(for: id)

        for (query, expected) in [(draftConnectionQuery, poisonedConnection), (draftIdentityQuery, poisonedIdentity)] {
            var read = query
            read[kSecReturnData as String] = true
            read[kSecMatchLimit as String] = kSecMatchLimitOne
            let result = client.copyMatching(read)
            XCTAssertEqual(result.status, errSecSuccess)
            XCTAssertEqual(result.item as? Data, expected)
        }
    }

    func testInaccessibleIdentityIsNotRegenerated() throws {
        let keychain = InMemoryKeychainItemClient()
        keychain.failures = [.init(operation: .read, status: errSecInteractionNotAllowed)]
        let store = KeychainTailcatConnectionStore(keychain: keychain, makeIdentity: { XCTFail("regenerated an inaccessible identity"); return "invalid" })
        XCTAssertThrowsError(try store.devicePrivateKey())
        XCTAssertFalse(keychain.calls.contains { $0.operation == .add })
    }

    func testPasswordSyncNeverMigratesTailcatCredentials() throws {
        let keychain = InMemoryKeychainItemClient()
        let privateStore = KeychainTailcatConnectionStore(keychain: keychain)
        let direct = TailcatTestCredentialStore()
        let privateID = UUID(), directID = UUID()
        try privateStore.setConnection(TailcatConnection(address: "tcUNIT-placeholder", origin: "http://127.0.0.1:5565", password: "private-password"), for: privateID)
        let credentials = TailcatAwareCredentialStore(direct: direct, tailcat: privateStore)

        XCTAssertEqual(try credentials.password(for: privateID), "private-password")
        try credentials.setPassword("updated-private", for: privateID)
        try credentials.migratePasswords(for: [privateID, directID], toICloud: true)
        XCTAssertEqual(try privateStore.connection(for: privateID)?.password, "updated-private")
        XCTAssertEqual(direct.migratedIDs, [directID])
        XCTAssertTrue(direct.writtenIDs.isEmpty)
    }

    func testMissingPairingNeverFallsThroughToDNSOrDirectTransport() async throws {
        let pool = makePool().pool
        let direct = TailcatTestHTTPTransport()
        let transport = TailcatRoutingTransport(pool: pool, direct: direct)
        do {
            _ = try await transport.data(for: URLRequest(url: TailcatEndpoint.make(profileID: UUID())))
            XCTFail("missing pairing was routed")
        } catch { XCTAssertTrue(error is TailcatError) }
        XCTAssertNil(direct.lastRequest)
    }

    func testRoutingPreservesRequestAndUsesOnlyAuthenticatedLocalProxy() async throws {
        let (pool, _, tunnel) = makePool()
        let id = UUID()
        _ = try await pool.stage(testConnection, for: id)
        let direct = TailcatTestHTTPTransport()
        let transport = TailcatRoutingTransport(pool: pool, direct: direct)
        var url = TailcatEndpoint.make(profileID: id)
        url.append(path: "/api/palette/action/brain_capture")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = Data("private capture".utf8)
        request.setValue("Bearer operator-session", forHTTPHeaderField: "Authorization")
        _ = try await transport.data(for: request)
        let routed = try XCTUnwrap(direct.lastRequest)
        XCTAssertEqual(routed.url?.host, "127.0.0.1")
        XCTAssertEqual(routed.url?.port, 19443)
        XCTAssertEqual(routed.url?.path, request.url?.path)
        XCTAssertEqual(routed.httpBody, request.httpBody)
        XCTAssertEqual(routed.value(forHTTPHeaderField: "Authorization"), "Bearer operator-session")
        XCTAssertEqual(routed.value(forHTTPHeaderField: "X-PortDeck-Tunnel"), tunnel.token)
        XCTAssertFalse(routed.httpShouldHandleCookies)
        XCTAssertFalse(routed.url!.absoluteString.contains(testConnection.address))
        await pool.discardDraft(for: id)
        XCTAssertEqual(tunnel.closeCount, 1)
    }

    func testRoutingPreservesQueryItems() async throws {
        let (pool, _, _) = makePool()
        let id = UUID()
        _ = try await pool.stage(testConnection, for: id)
        let direct = TailcatTestHTTPTransport()
        let transport = TailcatRoutingTransport(pool: pool, direct: direct)
        var url = TailcatEndpoint.make(profileID: id)
        url.append(path: "/api/palette/manifest")
        url.append(queryItems: [URLQueryItem(name: "actionsOnly", value: "1")])
        _ = try await transport.data(for: URLRequest(url: url))
        let routed = try XCTUnwrap(direct.lastRequest)
        XCTAssertEqual(routed.url?.host, "127.0.0.1")
        XCTAssertEqual(routed.url?.path, "/api/palette/manifest")
        XCTAssertEqual(routed.url?.query, "actionsOnly=1")
        await pool.discardDraft(for: id)
    }

    func testClientSessionLoginAndBearerSurviveTheTailcatRouteRewrite() async throws {
        let (pool, _, tunnel) = makePool()
        let id = UUID()
        _ = try await pool.stage(testConnection, for: id)
        let direct = ScriptedTransport { request in
            request.url?.path == "/api/auth/login"
                ? .init(headers: ["Set-Cookie": "portos_auth_5565=tunnel-session; HttpOnly; SameSite=Strict; Path=/"])
                : .init(body: #"{"ok":true,"result":{"ok":true,"summary":"Captured"}}"#)
        }
        let client = PortOSAPIClient(transport: TailcatRoutingTransport(pool: pool, direct: direct))

        _ = try await client.invokeAction(
            id: "brain_capture", arguments: ["text": .string("private")],
            baseURL: TailcatEndpoint.make(profileID: id), password: "unit-password"
        )

        let requests = await direct.requests
        XCTAssertEqual(requests.map { $0.url?.path ?? "" }, ["/api/auth/login", "/api/palette/action/brain_capture"])
        XCTAssertTrue(requests.allSatisfy { $0.url?.host == "127.0.0.1" && $0.url?.port == 19443 })
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "X-PortDeck-Tunnel") == tunnel.token })
        XCTAssertTrue(requests.allSatisfy { !$0.httpShouldHandleCookies })
        XCTAssertNil(requests[0].value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(requests[1].value(forHTTPHeaderField: "Authorization"), "Bearer tunnel-session")
        XCTAssertEqual(requests.map(\.timeoutInterval), [15, 330])
        let stored = await client.sessions.token(for: TailcatEndpoint.make(profileID: id).absoluteString)
        XCTAssertEqual(stored, "tunnel-session")
        await pool.discardDraft(for: id)
    }

    @MainActor
    func testBackgroundingClosesTheTunnelOnlyAfterTheSendFinishes() async throws {
        let (pool, _, tunnel) = makePool()
        let id = UUID()
        _ = try await pool.stage(testConnection, for: id)
        let started = expectation(description: "send in flight")
        let closed = expectation(description: "tunnels closed")
        let (reply, sendReply) = AsyncStream.makeStream(of: Void.self)
        let direct = HeldTransport(started: { started.fulfill() }, reply: reply)
        let writes = BackgroundWrites { _ in {} }
        let client = PortOSAPIClient(transport: TailcatRoutingTransport(pool: pool, direct: direct), writes: writes)
        let send = Task {
            let _: JSONValue = try await client.request(
                baseURL: TailcatEndpoint.make(profileID: id), path: "/api/unit", method: "POST"
            )
        }
        await fulfillment(of: [started], timeout: 1)

        writes.runWhenIdle {
            await pool.disconnectAll()
            closed.fulfill()
        }
        XCTAssertEqual(tunnel.closeCount, 0)
        sendReply.yield()

        try await send.value
        await fulfillment(of: [closed], timeout: 1)
        XCTAssertEqual(tunnel.closeCount, 1)
    }

    func testDirectProfilesKeepTheirOriginalTransport() async throws {
        let direct = TailcatTestHTTPTransport()
        let transport = TailcatRoutingTransport(pool: makePool().pool, direct: direct)
        let request = URLRequest(url: URL(string: "https://unit.example.invalid:5555/api/system/health")!)
        _ = try await transport.data(for: request)
        XCTAssertEqual(direct.lastRequest?.url, request.url)
        XCTAssertNil(direct.lastRequest?.value(forHTTPHeaderField: "X-PortDeck-Tunnel"))
    }

    func testPersistedPairingSurvivesDisconnectAndForgetRemovesOnlyIt() async throws {
        let (pool, store, tunnel) = makePool()
        let id = UUID()
        _ = try await pool.stage(testConnection, for: id)
        XCTAssertNil(try store.connection(for: id))
        _ = try await pool.route(TailcatEndpoint.make(profileID: id))
        try await pool.persistDraft(for: id)
        await pool.discardDraft(for: id)
        XCTAssertEqual(tunnel.closeCount, 0)
        await pool.disconnectAll()
        XCTAssertEqual(tunnel.closeCount, 1)
        XCTAssertEqual(try store.connection(for: id), testConnection)
        try await pool.forget(id)
        XCTAssertNil(try store.connection(for: id))
        XCTAssertEqual(try store.devicePrivateKey(), "unit-private-key")
    }

    @MainActor
    func testFailedProfileRemovalRestoresPairingAndPasswordBeforeRetry() async throws {
        let container = try ModelContainer(for: PortOSInstance.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        context.autosaveEnabled = false
        let (pool, store, _) = makePool()
        let id = UUID()
        try store.setConnection(testConnection, for: id)
        let instance = PortOSInstance(localID: id, baseURL: TailcatEndpoint.make(profileID: id), health:
            PortOSHealth(status: "ok", version: "1", hostname: "Unit", instanceID: "private-instance", name: "Unit", authRequired: true, scheme: "http"))
        context.insert(instance)
        try context.save()
        let suite = "TailcatRemovalTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var failSave = true
        let state = AppState(api: inMemorySessionClient(pool), defaults: defaults, tailcat: pool, saveFleetRemoval: { context in
            if failSave { throw CocoaError(.fileWriteUnknown) }
            try context.save()
        })
        state.select(instance)
        await assertAsyncThrows(try await state.removeFleetInstance(instance, modelContext: context))
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PortOSInstance>()), 1)
        XCTAssertEqual(try store.connection(for: id), testConnection)
        XCTAssertEqual(try state.credentials.password(for: id), testConnection.password)
        XCTAssertEqual(state.selectedInstanceID, id)
        failSave = false
        try await state.removeFleetInstance(instance, modelContext: context)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PortOSInstance>()), 0)
        XCTAssertNil(try store.connection(for: id))
        XCTAssertNil(state.selectedInstanceID)
    }

    @MainActor
    func testFailedRemovalKeepsSessionWhetherOrNotThePairingRestores() async throws {
        for pairingRestoreFails in [false, true] {
            let container = try ModelContainer(for: PortOSInstance.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
            let context = container.mainContext
            context.autosaveEnabled = false
            let pairingKeychain = InMemoryKeychainItemClient()
            let store = KeychainTailcatConnectionStore(keychain: pairingKeychain, makeIdentity: { "unit-private-key" })
            let pool = TailcatTunnelPool(store: store, factory: TailcatTestFactory(tunnel: TailcatTestTunnel()))
            let id = UUID()
            let url = TailcatEndpoint.make(profileID: id)
            try store.setConnection(testConnection, for: id)
            let instance = PortOSInstance(localID: id, baseURL: url, health:
                PortOSHealth(status: "ok", version: "1", hostname: "Unit", instanceID: "private-instance", name: "Unit", authRequired: true, scheme: "http"))
            context.insert(instance)
            try context.save()
            let suite = "TailcatRemovalTests.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let http = TailcatTestHTTPTransport()
            let sessionKeychain = InMemoryKeychainItemClient()
            let api = PortOSAPIClient(
                transport: TailcatRoutingTransport(pool: pool, direct: http),
                sessions: OperatorSessionFixture.store(sessionKeychain)
            )
            let state = AppState(api: api, defaults: defaults, tailcat: pool, saveFleetRemoval: { _ in
                if pairingRestoreFails {
                    pairingKeychain.failures = [.init(operation: .add, status: errSecInteractionNotAllowed)]
                }
                throw CocoaError(.fileWriteUnknown)
            })
            let key = instance.baseURLString
            await state.api.sessions.seed("operator-session", for: key)

            await assertAsyncThrows(try await state.removeFleetInstance(instance, modelContext: context)) { error in
                if pairingRestoreFails {
                    guard case TailcatError.pairingRestoreFailed = error else {
                        return XCTFail("Expected the pairing error, got \(error)")
                    }
                } else {
                    XCTAssertEqual((error as? CocoaError)?.code, .fileWriteUnknown)
                }
            }

            XCTAssertEqual(sessionKeychain.data(account: key), Data("operator-session".utf8))
            let kept = await state.api.sessions.token(for: key)
            XCTAssertEqual(kept, "operator-session")
            XCTAssertNil(http.lastRequest, "A failed removal must not log out")
        }
    }

    @MainActor
    func testPairingRemovalFailurePreservesRowSelectionAndTunnelWithoutRestoration() async throws {
        let fixture = try TailcatRemovalFixture()
        _ = try await fixture.pool.route(XCTUnwrap(fixture.instance.baseURL))
        fixture.keychain.failures = [.init(operation: .delete, status: errSecInteractionNotAllowed)]
        let previousWrites = fixture.keychain.calls.filter { $0.operation == .update || $0.operation == .add }.count

        await assertAsyncThrows(try await fixture.remove()) { error in
            guard case CredentialStoreError.keychain(errSecInteractionNotAllowed) = error else {
                return XCTFail("Expected the original pairing-removal error, got \(error)")
            }
        }
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<PortOSInstance>()), 1)
        XCTAssertEqual(fixture.state.selectedInstanceID, fixture.instance.localID)
        XCTAssertEqual(try fixture.store.connection(for: fixture.instance.localID), fixture.connection)
        XCTAssertEqual(fixture.saveCount, 0)
        XCTAssertEqual(fixture.keychain.calls.filter { $0.operation == .update || $0.operation == .add }.count, previousWrites)
        await Task.yield()
        XCTAssertEqual(fixture.tunnel.closeCount, 0)

        try await fixture.remove()
        await fulfillment(of: [fixture.disconnected], timeout: 2)
        XCTAssertEqual(fixture.saveCount, 1)
        XCTAssertEqual(fixture.tunnel.closeCount, 1)
        XCTAssertTrue(try fixture.context.fetch(FetchDescriptor<PortOSInstance>()).isEmpty)
        XCTAssertNil(fixture.state.selectedInstanceID)
        XCTAssertEqual(fixture.cloud.accessCount, 0)
    }

    @MainActor
    func testPairingRestorationFailureTakesPrecedenceAndRetainsRowSelectionAndTunnel() async throws {
        let fixture = try TailcatRemovalFixture()
        _ = try await fixture.pool.route(XCTUnwrap(fixture.instance.baseURL))
        fixture.failSave = true
        fixture.instance.localLabel = "Pending edit"
        fixture.keychain.failures = [.init(operation: .add, status: errSecInteractionNotAllowed)]

        await assertAsyncThrows(try await fixture.remove()) { error in
            guard case TailcatError.pairingRestoreFailed = error else {
                return XCTFail("Expected restoration error to replace save error, got \(error)")
            }
        }
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<PortOSInstance>()), 1)
        XCTAssertEqual(fixture.instance.localLabel, "Pending edit")
        XCTAssertEqual(fixture.state.selectedInstanceID, fixture.instance.localID)
        XCTAssertNil(try fixture.store.connection(for: fixture.instance.localID))
        XCTAssertEqual(fixture.saveCount, 1)
        await Task.yield()
        XCTAssertEqual(fixture.tunnel.closeCount, 0)
        XCTAssertEqual(fixture.cloud.accessCount, 0)
        await fixture.pool.disconnectAll()
    }

    @MainActor
    func testPairingSnapshotFailureDoesNotRemovePairingOrSaveDeletion() async throws {
        let fixture = try TailcatRemovalFixture()
        fixture.keychain.failures = [.init(operation: .read, status: errSecInteractionNotAllowed)]
        await assertAsyncThrows(try await fixture.remove())
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<PortOSInstance>()), 1)
        XCTAssertEqual(fixture.state.selectedInstanceID, fixture.instance.localID)
        XCTAssertEqual(try fixture.store.connection(for: fixture.instance.localID), fixture.connection)
        XCTAssertFalse(fixture.keychain.calls.contains { $0.operation == .delete })
        XCTAssertEqual(fixture.saveCount, 0)
        XCTAssertEqual(fixture.cloud.accessCount, 0)
    }

    @MainActor
    func testFleetSyncCannotExportOrOverwriteDeviceOwnedProfiles() async throws {
        let container = try ModelContainer(for: PortOSInstance.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let id = UUID()
        let health = PortOSHealth(status: "ok", version: "1", hostname: "Unit", instanceID: "private-instance", name: "Unit", authRequired: true, scheme: "http")
        let local = PortOSInstance(localID: id, baseURL: TailcatEndpoint.make(profileID: id), health: health)
        context.insert(local)
        try context.save()
        let cloudReplacement = PortOSInstance(localID: id, baseURL: URL(string: "https://other.example.invalid:5555")!, health: health)
        cloudReplacement.syncUpdatedAt = .distantFuture
        let cloud = TailcatTestFleetStore(profiles: [SyncedInstanceProfile(instance: cloudReplacement)])
        let coordinator = FleetSyncCoordinator(store: cloud, credentials: TailcatTestCredentialStore())
        _ = try await coordinator.synchronize(modelContext: context)
        XCTAssertTrue(local.usesTailcat)
        XCTAssertTrue(cloud.profiles.isEmpty)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PortOSInstance>()), 1)
    }

    private var testConnection: TailcatConnection {
        TailcatConnection(address: "tcUNIT-placeholder", origin: "http://127.0.0.1:5565", password: "unit-password")
    }

    private func makePool() -> (pool: TailcatTunnelPool, store: KeychainTailcatConnectionStore, tunnel: TailcatTestTunnel) {
        let store = KeychainTailcatConnectionStore(keychain: InMemoryKeychainItemClient(), makeIdentity: { "unit-private-key" })
        let tunnel = TailcatTestTunnel()
        return (TailcatTunnelPool(store: store, factory: TailcatTestFactory(tunnel: tunnel)), store, tunnel)
    }
}

private struct TailcatTestFactory: TailcatTunnelCreating {
    let tunnel: TailcatTestTunnel
    func inspect(address: String) throws -> TailcatAddressSummary { TailcatAddressSummary(publicKey: "unit-public-key", relays: ["relay.example.invalid"]) }
    func publicKey(privateKey: String) throws -> String { "unit-public-key" }
    func open(connection: TailcatConnection, privateKey: String) throws -> any TailcatLocalTunnel { tunnel }
}

private final class TailcatTestTunnel: TailcatLocalTunnel, @unchecked Sendable {
    let baseURL = URL(string: "http://127.0.0.1:19443")!
    let token = "unit-local-token"
    private let lock = NSLock()
    private var closes = 0
    var onClose: (@Sendable () -> Void)?
    var closeCount: Int { lock.withLock { closes } }
    func close() {
        lock.withLock { closes += 1 }
        onClose?()
    }
}

private final class TailcatTestHTTPTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var request: URLRequest?
    var lastRequest: URLRequest? { lock.withLock { request } }
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lock.withLock { self.request = request }
        return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

/// Holds its response until `reply` yields.
private struct HeldTransport: HTTPTransport {
    let started: @Sendable () -> Void
    let reply: AsyncStream<Void>

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        started()
        for await _ in reply { break }
        return (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!)
    }
}

private final class TailcatTestCredentialStore: CredentialStore, @unchecked Sendable {
    var migratedIDs: [UUID] = []
    var writtenIDs: [UUID] = []
    func password(for instanceID: UUID) throws -> String? { nil }
    func setPassword(_ password: String, for instanceID: UUID) throws { writtenIDs.append(instanceID) }
    func removePassword(for instanceID: UUID) throws {}
    func migratePasswords(for instanceIDs: [UUID], toICloud: Bool) throws { migratedIDs = instanceIDs }
}

private final class TailcatTestFleetStore: FleetSyncStore, @unchecked Sendable {
    var profiles: [SyncedInstanceProfile]
    var accessCount = 0
    init(profiles: [SyncedInstanceProfile]) { self.profiles = profiles }
    func loadProfiles() throws -> [SyncedInstanceProfile] { accessCount += 1; return profiles }
    func saveProfiles(_ profiles: [SyncedInstanceProfile]) throws { accessCount += 1; self.profiles = profiles }
}

@MainActor
private final class TailcatRemovalFixture {
    let keychain = InMemoryKeychainItemClient()
    let store: KeychainTailcatConnectionStore
    let tunnel = TailcatTestTunnel()
    let pool: TailcatTunnelPool
    let context: ModelContext
    let instance: PortOSInstance
    let connection = TailcatConnection(address: "tcUNIT-placeholder", origin: "http://127.0.0.1:5565", password: "unit-password")
    let cloud = TailcatTestFleetStore(profiles: [])
    let disconnected = XCTestExpectation(description: "Tunnel disconnects after persisted deletion")
    let suite = "TailcatRemovalFixture.\(UUID().uuidString)"
    let defaults: UserDefaults
    var failSave = false
    var saveCount = 0
    var http: any HTTPTransport = TailcatTestHTTPTransport()
    lazy var state = AppState(api: inMemorySessionClient(pool, direct: http), fleetSyncStore: cloud, defaults: defaults, tailcat: pool, saveFleetRemoval: { [unowned self] context in
        saveCount += 1
        XCTAssertEqual(tunnel.closeCount, 0, "Persistence must precede disconnection")
        if failSave { throw CocoaError(.fileWriteUnknown) }
        try context.save()
    })

    init(http: (any HTTPTransport)? = nil) throws {
        if let http { self.http = http }
        store = KeychainTailcatConnectionStore(keychain: keychain, makeIdentity: { "unit-private-key" })
        pool = TailcatTunnelPool(store: store, factory: TailcatTestFactory(tunnel: tunnel))
        let container = try ModelContainer(for: PortOSInstance.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = ModelContext(container)
        context.autosaveEnabled = false
        let id = UUID()
        instance = PortOSInstance(localID: id, baseURL: TailcatEndpoint.make(profileID: id), health:
            PortOSHealth(status: "ok", version: "1", hostname: "Unit", instanceID: "private-instance", name: "Unit", authRequired: true, scheme: "http"))
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: AppState.iCloudSyncKey)
        context.insert(instance)
        try context.save()
        try store.setConnection(connection, for: id)
        let disconnected = disconnected
        tunnel.onClose = { disconnected.fulfill() }
        state.select(instance)
    }

    deinit { defaults.removePersistentDomain(forName: suite) }
    func remove() async throws { try await state.removeFleetInstance(instance, modelContext: context) }
}

/// Keeps removal tests off the device Keychain while exercising session cleanup.
private func inMemorySessionClient(
    _ pool: TailcatTunnelPool, direct: any HTTPTransport = TailcatTestHTTPTransport()
) -> PortOSAPIClient {
    PortOSAPIClient(
        transport: TailcatRoutingTransport(pool: pool, direct: direct),
        sessions: OperatorSessionFixture.store(InMemoryKeychainItemClient())
    )
}

// MARK: - Session revocation during removal

extension TailcatTransportTests {
    @MainActor
    func testRemovalLogsOutThroughTheOpenTunnelBeforeClosingIt() async throws {
        let (fixture, http) = try await revocationFixture()
        _ = try await fixture.pool.route(XCTUnwrap(fixture.instance.baseURL))
        let writes = fixture.pairingWrites

        try await fixture.remove()
        await fulfillment(of: [fixture.disconnected], timeout: 2)

        XCTAssertEqual(http.events.values, ["logout Bearer operator-session", "close"])
        let request = try XCTUnwrap(http.lastRequest)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.port, 19443)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-PortDeck-Tunnel"), fixture.tunnel.token)
        XCTAssertNil(try fixture.store.connection(for: fixture.instance.localID))
        XCTAssertEqual(fixture.pairingWrites, writes)
    }

    @MainActor
    func testRemovalOpensTunnelFromCapturedPairingAndClosesItWhenLogoutFails() async throws {
        let (fixture, http) = try await revocationFixture()
        http.fails = true
        // The device identity is created here, so later writes would be the pairing's.
        _ = try fixture.store.devicePrivateKey()
        let writes = fixture.pairingWrites

        try await fixture.remove()
        await fulfillment(of: [fixture.disconnected], timeout: 2)

        XCTAssertEqual(http.events.values, ["logout Bearer operator-session", "close"])
        XCTAssertNil(try fixture.store.connection(for: fixture.instance.localID))
        XCTAssertEqual(fixture.pairingWrites, writes)
    }

    @MainActor
    func testFailedSaveNeitherLogsOutNorClosesTheTunnel() async throws {
        let (fixture, http) = try await revocationFixture()
        _ = try await fixture.pool.route(XCTUnwrap(fixture.instance.baseURL))
        fixture.failSave = true

        await assertAsyncThrows(try await fixture.remove())

        XCTAssertEqual(http.events.values, [])
        XCTAssertEqual(fixture.tunnel.closeCount, 0)
        XCTAssertEqual(try fixture.store.connection(for: fixture.instance.localID), fixture.connection)
        await fixture.pool.disconnectAll()
    }

    func testRetiringAProfileNeverClosesTheTunnelOfItsNewPairing() async throws {
        let factory = SequencedTailcatFactory()
        let store = KeychainTailcatConnectionStore(keychain: InMemoryKeychainItemClient(), makeIdentity: { "unit-private-key" })
        let pool = TailcatTunnelPool(store: store, factory: factory)
        let id = UUID()
        let url = TailcatEndpoint.make(profileID: id)
        let pairing = TailcatConnection(address: "tcUNIT-placeholder", origin: "http://127.0.0.1:5565")
        var closes: [Int] { factory.tunnels.map(\.closeCount) }
        func remove() throws -> Int {
            try pool.removeSavedConnection(for: id)
            return pool.endPairing(for: id)
        }
        func pairAndRoute() async throws {
            try store.setConnection(pairing, for: id)
            _ = try await pool.route(url)
        }
        try await pairAndRoute()
        let first = try remove()
        let (started, didStart) = AsyncStream.makeStream(of: Void.self)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        defer { release.finish() }

        let retiring = Task {
            await pool.retire(id, generation: first, previous: pairing) {
                didStart.finish()
                for await _ in released {}
            }
            // A revocation that never runs must fail the assertions, not hang them.
            didStart.finish()
        }
        for await _ in started {}
        // Other callers cannot use the removed pairing while its logout is in flight.
        await assertAsyncThrows(try await pool.route(url))
        try await pairAndRoute()
        release.finish()
        await retiring.value
        XCTAssertEqual(closes, [1, 0])

        // Paired and routed again before the retirement runs: the old tunnel is
        // replaced, and the retirement uses one of its own.
        let second = try remove()
        try await pairAndRoute()
        XCTAssertEqual(closes, [1, 1, 0])
        await pool.retire(id, generation: second, previous: pairing) {}
        XCTAssertEqual(closes, [1, 1, 0, 1])

        // A late retirement leaves a later removal's tunnel for that removal.
        let third = try remove()
        await pool.retire(id, generation: second, previous: pairing) {}
        XCTAssertEqual(closes, [1, 1, 0, 1, 1])
        await pool.retire(id, generation: third, previous: pairing) {}
        XCTAssertEqual(closes, [1, 1, 1, 1, 1])
    }

    func testRetirementDeadlineClosesTheTunnelUnderAStalledLogout() async throws {
        let tunnel = TailcatTestTunnel()
        let (closed, didClose) = AsyncStream.makeStream(of: Void.self)
        tunnel.onClose = { didClose.finish() }
        let pool = TailcatTunnelPool(
            store: KeychainTailcatConnectionStore(keychain: InMemoryKeychainItemClient(), makeIdentity: { "unit-private-key" }),
            factory: TailcatTestFactory(tunnel: tunnel)
        )
        let pairing = TailcatConnection(address: "tcUNIT-placeholder", origin: "http://127.0.0.1:5565")
        let retired = expectation(description: "Retirement finished")

        // This logout ends only when its tunnel closes, like a response that never completes.
        Task {
            await pool.retire(UUID(), generation: 0, previous: pairing, deadline: .milliseconds(20)) {
                for await _ in closed {}
            }
            retired.fulfill()
        }
        await fulfillment(of: [retired], timeout: 5)

        XCTAssertGreaterThan(tunnel.closeCount, 0)
    }

    /// A removable Tailcat profile with a session, recording logout and tunnel close.
    @MainActor
    private func revocationFixture() async throws -> (TailcatRemovalFixture, TailcatLogoutTransport) {
        let http = TailcatLogoutTransport()
        let fixture = try TailcatRemovalFixture(http: http)
        let events = http.events
        let disconnected = fixture.disconnected
        fixture.tunnel.onClose = {
            events.append("close")
            disconnected.fulfill()
        }
        await fixture.state.api.sessions.seed("operator-session", for: try XCTUnwrap(fixture.instance.baseURL).absoluteString)
        return (fixture, http)
    }
}

private extension TailcatRemovalFixture {
    var pairingWrites: Int { keychain.calls.filter { $0.operation == .update || $0.operation == .add }.count }
}

private final class TailcatEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var values: [String] { lock.withLock { recorded } }
    func append(_ event: String) { lock.withLock { recorded.append(event) } }
}

private final class TailcatLogoutTransport: HTTPTransport, @unchecked Sendable {
    let events = TailcatEventLog()
    var fails = false
    private let lock = NSLock()
    private var request: URLRequest?
    var lastRequest: URLRequest? { lock.withLock { request } }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        lock.withLock { self.request = request }
        let path = request.url?.path == "/api/auth/logout" ? "logout" : "unexpected"
        events.append("\(path) \(request.value(forHTTPHeaderField: "Authorization") ?? "")")
        if fails { throw URLError(.timedOut) }
        return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

private final class SequencedTailcatFactory: TailcatTunnelCreating, @unchecked Sendable {
    private let lock = NSLock()
    private var opened: [TailcatTestTunnel] = []
    var tunnels: [TailcatTestTunnel] { lock.withLock { opened } }
    func inspect(address: String) throws -> TailcatAddressSummary { TailcatAddressSummary(publicKey: "unit-public-key", relays: []) }
    func publicKey(privateKey: String) throws -> String { "unit-public-key" }
    func open(connection: TailcatConnection, privateKey: String) throws -> any TailcatLocalTunnel {
        let tunnel = TailcatTestTunnel()
        lock.withLock { opened.append(tunnel) }
        return tunnel
    }
}
