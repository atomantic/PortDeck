import Security
import SwiftData
import XCTest
@testable import PortDeck

@MainActor
final class ICloudFleetSyncStoreTests: XCTestCase {
    private let service = "ICloudFleetSyncStoreTests"

    func testSaveLoadPreservesExactConflictDatesWithinAMillisecond() throws {
        let keychain = InMemoryKeychainItemClient()
        let store = makeStore(keychain)
        let dates = [800_000_100.4001, 800_000_100.4002, 800_000_100.9001]
            .map(Date.init(timeIntervalSinceReferenceDate:))
        let profiles = dates.map { date in
            SyncedInstanceProfile(instance: makeInstance(updatedAt: date), deletedAt: date.addingTimeInterval(0.0001))
        } + [SyncedInstanceProfile(instance: makeInstance(updatedAt: dates[0]))]

        try store.saveProfiles(profiles)
        let loaded = try store.loadProfiles()

        XCTAssertEqual(loaded.count, profiles.count)
        for profile in profiles {
            let actual = try XCTUnwrap(loaded.first { $0.localID == profile.localID })
            XCTAssertEqual(actual.updatedAt, profile.updatedAt)
            XCTAssertEqual(actual.deletedAt, profile.deletedAt)
            let bytes = try XCTUnwrap(keychain.data(account: profile.localID.uuidString))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(json["updatedAtReferenceTime"] as? Double, profile.updatedAt.timeIntervalSinceReferenceDate)
            XCTAssertTrue(json["updatedAt"] is String)
            if profile.deletedAt == nil {
                XCTAssertNil(json["deletedAt"])
                XCTAssertNil(json["deletedAtReferenceTime"])
            }
        }
        XCTAssertNotEqual(loaded.first { $0.localID == profiles[0].localID }?.updatedAt,
                          loaded.first { $0.localID == profiles[1].localID }?.updatedAt)
    }

    func testPersistedNewerSameSecondEditWinsAcrossRepeatedSyncs() async throws {
        let context = try makeContext()
        let local = makeInstance(updatedAt: Date(timeIntervalSince1970: 100.4), label: "Earlier local")
        context.insert(local)
        try context.save()
        let remote = makeInstance(localID: local.localID, updatedAt: Date(timeIntervalSince1970: 100.9), label: "Later remote")
        let store = makeStore(InMemoryKeychainItemClient())
        try store.saveProfiles([SyncedInstanceProfile(instance: remote)])
        let coordinator = FleetSyncCoordinator(store: store, credentials: TrackingCredentials())

        let result = try await coordinator.synchronize(modelContext: context)
        XCTAssertEqual(result, .init(imported: 0, updated: 1, deleted: 0))
        XCTAssertEqual(local.localLabel, "Later remote")
        XCTAssertEqual(local.syncUpdatedAt, remote.syncUpdatedAt)
        let repeated = try await coordinator.synchronize(modelContext: context)
        XCTAssertEqual(repeated, .noChanges)
        XCTAssertEqual(try store.loadProfiles().first?.localLabel, "Later remote")
        XCTAssertEqual(try store.loadProfiles().first?.updatedAt, remote.syncUpdatedAt)
    }

    func testPersistedNewerSameSecondTombstoneDeletesCredentialAndStaysDeleted() async throws {
        let context = try makeContext()
        let local = makeInstance(updatedAt: Date(timeIntervalSince1970: 100.4))
        let localID = local.localID
        context.insert(local)
        try context.save()
        let deletedAt = Date(timeIntervalSince1970: 100.9)
        let store = makeStore(InMemoryKeychainItemClient())
        try store.saveProfiles([SyncedInstanceProfile(instance: local, deletedAt: deletedAt)])
        let credentials = TrackingCredentials()
        credentials.passwords[localID] = "secret"
        let coordinator = FleetSyncCoordinator(store: store, credentials: credentials)

        let result = try await coordinator.synchronize(modelContext: context)
        XCTAssertEqual(result, .init(imported: 0, updated: 0, deleted: 1))
        XCTAssertTrue(try context.fetch(FetchDescriptor<PortOSInstance>()).isEmpty)
        XCTAssertNil(credentials.passwords[localID])
        XCTAssertEqual(credentials.removedInstanceIDs, [localID])
        let repeated = try await coordinator.synchronize(modelContext: context)
        XCTAssertEqual(repeated, .noChanges)
        XCTAssertTrue(try context.fetch(FetchDescriptor<PortOSInstance>()).isEmpty)
        XCTAssertEqual(try store.loadProfiles().first?.deletedAt, deletedAt)
        XCTAssertEqual(credentials.removedInstanceIDs, [localID])
    }

    func testOldPerProfileAndLegacyArrayFixturesLoadAndMigrate() throws {
        let keychain = InMemoryKeychainItemClient()
        let firstID = "00000000-0000-0000-0000-000000000001"
        let secondID = "00000000-0000-0000-0000-000000000002"
        let oldProfile = legacyJSON(id: firstID)
        let oldTombstone = legacyJSON(id: secondID, deletedAt: "\"2001-01-01T00:00:20Z\"")
        keychain.seed(service: service, account: firstID, data: Data(oldProfile.utf8))
        keychain.seed(service: service, account: "fleet-index-v1", data: Data("[\(oldProfile),\(oldTombstone)]".utf8))
        let store = makeStore(keychain)

        let profiles = try store.loadProfiles()
        XCTAssertEqual(profiles.count, 2)
        let live = try XCTUnwrap(profiles.first { $0.localID.uuidString == firstID })
        let deleted = try XCTUnwrap(profiles.first { $0.localID.uuidString == secondID })
        XCTAssertEqual(live.updatedAt, Date(timeIntervalSinceReferenceDate: 10))
        XCTAssertNil(live.deletedAt)
        XCTAssertEqual(deleted.deletedAt, Date(timeIntervalSinceReferenceDate: 20))
        try store.saveProfiles(profiles)

        XCTAssertNil(keychain.data(account: "fleet-index-v1"))
        XCTAssertNotNil(keychain.data(account: firstID))
        XCTAssertNotNil(keychain.data(account: secondID))
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: try store.loadProfiles().map { ($0.localID, $0) }),
                       Dictionary(uniqueKeysWithValues: profiles.map { ($0.localID, $0) }))
        for profile in profiles {
            let data = try XCTUnwrap(keychain.data(account: profile.localID.uuidString))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["updatedAtReferenceTime"] as? Double, 10)
        }
    }

    func testSyncStripsRemovedInstanceDetailsFromExistingDeletionRecordOnce() async throws {
        let client = InMemoryKeychainItemClient()
        let id = UUID().uuidString
        client.seed(service: service, account: id,
                    data: Data(legacyJSON(id: id, deletedAt: "\"2001-01-01T00:00:20Z\"").utf8))
        let store = makeStore(client)
        let coordinator = FleetSyncCoordinator(store: store, credentials: TrackingCredentials())
        let context = try makeContext()

        _ = try await coordinator.synchronize(modelContext: context)
        let stored = String(decoding: try XCTUnwrap(client.data(account: id)), as: UTF8.self)
        for detail in ["example.ts.net", "Studio", "studio", "instance-1", "1.2.3"] {
            XCTAssertFalse(stored.contains(detail), "\(detail) must not outlive the removed instance")
        }
        XCTAssertEqual(try store.loadProfiles().first?.deletedAt, Date(timeIntervalSinceReferenceDate: 20))

        let baseline = client.calls.count
        _ = try await coordinator.synchronize(modelContext: context)
        XCTAssertTrue(client.calls.dropFirst(baseline).allSatisfy { $0.operation == .read })
    }

    func testOldDecoderCanReadNewLiveAndDeletedRecords() throws {
        let keychain = InMemoryKeychainItemClient()
        let store = makeStore(keychain)
        let instance = makeInstance(updatedAt: Date(timeIntervalSinceReferenceDate: 10.9))
        let tombstoneInstance = makeInstance(updatedAt: Date(timeIntervalSinceReferenceDate: 11.9))
        let profiles = [SyncedInstanceProfile(instance: instance),
                        SyncedInstanceProfile(instance: tombstoneInstance, deletedAt: Date(timeIntervalSinceReferenceDate: 20.9))]
        try store.saveProfiles(profiles)
        let oldDecoder = JSONDecoder()
        oldDecoder.dateDecodingStrategy = .iso8601

        for profile in profiles {
            let data = try XCTUnwrap(keychain.data(account: profile.localID.uuidString))
            let old = try oldDecoder.decode(LegacyProfile.self, from: data)
            XCTAssertEqual(old.localID, profile.localID)
            XCTAssertEqual(old.baseURLString, profile.baseURLString)
            XCTAssertEqual(old.localLabel, profile.localLabel)
            XCTAssertEqual(old.instanceID, profile.instanceID)
            XCTAssertEqual(old.remoteName, profile.remoteName)
            XCTAssertEqual(old.hostname, profile.hostname)
            XCTAssertEqual(old.version, profile.version)
            XCTAssertEqual(old.authRequired, profile.authRequired)
            XCTAssertEqual(old.addedAt, profile.addedAt)
            XCTAssertEqual(old.updatedAt.timeIntervalSinceReferenceDate, floor(profile.updatedAt.timeIntervalSinceReferenceDate))
            XCTAssertEqual(old.deletedAt?.timeIntervalSinceReferenceDate, profile.deletedAt.map { floor($0.timeIntervalSinceReferenceDate) })
        }
    }

    func testGenericPasswordEnumerationReadsValuesOnlyByAccount() throws {
        let client = InMemoryKeychainItemClient()
        let store = makeStore(client)
        let profiles = (0..<2).map { _ in SyncedInstanceProfile(instance: makeInstance(updatedAt: .now)) }
        try store.saveProfiles(profiles)
        let baseline = client.calls.count

        XCTAssertEqual(try store.loadProfiles().count, 2)
        let queries = client.calls.dropFirst(baseline).map(\.query)
        XCTAssertEqual(queries.count, 3)
        let listing = try XCTUnwrap(queries.first)
        XCTAssertEqual(listing[kSecMatchLimit as String] as? String, kSecMatchLimitAll as String)
        XCTAssertNil(listing[kSecReturnData as String])
        for lookup in queries.dropFirst() {
            XCTAssertEqual(lookup[kSecMatchLimit as String] as? String, kSecMatchLimitOne as String)
            XCTAssertEqual(lookup[kSecReturnData as String] as? Bool, true)
            XCTAssertNotNil(lookup[kSecAttrAccount as String])
        }
    }

    func testUnchangedSyncDoesNotWriteAndEditingOneProfileOnlyUpdatesItsItem() async throws {
        let context = try makeContext()
        let client = InMemoryKeychainItemClient()
        let coordinator = FleetSyncCoordinator(store: makeStore(client), credentials: TrackingCredentials())
        let first = makeInstance(updatedAt: Date(timeIntervalSinceReferenceDate: 100.123))
        let second = makeInstance(updatedAt: Date(timeIntervalSinceReferenceDate: 101.456))
        context.insert(first)
        context.insert(second)
        _ = try await coordinator.synchronize(modelContext: context)
        let baseline = client.calls.count
        first.apply(health: PortOSHealth(status: "ok", hostname: "fresh", name: "Live", authRequired: true))
        _ = try await coordinator.synchronize(modelContext: context)
        XCTAssertTrue(client.calls.dropFirst(baseline).allSatisfy { $0.operation == .read })

        second.localLabel = "Changed"
        second.markSyncMetadataChanged()
        _ = try await coordinator.synchronize(modelContext: context)
        let writes = client.calls.dropFirst(baseline).filter { $0.operation != .read }
        XCTAssertEqual(writes.map(\.operation), [.update])
        XCTAssertEqual(writes.first?.query[kSecAttrAccount as String] as? String, second.localID.uuidString)
    }

    func testEqualTimestampDeletionSurvivesStaleSaveAndRemovesLocalRow() async throws {
        let context = try makeContext()
        let store = makeStore(InMemoryKeychainItemClient())
        let date = Date(timeIntervalSinceReferenceDate: 123)
        let local = makeInstance(updatedAt: date)
        context.insert(local)
        try context.save()
        let stale = SyncedInstanceProfile(instance: local)
        try store.saveProfiles([SyncedInstanceProfile(instance: local, deletedAt: date)])
        try store.saveProfiles([stale])
        let coordinator = FleetSyncCoordinator(store: store, credentials: TrackingCredentials())
        let result = try await coordinator.synchronize(modelContext: context)
        XCTAssertEqual(result.deleted, 1)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<PortOSInstance>()), 0)
        XCTAssertEqual(try store.loadProfiles().first?.deletedAt, date)
    }

    func testDeletionOnSlowerDeviceWinsAgainstFutureRemoteEdit() async throws {
        let store = makeStore(InMemoryKeychainItemClient())
        let local = makeInstance(updatedAt: .now)
        let future = local.syncUpdatedAt.addingTimeInterval(86_400)
        let remote = makeInstance(localID: local.localID, updatedAt: future, label: "Faster device")
        try store.saveProfiles([SyncedInstanceProfile(instance: remote)])

        try await FleetSyncCoordinator(store: store, credentials: TrackingCredentials()).recordDeletion(local)
        let deletedAt = try XCTUnwrap(store.loadProfiles().first?.deletedAt)
        XCTAssertGreaterThanOrEqual(deletedAt, future)

        let otherContext = try makeContext()
        otherContext.insert(remote)
        try otherContext.save()
        let other = FleetSyncCoordinator(store: store, credentials: TrackingCredentials())
        let result = try await other.synchronize(modelContext: otherContext)
        XCTAssertEqual(result.deleted, 1)
        let repeated = try await other.synchronize(modelContext: otherContext)
        XCTAssertEqual(repeated, .noChanges)
        XCTAssertEqual(try otherContext.fetchCount(FetchDescriptor<PortOSInstance>()), 0)
        XCTAssertEqual(try store.loadProfiles().first?.deletedAt, deletedAt)
    }

    func testLegacyTombstoneWinsEqualTimeTieRegardlessOfKeychainOrder() throws {
        let id = UUID().uuidString
        let live = legacyJSON(id: id)
        let tombstone = legacyJSON(id: id, deletedAt: "\"2001-01-01T00:00:10Z\"")
        let items = [(id, live), ("fleet-index-v1", "[\(tombstone)]")]
        for order in [items, Array(items.reversed())] {
            let client = InMemoryKeychainItemClient()
            for (account, json) in order {
                client.seed(service: service, account: account, data: Data(json.utf8))
            }
            let store = makeStore(client)
            let profiles = try store.loadProfiles()
            XCTAssertEqual(profiles.count, 1)
            XCTAssertEqual(profiles.first?.deletedAt, Date(timeIntervalSinceReferenceDate: 10))
            try store.saveProfiles(profiles)
            XCTAssertNil(client.data(account: "fleet-index-v1"))
            XCTAssertEqual(try store.loadProfiles(), profiles)
        }
    }

    func testPartialSaveDoesNotDiscardUnmigratedLegacyItems() throws {
        let client = InMemoryKeychainItemClient()
        let json = legacyJSON(id: UUID().uuidString)
        client.seed(service: service, account: "fleet-index-v1", data: Data("[\(json)]".utf8))
        let store = makeStore(client)
        try store.saveProfiles([SyncedInstanceProfile(instance: makeInstance(updatedAt: .now))])
        XCTAssertEqual(try store.loadProfiles().count, 2)
        XCTAssertNotNil(client.data(account: "fleet-index-v1"))
    }

    func testAccessGroupIsolatesCollidingSharedDraftsItemsAndFailsClosedWhenMissing() throws {
        let client = InMemoryKeychainItemClient()
        let privateGroup = "TEAM.net.shadowpuppet.PortDeck"
        let sharedGroup = "TEAM.net.shadowpuppet.PortDeck.shared-drafts"
        let store = ICloudFleetSyncStore(service: service, keychain: client, accessGroup: privateGroup)
        let profile = SyncedInstanceProfile(instance: makeInstance(updatedAt: Date(timeIntervalSinceReferenceDate: 100)))
        let poisonedProfileData = Data(legacyJSON(id: profile.localID.uuidString).utf8)
        let poisonedLegacyIndexData = Data("[\(legacyJSON(id: UUID().uuidString))]".utf8)
        client.seed(service: service, account: profile.localID.uuidString, data: poisonedProfileData, synchronizable: true, accessGroup: sharedGroup)
        client.seed(service: service, account: "fleet-index-v1", data: poisonedLegacyIndexData, synchronizable: true, accessGroup: sharedGroup)

        XCTAssertTrue(try store.loadProfiles().isEmpty)
        try store.saveProfiles([profile])
        XCTAssertEqual(try store.loadProfiles(), [profile])
        XCTAssertEqual(client.attributes(service: service, account: profile.localID.uuidString, synchronizable: true, accessGroup: sharedGroup)?[kSecValueData as String] as? Data, poisonedProfileData)
        XCTAssertEqual(client.attributes(service: service, account: "fleet-index-v1", synchronizable: true, accessGroup: sharedGroup)?[kSecValueData as String] as? Data, poisonedLegacyIndexData)
        XCTAssertTrue(client.calls.allSatisfy { $0.query[kSecAttrAccessGroup as String] as? String == privateGroup })

        for missing in [nil, ""] as [String?] {
            let unconfiguredClient = InMemoryKeychainItemClient()
            let unconfigured = ICloudFleetSyncStore(service: service, keychain: unconfiguredClient, accessGroup: missing)
            XCTAssertThrowsError(try unconfigured.loadProfiles()) { error in
                guard case CredentialStoreError.missingAccessGroup = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertThrowsError(try unconfigured.saveProfiles([profile])) { error in
                guard case CredentialStoreError.missingAccessGroup = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertTrue(unconfiguredClient.calls.isEmpty)
        }
    }

    func testNativeFleetSyncAccessGroupIsolationAndLegacyDefaultGroupCompatibility() throws {
        let privateGroup = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "PrivateKeychainAccessGroup") as? String)
        let draftGroup = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "DraftAccessGroup") as? String)
        let uniqueService = "ICloudFleetSyncStoreTests.\(UUID().uuidString)"
        let client = SystemKeychainItemClient()
        let probe = client.copyMatching([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: privateGroup,
            kSecAttrService as String: uniqueService,
            kSecAttrSynchronizable as String: true,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ])
        if probe.status == errSecMissingEntitlement {
            throw XCTSkip("Native Keychain access requires simulator ad hoc signing: CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-")
        }
        XCTAssertEqual(probe.status, errSecItemNotFound)

        let collidingProfile = SyncedInstanceProfile(instance: makeInstance(updatedAt: Date(timeIntervalSinceReferenceDate: 200), label: "Private"))
        let legacyProfile = SyncedInstanceProfile(instance: makeInstance(updatedAt: Date(timeIntervalSinceReferenceDate: 100), label: "Legacy"))
        let poisonedProfileData = Data(legacyJSON(id: collidingProfile.localID.uuidString).utf8)
        let poisonedLegacyIndexData = Data("[\(legacyJSON(id: UUID().uuidString))]".utf8)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        let draftProfileQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: draftGroup,
            kSecAttrService as String: uniqueService,
            kSecAttrAccount as String: collidingProfile.localID.uuidString,
            kSecAttrSynchronizable as String: true
        ]
        var draftProfileInsert = draftProfileQuery
        draftProfileInsert[kSecValueData as String] = poisonedProfileData
        draftProfileInsert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        XCTAssertEqual(client.add(draftProfileInsert), errSecSuccess)

        let draftIndexQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: draftGroup,
            kSecAttrService as String: uniqueService,
            kSecAttrAccount as String: "fleet-index-v1",
            kSecAttrSynchronizable as String: true
        ]
        var draftIndexInsert = draftIndexQuery
        draftIndexInsert[kSecValueData as String] = poisonedLegacyIndexData
        draftIndexInsert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        XCTAssertEqual(client.add(draftIndexInsert), errSecSuccess)

        XCTAssertEqual(client.add([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: uniqueService,
            kSecAttrAccount as String: legacyProfile.localID.uuidString,
            kSecAttrSynchronizable as String: true,
            kSecValueData as String: try encoder.encode(legacyProfile),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]), errSecSuccess)

        let privateScope: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: privateGroup,
            kSecAttrService as String: uniqueService,
            kSecAttrSynchronizable as String: true
        ]
        defer {
            _ = client.delete(draftProfileQuery)
            _ = client.delete(draftIndexQuery)
            _ = client.delete(privateScope)
        }

        let store = ICloudFleetSyncStore(service: uniqueService)
        let loadedBefore = try store.loadProfiles()
        XCTAssertEqual(loadedBefore.map(\.localID), [legacyProfile.localID])

        let updatedLegacy = SyncedInstanceProfile(instance: makeInstance(
            localID: legacyProfile.localID,
            updatedAt: Date(timeIntervalSinceReferenceDate: 300),
            label: "Legacy Updated"
        ))
        try store.saveProfiles([updatedLegacy, collidingProfile])
        let loadedAfter = Dictionary(uniqueKeysWithValues: try store.loadProfiles().map { ($0.localID, $0) })
        XCTAssertEqual(loadedAfter.count, 2)
        XCTAssertEqual(loadedAfter[legacyProfile.localID]?.localLabel, "Legacy Updated")
        XCTAssertEqual(loadedAfter[collidingProfile.localID]?.localLabel, "Private")

        for (query, expected) in [(draftProfileQuery, poisonedProfileData), (draftIndexQuery, poisonedLegacyIndexData)] {
            var read = query
            read[kSecReturnData as String] = true
            read[kSecMatchLimit as String] = kSecMatchLimitOne
            let result = client.copyMatching(read)
            XCTAssertEqual(result.status, errSecSuccess)
            XCTAssertEqual(result.item as? Data, expected)
        }
    }

    private func makeStore(_ keychain: InMemoryKeychainItemClient) -> ICloudFleetSyncStore {
        ICloudFleetSyncStore(service: service, keychain: keychain)
    }

    private func makeContext() throws -> ModelContext {
        let container = try ModelContainer(for: PortOSInstance.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        return ModelContext(container)
    }

    private func makeInstance(localID: UUID = UUID(), updatedAt: Date, label: String = "Studio") -> PortOSInstance {
        let instance = PortOSInstance(localID: localID, baseURL: URL(string: "https://studio.example.ts.net:5555")!,
                                     localLabel: label,
                                     health: PortOSHealth(status: "ok", version: "1.2.3", hostname: "studio",
                                                          instanceID: "instance-1", name: "Studio", authRequired: true, scheme: "https"),
                                     addedAt: Date(timeIntervalSinceReferenceDate: 0))
        instance.syncUpdatedAt = updatedAt
        return instance
    }

    private func legacyJSON(id: String, deletedAt: String = "null") -> String {
        """
        {"localID":"\(id)","baseURLString":"https://studio.example.ts.net:5555","localLabel":"Studio",
         "instanceID":"instance-1","remoteName":"Studio","hostname":"studio","version":"1.2.3",
         "authRequired":true,"addedAt":"2001-01-01T00:00:00Z","updatedAt":"2001-01-01T00:00:10Z","deletedAt":\(deletedAt)}
        """
    }
}

/// Frozen pre-precision schema: extra keys in new records must remain ignorable.
private struct LegacyProfile: Decodable {
    let localID: UUID
    let baseURLString: String
    let localLabel: String
    let instanceID: String?
    let remoteName: String
    let hostname: String
    let version: String?
    let authRequired: Bool
    let addedAt: Date
    let updatedAt: Date
    let deletedAt: Date?
}

private final class TrackingCredentials: CredentialStore, @unchecked Sendable {
    var passwords: [UUID: String] = [:]
    var removedInstanceIDs: [UUID] = []
    func password(for instanceID: UUID) throws -> String? { passwords[instanceID] }
    func setPassword(_ password: String, for instanceID: UUID) throws { passwords[instanceID] = password }
    func removePassword(for instanceID: UUID) throws {
        passwords.removeValue(forKey: instanceID)
        removedInstanceIDs.append(instanceID)
    }
    func migratePasswords(for instanceIDs: [UUID], toICloud: Bool) throws {}
}
