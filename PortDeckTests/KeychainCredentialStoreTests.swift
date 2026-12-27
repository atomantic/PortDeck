import Security
import SwiftData
import XCTest
@testable import PortDeck

final class KeychainCredentialStoreTests: XCTestCase {
    private let service = "KeychainCredentialStoreTests.\(UUID().uuidString)"

    func testDeviceOnlyInsertUpdateReadAndRemovalKeepProfilesAndServicesIsolated() throws {
        let client = InMemoryKeychainItemClient()
        let store = makeStore(client)
        let first = UUID(), second = UUID()
        client.seed(service: "unrelated", account: first.uuidString, data: Data("other service".utf8), synchronizable: false)

        try store.setPassword("first", for: first)
        try store.setPassword("second", for: second)
        try store.setPassword("updated", for: first)
        XCTAssertEqual(try store.password(for: first), "updated")
        XCTAssertEqual(try store.password(for: second), "second")
        for id in [first, second] {
            let item = try XCTUnwrap(client.attributes(service: service, account: id.uuidString, synchronizable: false))
            XCTAssertEqual(item[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
            XCTAssertNil(client.attributes(service: service, account: id.uuidString, synchronizable: true))
        }
        for call in client.calls {
            XCTAssertEqual(call.query[kSecClass as String] as? String, kSecClassGenericPassword as String)
            XCTAssertEqual(call.query[kSecAttrService as String] as? String, service)
            XCTAssertNotNil(call.query[kSecAttrAccount as String])
            XCTAssertEqual(call.query[kSecAttrSynchronizable as String] as? Bool, false)
        }
        try store.removePassword(for: first)
        XCTAssertNil(try store.password(for: first))
        XCTAssertEqual(try store.password(for: second), "second")
        XCTAssertNotNil(client.attributes(service: "unrelated", account: first.uuidString, synchronizable: false))
        try store.setPassword("", for: second)
        XCTAssertNil(try store.password(for: second))
        XCTAssertNoThrow(try store.removePassword(for: first))
    }

    func testReadsPreferredNamespaceThenFallbackInBothModes() throws {
        for enabled in [false, true] {
            let client = InMemoryKeychainItemClient()
            let store = makeStore(client, enabled: enabled)
            let both = UUID(), fallback = UUID()
            seed(client, both, "local", sync: false)
            seed(client, both, "cloud", sync: true)
            seed(client, fallback, "fallback", sync: !enabled)
            XCTAssertEqual(try store.password(for: both), enabled ? "cloud" : "local")
            XCTAssertEqual(try store.password(for: fallback), "fallback")
            XCTAssertNil(try store.password(for: UUID()))
            let reads = client.calls.filter { $0.operation == .read }
            XCTAssertEqual(reads.map { $0.query[kSecAttrSynchronizable as String] as? Bool },
                           [enabled, enabled, !enabled, enabled, !enabled])
            for call in reads {
                XCTAssertEqual(call.query[kSecReturnData as String] as? Bool, true)
                XCTAssertEqual(call.query[kSecMatchLimit as String] as? String, kSecMatchLimitOne as String)
            }
        }
    }

    func testMalformedDataAndSecurityReadErrorsDoNotFallBackAsIfMissing() throws {
        let client = InMemoryKeychainItemClient()
        let store = makeStore(client)
        let id = UUID()
        client.seed(service: service, account: id.uuidString, data: Data([0xff]), synchronizable: false)
        seed(client, id, "cloud backup", sync: true)
        XCTAssertThrowsError(try store.password(for: id)) { error in
            guard case CredentialStoreError.invalidData = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(client.calls.count, 1)
        client.failures = [.init(operation: .read, status: errSecInteractionNotAllowed)]
        assertStatus(errSecInteractionNotAllowed) { _ = try store.password(for: id) }
        XCTAssertEqual(client.calls.count, 2)
        client.failures = [.init(operation: .read, status: errSecSuccess)] // A successful response without data is also invalid.
        XCTAssertThrowsError(try store.password(for: id)) { error in
            guard case CredentialStoreError.invalidData = error else { return XCTFail("Unexpected error: \(error)") }
        }
        let fallback = UUID()
        seed(client, fallback, "cloud backup", sync: true)
        client.failures = [.init(operation: .read, status: errSecAuthFailed, synchronizable: true)]
        assertStatus(errSecAuthFailed) { _ = try store.password(for: fallback) }
    }

    func testOptInWritesDestinationBeforeDeletingSourceAndKeepsProfilesIsolated() throws {
        let client = InMemoryKeychainItemClient()
        let store = makeStore(client, enabled: true)
        let first = UUID(), second = UUID()
        seed(client, first, "first", sync: false)
        seed(client, second, "second", sync: false)
        try store.migratePasswords(for: [first, second, UUID()], toICloud: true)
        for (id, expected) in [(first, "first"), (second, "second")] {
            XCTAssertEqual(try store.password(for: id), expected)
            XCTAssertNil(client.attributes(service: service, account: id.uuidString, synchronizable: false))
            let cloud = try XCTUnwrap(client.attributes(service: service, account: id.uuidString, synchronizable: true))
            XCTAssertEqual(cloud[kSecAttrAccessible as String] as? String, kSecAttrAccessibleAfterFirstUnlock as String)
            let calls = client.calls.filter { $0.query[kSecAttrAccount as String] as? String == id.uuidString }
            XCTAssertEqual(calls.prefix(4).map(\.operation), [.read, .update, .add, .delete])
            XCTAssertEqual(calls.prefix(4).map { $0.query[kSecAttrSynchronizable as String] as? Bool }, [false, true, true, false])
        }
    }

    func testOptInAddOrUpdateFailurePreservesLastReadableSource() throws {
        for operation in [InMemoryKeychainItemClient.Operation.add, .update] {
            let client = InMemoryKeychainItemClient()
            let store = makeStore(client)
            let id = UUID()
            seed(client, id, "last copy", sync: false)
            client.failures = [.init(operation: operation, status: errSecAuthFailed)]
            assertStatus(errSecAuthFailed) { try store.migratePasswords(for: [id], toICloud: true) }
            XCTAssertEqual(try store.password(for: id), "last copy")
            XCTAssertNotNil(client.attributes(service: service, account: id.uuidString, synchronizable: false))
            XCTAssertFalse(client.calls.contains { $0.operation == .delete })
        }
    }

    func testOptInDeleteFailureLeavesBothCopiesReadableAndRetryRecovers() throws {
        let client = InMemoryKeychainItemClient()
        let store = makeStore(client)
        let id = UUID()
        seed(client, id, "last copy", sync: false)
        client.failures = [.init(operation: .delete, status: errSecInteractionNotAllowed)]
        assertStatus(errSecInteractionNotAllowed) { try store.migratePasswords(for: [id], toICloud: true) }
        XCTAssertEqual(try store.password(for: id), "last copy")
        XCTAssertEqual(try makeStore(client, enabled: true).password(for: id), "last copy")
        XCTAssertNotNil(client.attributes(service: service, account: id.uuidString, synchronizable: false))
        XCTAssertNotNil(client.attributes(service: service, account: id.uuidString, synchronizable: true))
        try store.migratePasswords(for: [id], toICloud: true)
        XCTAssertNil(client.attributes(service: service, account: id.uuidString, synchronizable: false))
        XCTAssertEqual(try store.password(for: id), "last copy")
    }

    func testOptOutCreatesUsableLocalCopyAndRetainsCloudCopy() throws {
        let client = InMemoryKeychainItemClient()
        let store = makeStore(client)
        let id = UUID()
        seed(client, id, "cloud password", sync: true)
        try store.migratePasswords(for: [id], toICloud: false)
        XCTAssertEqual(try store.password(for: id), "cloud password")
        XCTAssertNotNil(client.attributes(service: service, account: id.uuidString, synchronizable: false))
        XCTAssertNotNil(client.attributes(service: service, account: id.uuidString, synchronizable: true))
        XCTAssertFalse(client.calls.contains { $0.operation == .delete })
        try store.removePassword(for: id)
        let removed = client.attributes(service: service, account: id.uuidString, synchronizable: false)
        XCTAssertEqual(removed?[kSecValueData as String] as? Data, Data(), "Only an empty marker may remain on the device")
        XCTAssertNil(try store.password(for: id), "A password removed on this device must not come back from iCloud")
        XCTAssertEqual(try makeStore(client, enabled: true).password(for: id), "cloud password")
    }

    func testPasswordRemovedWhileOptedOutStaysRemovedUntilReplacedOrRejoined() throws {
        let client = InMemoryKeychainItemClient()
        let store = makeStore(client)
        let replaced = UUID(), rejoined = UUID(), optedOutAgain = UUID()
        for id in [replaced, rejoined, optedOutAgain] {
            seed(client, id, "device password", sync: false)
            seed(client, id, "cloud password", sync: true)
            try store.removePassword(for: id)
            XCTAssertNil(try store.password(for: id))
        }

        // Another device can add the iCloud copy after this one removed its password.
        let addedLater = UUID()
        try store.removePassword(for: addedLater)
        seed(client, addedLater, "cloud password", sync: true)
        XCTAssertNil(try store.password(for: addedLater))

        try store.setPassword("new password", for: replaced)
        XCTAssertEqual(try store.password(for: replaced), "new password")

        // Rejoining uploads this device's winning profile, including its lack of a password.
        client.failures = [.init(operation: .delete, status: errSecAuthFailed, synchronizable: true)]
        assertStatus(errSecAuthFailed) { try store.migratePasswords(for: [rejoined], toICloud: true) }
        XCTAssertNil(try store.password(for: rejoined))
        try store.migratePasswords(for: [rejoined, addedLater], toICloud: true)
        for id in [rejoined, addedLater] {
            XCTAssertNil(client.attributes(service: service, account: id.uuidString, synchronizable: true))
            XCTAssertNil(client.attributes(service: service, account: id.uuidString, synchronizable: false))
        }

        // A newer remote profile keeps its password, including after another opt-out.
        try store.migratePasswords(for: [optedOutAgain], toICloud: false)
        XCTAssertEqual(try store.password(for: optedOutAgain), "cloud password")
    }

    func testSynchronizableSetUpdatesDestinationBeforeRemovingLocalAndRemovalClearsBoth() throws {
        let client = InMemoryKeychainItemClient()
        let store = makeStore(client, enabled: true)
        let id = UUID()
        seed(client, id, "local", sync: false)
        seed(client, id, "old cloud", sync: true)
        try store.setPassword("new cloud", for: id)
        XCTAssertEqual(client.calls.map(\.operation), [.update, .delete])
        XCTAssertEqual(try store.password(for: id), "new cloud")
        XCTAssertNil(client.attributes(service: service, account: id.uuidString, synchronizable: false))
        try store.removePassword(for: id)
        XCTAssertNil(try store.password(for: id))
        client.failures = [.init(operation: .delete, status: errSecAuthFailed)]
        assertStatus(errSecAuthFailed) { try store.removePassword(for: id) }
    }

    func testFailedDeviceDeletionDuringSyncedRemovalKeepsTheSharedICloudCopy() throws {
        let client = InMemoryKeychainItemClient()
        let store = makeStore(client, enabled: true)
        let id = UUID()
        seed(client, id, "local", sync: false)
        seed(client, id, "cloud", sync: true)
        client.failures = [.init(operation: .delete, status: errSecAuthFailed, synchronizable: false)]
        assertStatus(errSecAuthFailed) { try store.removePassword(for: id) }
        XCTAssertEqual(try store.password(for: id), "cloud")
    }

    func testNativeDeviceOnlyRoundTripUsesUniqueServiceAndCleansUpItsOwnItems() throws {
        // Unsigned simulator hosts lack application-identifier. CI also runs this
        // test with ad hoc signing and rejects skipped native coverage.
        let probe = SystemKeychainItemClient().copyMatching([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: UUID().uuidString,
            kSecAttrSynchronizable as String: false,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ])
        if probe.status == errSecMissingEntitlement {
            throw XCTSkip("Native Keychain access requires simulator ad hoc signing: CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-")
        }
        XCTAssertEqual(probe.status, errSecItemNotFound)
        let store = KeychainCredentialStore(service: service, iCloudEnabled: { false })
        let first = UUID(), second = UUID()
        defer {
            // Removal leaves an empty marker; this deletes the item itself.
            XCTAssertNoThrow(try store.discardDeviceFallback(for: first))
            XCTAssertNoThrow(try store.discardDeviceFallback(for: second))
        }
        XCTAssertNil(try store.password(for: first))
        try store.setPassword("native first", for: first)
        try store.setPassword("native second", for: second)
        try store.setPassword("native updated", for: first)
        XCTAssertEqual(try store.password(for: first), "native updated")
        XCTAssertEqual(try store.password(for: second), "native second")
        try store.removePassword(for: first)
        // Reading the real, empty removal marker must not report corrupt data.
        XCTAssertNil(try store.password(for: first))
        XCTAssertEqual(try store.password(for: second), "native second")
        try store.setPassword("native replacement", for: first)
        XCTAssertEqual(try store.password(for: first), "native replacement")
    }

    func testAccessGroupIsolatesCollidingSharedDraftsItemsAndFailsClosedWhenMissing() throws {
        let client = InMemoryKeychainItemClient()
        let privateGroup = "TEAM.net.shadowpuppet.PortDeck"
        let sharedGroup = "TEAM.net.shadowpuppet.PortDeck.shared-drafts"
        let store = KeychainCredentialStore(
            service: service,
            keychain: client,
            accessGroup: privateGroup,
            iCloudEnabled: { false }
        )
        let id = UUID()
        let poisoned = Data("shared-draft-poison".utf8)
        client.seed(service: service, account: id.uuidString, data: poisoned, synchronizable: false, accessGroup: sharedGroup)
        client.seed(service: service, account: id.uuidString, data: poisoned, synchronizable: true, accessGroup: sharedGroup)

        XCTAssertNil(try store.password(for: id))
        try store.setPassword("private-secret", for: id)
        XCTAssertEqual(try store.password(for: id), "private-secret")
        XCTAssertEqual(client.attributes(service: service, account: id.uuidString, synchronizable: false, accessGroup: sharedGroup)?[kSecValueData as String] as? Data, poisoned)
        XCTAssertEqual(client.attributes(service: service, account: id.uuidString, synchronizable: true, accessGroup: sharedGroup)?[kSecValueData as String] as? Data, poisoned)

        try store.removePassword(for: id)
        try store.discardDeviceFallback(for: id)
        XCTAssertEqual(client.attributes(service: service, account: id.uuidString, synchronizable: false, accessGroup: sharedGroup)?[kSecValueData as String] as? Data, poisoned)
        XCTAssertTrue(client.calls.allSatisfy { $0.query[kSecAttrAccessGroup as String] as? String == privateGroup })

        for missing in [nil, ""] as [String?] {
            let unconfiguredClient = InMemoryKeychainItemClient()
            let unconfigured = KeychainCredentialStore(service: service, keychain: unconfiguredClient, accessGroup: missing, iCloudEnabled: { false })
            XCTAssertThrowsError(try unconfigured.password(for: id)) { error in
                guard case CredentialStoreError.missingAccessGroup = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertThrowsError(try unconfigured.setPassword("x", for: id)) { error in
                guard case CredentialStoreError.missingAccessGroup = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertThrowsError(try unconfigured.discardDeviceFallback(for: id)) { error in
                guard case CredentialStoreError.missingAccessGroup = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertTrue(unconfiguredClient.calls.isEmpty)
        }
    }

    func testNativeAccessGroupIsolationAndLegacyDefaultGroupCompatibility() throws {
        let (_, draftGroup) = try requireNativeKeychainAccessGroups(service: service, synchronizable: false)
        let client = SystemKeychainItemClient()

        let collidingID = UUID()
        let legacyID = UUID()
        let poisoned = Data("shared-draft-password".utf8)
        let draftQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: draftGroup,
            kSecAttrService as String: service,
            kSecAttrAccount as String: collidingID.uuidString,
            kSecAttrSynchronizable as String: false
        ]
        var draftInsert = draftQuery
        draftInsert[kSecValueData as String] = poisoned
        draftInsert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        XCTAssertEqual(client.add(draftInsert), errSecSuccess)

        // Simulate a pre-fix item added without kSecAttrAccessGroup (lands in default private group).
        let legacyQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: legacyID.uuidString,
            kSecAttrSynchronizable as String: false
        ]
        var legacyInsert = legacyQuery
        legacyInsert[kSecValueData as String] = Data("legacy-password".utf8)
        legacyInsert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        XCTAssertEqual(client.add(legacyInsert), errSecSuccess)

        let store = KeychainCredentialStore(service: service, iCloudEnabled: { false })
        defer {
            _ = client.delete(draftQuery)
            _ = client.delete(legacyQuery)
            _ = try? store.discardDeviceFallback(for: collidingID)
            _ = try? store.discardDeviceFallback(for: legacyID)
        }

        // Legacy default-group item remains readable and updatable without migration.
        XCTAssertEqual(try store.password(for: legacyID), "legacy-password")
        try store.setPassword("legacy-updated", for: legacyID)
        XCTAssertEqual(try store.password(for: legacyID), "legacy-updated")

        // Colliding shared-drafts item is neither read, overwritten, nor deleted.
        XCTAssertNil(try store.password(for: collidingID))
        try store.setPassword("private-password", for: collidingID)
        XCTAssertEqual(try store.password(for: collidingID), "private-password")
        try store.discardDeviceFallback(for: collidingID)

        var draftRead = draftQuery
        draftRead[kSecReturnData as String] = true
        draftRead[kSecMatchLimit as String] = kSecMatchLimitOne
        let result = client.copyMatching(draftRead)
        XCTAssertEqual(result.status, errSecSuccess)
        XCTAssertEqual(result.item as? Data, poisoned)
    }

    private func makeStore(_ client: InMemoryKeychainItemClient, enabled: Bool = false) -> KeychainCredentialStore {
        KeychainCredentialStore(service: service, keychain: client, iCloudEnabled: { enabled })
    }

    private func seed(_ client: InMemoryKeychainItemClient, _ id: UUID, _ password: String, sync: Bool) {
        client.seed(service: service, account: id.uuidString, data: Data(password.utf8), synchronizable: sync)
    }

    private func assertStatus(_ status: OSStatus, file: StaticString = #filePath, line: UInt = #line,
                              _ operation: () throws -> Void) {
        XCTAssertThrowsError(try operation(), file: file, line: line) { error in
            guard case CredentialStoreError.keychain(let actual) = error else {
                return XCTFail("Unexpected error: \(error)", file: file, line: line)
            }
            XCTAssertEqual(actual, status, file: file, line: line)
        }
    }
}

@MainActor
final class CredentialSyncWorkflowTests: XCTestCase {
    func testOptInAndOutPersistPreferenceAndRetainReadablePasswords() async throws {
        try await withFixture { fixture in
            _ = try await fixture.app.setICloudSyncEnabled(true, modelContext: fixture.context)
            fixture.assertPreference(true)
            fixture.assertPasswordCopies(local: false, cloud: true)
            XCTAssertEqual(fixture.fleet.profiles.map(\.localID), [fixture.id])

            _ = try await fixture.app.setICloudSyncEnabled(false, modelContext: fixture.context)
            fixture.assertPreference(false)
            fixture.assertPasswordCopies(local: true, cloud: true)
        }
    }

    func testFailedOptInWriteAndDeletePreservePreferenceAndReadablePasswords() async throws {
        for operation in [InMemoryKeychainItemClient.Operation.add, .delete] {
            try await withFixture { fixture in
                fixture.client.failures = [.init(operation: operation, status: errSecAuthFailed)]
                await assertAsyncThrows(try await fixture.app.setICloudSyncEnabled(true, modelContext: fixture.context))
                fixture.assertPreference(false)
                fixture.assertPasswordCopies(local: true, cloud: operation == .delete)
                XCTAssertTrue(fixture.fleet.profiles.isEmpty)
                _ = try await fixture.app.setICloudSyncEnabled(true, modelContext: fixture.context)
                fixture.assertPreference(true)
                fixture.assertPasswordCopies(local: false, cloud: true)
            }
        }
    }

    func testFleetReadFailurePreventsUploadAndSaveFailurePreservesReadablePassword() async throws {
        for failOnSave in [false, true] {
            try await withFixture { fixture in
                fixture.fleet.failOnSave = failOnSave
                fixture.fleet.shouldFail = true
                await assertAsyncThrows(try await fixture.app.setICloudSyncEnabled(true, modelContext: fixture.context))
                fixture.assertPreference(false)
                fixture.assertPasswordCopies(local: !failOnSave, cloud: failOnSave)
                fixture.fleet.shouldFail = false
                _ = try await fixture.app.setICloudSyncEnabled(true, modelContext: fixture.context)
                fixture.assertPreference(true)
                fixture.assertPasswordCopies(local: false, cloud: true)
            }
        }
    }

    func testRejoiningSyncDoesNotOverwriteANewerRemotePassword() async throws {
        try await withFixture { fixture in
            _ = try await fixture.app.setICloudSyncEnabled(true, modelContext: fixture.context)
            _ = try await fixture.app.setICloudSyncEnabled(false, modelContext: fixture.context)
            let remote = PortOSInstance(syncedProfile: try XCTUnwrap(fixture.fleet.profiles.first))
            remote.markSyncMetadataChanged(at: remote.syncUpdatedAt.addingTimeInterval(10))
            fixture.fleet.profiles = [SyncedInstanceProfile(instance: remote)]
            let otherDevice = KeychainCredentialStore(service: fixture.service, keychain: fixture.client,
                                                       iCloudEnabled: { true })
            try otherDevice.setPassword("updated", for: fixture.id)
            // The other device cannot see or delete this phone's local copy.
            try fixture.credentials.setPassword("obsolete", for: fixture.id)
            _ = try await fixture.app.setICloudSyncEnabled(true, modelContext: fixture.context)
            XCTAssertEqual(try fixture.credentials.password(for: fixture.id), "updated")
            XCTAssertEqual(try otherDevice.password(for: fixture.id), "updated")
        }
    }

    func testMovedRemoteProfileCannotUsePreviousDevicePasswordWhileWaitingForSync() async throws {
        try await withFixture { fixture in
            let local = try XCTUnwrap(fixture.context.fetch(FetchDescriptor<PortOSInstance>()).first)
            let remote = PortOSInstance(syncedProfile: SyncedInstanceProfile(instance: local))
            remote.baseURLString = "https://new.example:5555"
            remote.markSyncMetadataChanged(at: local.syncUpdatedAt.addingTimeInterval(5))
            fixture.fleet.profiles = [SyncedInstanceProfile(instance: remote)]

            _ = try await fixture.app.setICloudSyncEnabled(true, modelContext: fixture.context)
            XCTAssertEqual(local.baseURLString, remote.baseURLString)
            XCTAssertNil(try fixture.credentials.password(for: fixture.id))
        }
    }

    func testOptedOutProfileMovedToPasswordFreeHostNeverSendsTheRetainedICloudPassword() async throws {
        try await withFixture { fixture in
            _ = try await fixture.app.setICloudSyncEnabled(true, modelContext: fixture.context)
            _ = try await fixture.app.setICloudSyncEnabled(false, modelContext: fixture.context)
            let instance = try XCTUnwrap(fixture.context.fetch(FetchDescriptor<PortOSInstance>()).first)
            // The save that Edit Instance performs when the new endpoint needs no password.
            try await fixture.app.saveFleetProfile(instance, password: nil, modelContext: fixture.context) {
                instance.baseURLString = "http://open.example:5555"
                instance.authRequired = false
                instance.markSyncMetadataChanged()
            }

            let transport = ScriptedTransport { request in
                switch request.url?.path {
                case "/api/system/health":
                    .init(body: #"{"status":"ok","hostname":"open","name":"Open","authRequired":false}"#)
                case "/api/instances/assignable": .init(body: #"{"instances":[]}"#)
                default: .init(status: 400, body: #"{"error":"Authentication is not enabled","code":"AUTH_NOT_ENABLED"}"#)
                }
            }
            let check = try XCTUnwrap(InstanceRefresh(instance))
            _ = try? await check.run(api: PortOSAPIClient(transport: transport), credentials: fixture.credentials) { api, baseURL, password in
                try await FleetRefresh.accessCheck(api: api, baseURL: baseURL, password: password) { check.isCurrent }
            }

            let requests = await transport.requests
            XCTAssertEqual(requests.map { $0.url?.path }, ["/api/system/health", "/api/instances/assignable"])
            for request in requests {
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                XCTAssertNil(request.httpBody)
            }
            XCTAssertEqual(instance.connectionState, .online)
            XCTAssertNotNil(fixture.client.attributes(service: fixture.service, account: fixture.id.uuidString, synchronizable: true),
                            "Other devices keep their iCloud copy")
        }
    }

    func testAutomaticSyncErrorStaysVisibleUntilRetryOrOptOut() async throws {
        try await withFixture { fixture in
            _ = try await fixture.app.setICloudSyncEnabled(true, modelContext: fixture.context)
            fixture.fleet.shouldFail = true
            await fixture.app.syncFleetIfEnabled(modelContext: fixture.context)
            XCTAssertNotNil(fixture.app.fleetSyncError)
            fixture.fleet.shouldFail = false
            _ = try await fixture.app.synchronizeFleet(modelContext: fixture.context)
            XCTAssertNil(fixture.app.fleetSyncError)
            fixture.fleet.shouldFail = true
            await fixture.app.syncFleetIfEnabled(modelContext: fixture.context)
            _ = try await fixture.app.setICloudSyncEnabled(false, modelContext: fixture.context)
            XCTAssertNil(fixture.app.fleetSyncError)
        }
    }

    func testFailedOptOutPreservesEnabledPreferenceAndCloudPassword() async throws {
        try await withFixture { fixture in
            _ = try await fixture.app.setICloudSyncEnabled(true, modelContext: fixture.context)
            fixture.client.failures = [.init(operation: .add, status: errSecAuthFailed)]
            await assertAsyncThrows(try await fixture.app.setICloudSyncEnabled(false, modelContext: fixture.context))
            fixture.assertPreference(true)
            fixture.assertPasswordCopies(local: false, cloud: true)
            _ = try await fixture.app.setICloudSyncEnabled(false, modelContext: fixture.context)
            fixture.assertPreference(false)
            fixture.assertPasswordCopies(local: true, cloud: true)
        }
    }

    func testICloudOptInNeverSyncsTheDeviceOnlyOperatorSession() async throws {
        let suite = "CredentialSyncWorkflowTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = try CredentialWorkflowFixture(defaults: defaults)
        let key = "https://fixture.example:5555"
        await fixture.app.api.sessions.seed("device-session-token", for: key)

        _ = try await fixture.app.setICloudSyncEnabled(true, modelContext: fixture.context)

        fixture.assertPasswordCopies(local: false, cloud: true)
        let service = OperatorSessionKeychain.defaultService
        XCTAssertNotNil(fixture.sessionClient.attributes(service: service, account: key, synchronizable: false))
        XCTAssertNil(fixture.sessionClient.attributes(service: service, account: key, synchronizable: true))
        XCTAssertEqual(fixture.fleet.profiles.map(\.localID), [fixture.id])
        let payload = String(decoding: try JSONEncoder().encode(fixture.fleet.profiles), as: UTF8.self)
        XCTAssertFalse(payload.contains("device-session-token"))
    }

    func testAddingAnInstanceSavesItsPasswordInTheCurrentSyncScope() async throws {
        for sync in [false, true] {
            try await withFixture { fixture in
                if sync { _ = try await fixture.app.setICloudSyncEnabled(true, modelContext: fixture.context) }
                let added = PortOSInstance(baseURL: URL(string: "https://added.example:5555")!,
                                           health: PortOSHealth(status: "ok", hostname: "added", name: "Added", authRequired: true))
                try await fixture.app.saveFleetProfile(
                    added, password: "added password", modelContext: fixture.context, inserting: true
                )
                await fixture.app.syncFleetIfEnabled(modelContext: fixture.context)

                XCTAssertEqual(try fixture.credentials.password(for: added.localID), "added password")
                XCTAssertNotNil(fixture.client.attributes(service: fixture.service, account: added.localID.uuidString, synchronizable: sync))
                XCTAssertNil(fixture.client.attributes(service: fixture.service, account: added.localID.uuidString, synchronizable: !sync))
                XCTAssertFalse(fixture.context.hasChanges)
                XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<PortOSInstance>()), 2)
                XCTAssertEqual(fixture.fleet.profiles.contains { $0.localID == added.localID }, sync)
            }
        }
    }

    private func withFixture(_ run: (CredentialWorkflowFixture) async throws -> Void) async throws {
        let suite = "CredentialSyncWorkflowTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await run(CredentialWorkflowFixture(defaults: defaults))
    }
}

@MainActor
private final class CredentialWorkflowFixture {
    let id = UUID()
    let service = "CredentialSyncWorkflowTests.\(UUID().uuidString)"
    let client = InMemoryKeychainItemClient()
    let sessionClient = InMemoryKeychainItemClient()
    let fleet = CredentialWorkflowFleetStore()
    let defaults: UserDefaults
    let context: ModelContext
    let credentials: KeychainCredentialStore
    let app: AppState

    init(defaults: UserDefaults) throws {
        self.defaults = defaults
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: PortOSInstance.self, configurations: configuration)
        context = ModelContext(container)
        let preference = CredentialSyncPreference(defaults: defaults)
        credentials = KeychainCredentialStore(service: service, keychain: client, iCloudEnabled: { preference.enabled })
        app = AppState(
            api: PortOSAPIClient(sessions: OperatorSessionFixture.store(sessionClient)),
            credentials: credentials, fleetSyncStore: fleet, defaults: defaults
        )
        context.insert(PortOSInstance(localID: id, baseURL: URL(string: "https://fixture.example:5555")!, localLabel: "Fixture",
                                      health: PortOSHealth(status: "ok", version: "1", hostname: "fixture",
                                                           instanceID: "fixture", name: "Fixture", authRequired: true, scheme: "https")))
        try context.save()
        try credentials.setPassword("fixture password", for: id)
    }

    func assertPreference(_ enabled: Bool, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(app.iCloudSyncEnabled, enabled, file: file, line: line)
        XCTAssertEqual(defaults.bool(forKey: AppState.iCloudSyncKey), enabled, file: file, line: line)
    }

    func assertPasswordCopies(local: Bool, cloud: Bool, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(client.attributes(service: service, account: id.uuidString, synchronizable: false) != nil, local, file: file, line: line)
        XCTAssertEqual(client.attributes(service: service, account: id.uuidString, synchronizable: true) != nil, cloud, file: file, line: line)
        XCTAssertEqual(try credentials.password(for: id), "fixture password", file: file, line: line)
    }
}

private final class CredentialSyncPreference: @unchecked Sendable {
    let defaults: UserDefaults
    init(defaults: UserDefaults) { self.defaults = defaults }
    var enabled: Bool { defaults.bool(forKey: AppState.iCloudSyncKey) }
}

private final class CredentialWorkflowFleetStore: FleetSyncStore, @unchecked Sendable {
    var profiles: [SyncedInstanceProfile] = []
    var shouldFail = false
    var failOnSave = false
    struct Unavailable: Error {}
    func loadProfiles() throws -> [SyncedInstanceProfile] {
        if shouldFail && !failOnSave { throw Unavailable() }
        return profiles
    }
    func saveProfiles(_ profiles: [SyncedInstanceProfile]) throws {
        if shouldFail && failOnSave { throw Unavailable() }
        self.profiles = profiles
    }
}
