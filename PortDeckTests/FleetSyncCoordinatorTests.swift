import SwiftData
import XCTest
@testable import PortDeck

@MainActor
final class FleetSyncCoordinatorTests: XCTestCase {
    func testImportsRemoteFleetProfile() async throws {
        let context = try makeContext()
        let remote = makeInstance(label: "Studio", updatedAt: Date(timeIntervalSince1970: 200))
        let store = FakeFleetSyncStore(profiles: [SyncedInstanceProfile(instance: remote)])
        let credentials = FakeCredentialStore()

        let result = try await FleetSyncCoordinator(store: store, credentials: credentials)
            .synchronize(modelContext: context)

        let instances = try context.fetch(FetchDescriptor<PortOSInstance>())
        XCTAssertEqual(instances.count, 1)
        XCTAssertEqual(instances.first?.localLabel, "Studio")
        XCTAssertEqual(result, FleetSyncSummary(imported: 1, updated: 0, deleted: 0))
    }

    func testNewerRemoteProfileUpdatesLocalProfile() async throws {
        let context = try makeContext()
        let localID = UUID()
        let local = makeInstance(
            localID: localID,
            label: "Old label",
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        context.insert(local)
        try context.save()

        let remote = makeInstance(
            localID: localID,
            label: "New label",
            updatedAt: Date(timeIntervalSince1970: 200)
        )
        let store = FakeFleetSyncStore(profiles: [SyncedInstanceProfile(instance: remote)])

        let result = try await FleetSyncCoordinator(store: store, credentials: FakeCredentialStore())
            .synchronize(modelContext: context)

        XCTAssertEqual(local.localLabel, "New label")
        XCTAssertEqual(result, FleetSyncSummary(imported: 0, updated: 1, deleted: 0))
    }

    func testNewerRemoteTombstoneDeletesLocalProfileAndCredential() async throws {
        let context = try makeContext()
        let local = makeInstance(label: "Studio", updatedAt: Date(timeIntervalSince1970: 100))
        context.insert(local)
        try context.save()

        let deletedAt = Date(timeIntervalSince1970: 200)
        let tombstone = SyncedInstanceProfile(instance: local, deletedAt: deletedAt)
        let credentials = FakeCredentialStore()
        let store = FakeFleetSyncStore(profiles: [tombstone])

        let result = try await FleetSyncCoordinator(store: store, credentials: credentials)
            .synchronize(modelContext: context)

        XCTAssertTrue(try context.fetch(FetchDescriptor<PortOSInstance>()).isEmpty)
        XCTAssertEqual(credentials.removedInstanceIDs, [local.localID])
        XCTAssertEqual(result, FleetSyncSummary(imported: 0, updated: 0, deleted: 1))
    }

    func testRemoteTombstoneAndEndpointChangeDropPersistedSessions() async throws {
        let context = try makeContext()
        let keychain = InMemoryKeychainItemClient()
        let sessions = OperatorSessionFixture.store(keychain)
        let deleted = makeInstance(label: "Deleted", updatedAt: Date(timeIntervalSince1970: 100))
        let moved = makeInstance(label: "Moved", updatedAt: Date(timeIntervalSince1970: 100))
        deleted.baseURLString = "https://deleted.example.ts.net:5555"
        moved.baseURLString = "https://old-endpoint.example.ts.net:5555"
        context.insert(deleted)
        context.insert(moved)
        try context.save()
        await sessions.seed("deleted-session", for: deleted.baseURLString)
        await sessions.seed("moved-session", for: moved.baseURLString)
        let oldEndpoint = moved.baseURLString

        let remoteMove = makeInstance(localID: moved.localID, label: "Moved", updatedAt: Date(timeIntervalSince1970: 200))
        let store = FakeFleetSyncStore(profiles: [
            SyncedInstanceProfile(instance: deleted, deletedAt: Date(timeIntervalSince1970: 200)),
            SyncedInstanceProfile(instance: remoteMove)
        ])
        let deletedEndpoint = deleted.baseURLString

        let api = PortOSAPIClient(transport: ScriptedTransport { _ in .init() }, sessions: sessions)
        _ = try await FleetSyncCoordinator(store: store, credentials: FakeCredentialStore(), api: api)
            .synchronize(modelContext: context)

        XCTAssertEqual(moved.baseURLString, remoteMove.baseURLString)
        XCTAssertNil(keychain.data(account: deletedEndpoint))
        XCTAssertNil(keychain.data(account: oldEndpoint))
        let deletedToken = await sessions.token(for: deletedEndpoint)
        let movedToken = await sessions.token(for: oldEndpoint)
        XCTAssertNil(deletedToken)
        XCTAssertNil(movedToken)
        XCTAssertEqual(moved.connectionState, .unknown)
        XCTAssertNil(moved.lastReachableAt)
        let payload = String(decoding: try JSONEncoder().encode(store.profiles), as: UTF8.self)
        XCTAssertFalse(payload.contains("deleted-session") || payload.contains("moved-session"))
    }

    func testNewerLocalProfileWinsAndIsUploaded() async throws {
        let context = try makeContext()
        let localID = UUID()
        let local = makeInstance(
            localID: localID,
            label: "Phone edit",
            updatedAt: Date(timeIntervalSince1970: 300)
        )
        context.insert(local)
        try context.save()

        let remote = makeInstance(
            localID: localID,
            label: "Older cloud edit",
            updatedAt: Date(timeIntervalSince1970: 200)
        )
        let store = FakeFleetSyncStore(profiles: [SyncedInstanceProfile(instance: remote)])

        let result = try await FleetSyncCoordinator(store: store, credentials: FakeCredentialStore())
            .synchronize(modelContext: context)

        XCTAssertEqual(result, .noChanges)
        XCTAssertEqual(store.profiles.first?.localLabel, "Phone edit")
        XCTAssertEqual(local.localLabel, "Phone edit")
    }

    func testICloudOptInMigratesPasswordsAndUploadsFleet() async throws {
        let context = try makeContext()
        let instance = makeInstance(label: "Studio", updatedAt: Date(timeIntervalSince1970: 200))
        context.insert(instance)
        try context.save()
        let credentials = FakeCredentialStore()
        let store = FakeFleetSyncStore(profiles: [])
        let suiteName = "FleetSyncCoordinatorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let appState = AppState(
            credentials: credentials,
            fleetSyncStore: store,
            defaults: defaults
        )

        _ = try await appState.setICloudSyncEnabled(true, modelContext: context)

        XCTAssertTrue(appState.iCloudSyncEnabled)
        XCTAssertEqual(credentials.migrations, [.init(instanceIDs: [instance.localID], toICloud: true)])
        XCTAssertEqual(store.profiles.map(\.localID), [instance.localID])
    }

    func testTwoDevicesThatAddedTheSameServerEachListItOnce() async throws {
        let cloud = InMemoryKeychainItemClient()
        let phone = try Device(cloud)
        let pad = try Device(cloud)
        let phoneRow = try phone.add(password: "phone-password")
        let padRow = try pad.add(password: "pad-password")
        let (phoneID, padID) = (phoneRow.localID, padRow.localID)

        _ = try await phone.app.setICloudSyncEnabled(true, modelContext: phone.context)
        _ = try await pad.app.setICloudSyncEnabled(true, modelContext: pad.context)
        _ = try await phone.app.synchronizeFleet(modelContext: phone.context)

        XCTAssertEqual(try phone.rows().map(\.localID), [phoneID])
        XCTAssertEqual(try pad.rows().map(\.localID), [phoneID])
        XCTAssertEqual(try pad.app.credentials.password(for: phoneID), "phone-password")
        XCTAssertNil(try pad.app.credentials.password(for: padID))
        XCTAssertEqual(try pad.store.loadProfiles().map(\.localID), [phoneID])
    }

    func testNewDeviceAdoptsTheICloudProfileForADifferentAddress() async throws {
        let cloud = InMemoryKeychainItemClient()
        let old = try Device(cloud)
        let new = try Device(cloud)
        let oldRow = try old.add(password: "cloud-password", label: "Cloud label")
        _ = try await old.app.setICloudSyncEnabled(true, modelContext: old.context)

        let address = "https://100.64.0.1:5555"
        let added = try new.add(password: "typed-password", address: address)
        let addedID = added.localID
        new.app.select(added)
        try await new.app.postPracticeReminder.set(
            destination: .init(profileID: addedID, profileName: added.displayName), time: .now
        )
        await new.sessions.seed("old-address-session", for: address)

        _ = try await new.app.setICloudSyncEnabled(true, modelContext: new.context)

        let row = try XCTUnwrap(new.rows().first)
        XCTAssertEqual(try new.rows().count, 1)
        XCTAssertEqual(row.localID, oldRow.localID)
        XCTAssertEqual(row.baseURLString, oldRow.baseURLString)
        XCTAssertEqual(row.localLabel, "Cloud label")
        XCTAssertEqual(try new.app.credentials.password(for: row.localID), "cloud-password")
        XCTAssertNil(try new.app.credentials.password(for: addedID))
        XCTAssertEqual(new.app.selectedInstanceID, row.localID)
        let expected = PostPracticeReminderDestination(profileID: row.localID, profileName: "Cloud label")
        XCTAssertEqual(new.app.postPracticeReminder.configuration?.destination, expected)
        XCTAssertEqual(new.reminders.scheduled.last, expected)
        let token = await new.sessions.token(for: address)
        XCTAssertNil(token)
    }

    func testLocalPasswordCoversAnICloudProfileThatHasNone() async throws {
        let cloud = InMemoryKeychainItemClient()
        let old = try Device(cloud)
        let new = try Device(cloud)
        let oldRow = try old.add(password: nil)
        _ = try await old.app.setICloudSyncEnabled(true, modelContext: old.context)
        let address = oldRow.baseURLString
        _ = try new.add(password: "typed-password")
        await new.sessions.seed("shared-address-session", for: address)

        _ = try await new.app.setICloudSyncEnabled(true, modelContext: new.context)

        XCTAssertEqual(try new.rows().map(\.localID), [oldRow.localID])
        XCTAssertEqual(try new.app.credentials.password(for: oldRow.localID), "typed-password")
        let token = await new.sessions.token(for: address)
        XCTAssertEqual(token, "shared-address-session")
    }

    func testProfileWithAnUnsentPracticeResultIsKept() async throws {
        let cloud = InMemoryKeychainItemClient()
        let old = try Device(cloud)
        let new = try Device(cloud)
        let oldRow = try old.add(password: nil)
        _ = try await old.app.setICloudSyncEnabled(true, modelContext: old.context)
        let added = try new.add(password: "typed-password")
        var session = PostPracticeSession(
            route: added.route, profileName: added.displayName,
            drill: .init(type: "multiplication", config: nil, questions: [.init(prompt: "2 x 3", expected: 6)])
        )
        session.record(answer: 6)
        let result = try XCTUnwrap(PendingPostPractice(session: session))
        XCTAssertTrue(new.app.postPracticeRuns.stage(result, for: added.route))

        _ = try await new.app.setICloudSyncEnabled(true, modelContext: new.context)

        XCTAssertEqual(try new.rows().map(\.localID), [added.localID])
        XCTAssertEqual(new.app.postPracticeRuns.pending[added.localID]?.id, result.id)
        XCTAssertEqual(try new.app.credentials.password(for: added.localID), "typed-password")
        XCTAssertEqual(try new.store.loadProfiles().map(\.localID), [oldRow.localID])

        new.app.postPracticeRuns.discard(result)
        _ = try await new.app.synchronizeFleet(modelContext: new.context)

        XCTAssertEqual(try new.rows().map(\.localID), [oldRow.localID])
    }

    func testResultRecordedDuringTheScanStopsTheReplacement() async throws {
        let context = try makeContext()
        let local = makeInstance(label: "Phone", updatedAt: Date(timeIntervalSince1970: 100))
        context.insert(local)
        try context.save()
        let remote = makeInstance(label: "Cloud", updatedAt: Date(timeIntervalSince1970: 100))
        let store = FakeFleetSyncStore(profiles: [SyncedInstanceProfile(instance: remote)])
        let credentials = FakeCredentialStore()
        var reads = 0

        await assertAsyncThrows(
            try await FleetSyncCoordinator(store: store, credentials: credentials).synchronize(
                modelContext: context,
                unsentResultIDs: {
                    reads += 1
                    return reads == 1 ? [] : [local.localID]
                }
            )
        ) { XCTAssertTrue($0 is FleetSyncError) }

        XCTAssertEqual(try context.fetch(FetchDescriptor<PortOSInstance>()).map(\.localID), [local.localID])
        XCTAssertTrue(credentials.removedInstanceIDs.isEmpty)
    }

    func testFailedPasswordCopyKeepsTheLocalProfileToRetry() async throws {
        let context = try makeContext()
        let local = makeInstance(label: "Phone", updatedAt: Date(timeIntervalSince1970: 100))
        context.insert(local)
        try context.save()
        let remote = makeInstance(label: "Cloud", updatedAt: Date(timeIntervalSince1970: 100))
        let store = FakeFleetSyncStore(profiles: [SyncedInstanceProfile(instance: remote)])
        let credentials = FakeCredentialStore()
        credentials.adoptError = CredentialStoreError.invalidData

        await assertAsyncThrows(
            try await FleetSyncCoordinator(store: store, credentials: credentials)
                .synchronize(modelContext: context)
        ) { XCTAssertTrue($0 is CredentialStoreError) }

        XCTAssertEqual(try context.fetch(FetchDescriptor<PortOSInstance>()).map(\.localID), [local.localID])
        XCTAssertTrue(credentials.removedInstanceIDs.isEmpty)
    }

    func testReminderMovedDuringAFailedUpdateIsStillRescheduled() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "FleetSyncCoordinatorTests.\(UUID().uuidString)"))
        let scheduler = ReminderSpy()
        let settings = PostPracticeReminderSettings(defaults: defaults, scheduler: scheduler)
        let old = PostPracticeReminderDestination(profileID: UUID(), profileName: "Old")
        let new = PostPracticeReminderDestination(profileID: UUID(), profileName: "New")
        try await settings.set(destination: old, time: .now)
        scheduler.failNext = { await settings.move([old.profileID: new]) }

        await assertAsyncThrows(
            try await settings.set(destination: .init(profileID: UUID(), profileName: "Other"), time: .now)
        ) { XCTAssertTrue($0 is PostPracticeReminderError) }

        XCTAssertEqual(settings.configuration?.destination, new)
        XCTAssertEqual(scheduler.scheduled.last, new)
    }

    func testDifferentServersAndTailcatProfilesAreNeverMerged() async throws {
        let context = try makeContext()
        let date = Date(timeIntervalSince1970: 100)
        let other = makeInstance(label: "Other", updatedAt: date)
        other.baseURLString = "https://other.example.ts.net:5555"
        other.instanceID = nil
        let paired = makeInstance(label: "Paired", updatedAt: date)
        paired.baseURLString = TailcatEndpoint.make(profileID: paired.localID).absoluteString
        context.insert(other)
        context.insert(paired)
        try context.save()

        let remote = makeInstance(label: "Cloud", updatedAt: date)
        remote.instanceID = nil
        let remoteSameAsPaired = makeInstance(label: "Cloud paired", updatedAt: date)
        remoteSameAsPaired.baseURLString = "https://third.example.ts.net:5555"
        let remotePairing = makeInstance(label: "Cloud Tailcat", updatedAt: date)
        remotePairing.baseURLString = TailcatEndpoint.make(profileID: remotePairing.localID).absoluteString
        remotePairing.instanceID = nil
        let deleted = makeInstance(label: "Deleted", updatedAt: date)
        deleted.baseURLString = other.baseURLString
        let store = FakeFleetSyncStore(profiles: [
            SyncedInstanceProfile(instance: remote),
            SyncedInstanceProfile(instance: remoteSameAsPaired),
            SyncedInstanceProfile(instance: remotePairing),
            SyncedInstanceProfile(instance: deleted, deletedAt: date)
        ])
        let credentials = FakeCredentialStore()

        _ = try await FleetSyncCoordinator(store: store, credentials: credentials)
            .synchronize(modelContext: context)

        XCTAssertEqual(
            Set(try context.fetch(FetchDescriptor<PortOSInstance>()).map(\.localID)),
            [other.localID, paired.localID, remote.localID, remoteSameAsPaired.localID]
        )
        XCTAssertTrue(store.profiles.contains { $0.localID == other.localID })
        XCTAssertTrue(credentials.removedInstanceIDs.isEmpty)
    }

    private func makeContext() throws -> ModelContext {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: PortOSInstance.self, configurations: configuration)
        return ModelContext(container)
    }

    private func makeInstance(
        localID: UUID = UUID(),
        label: String,
        updatedAt: Date
    ) -> PortOSInstance {
        let instance = PortOSInstance(
            localID: localID,
            baseURL: URL(string: "https://studio.example.ts.net:5555")!,
            localLabel: label,
            health: PortOSHealth(
                status: "ok",
                version: "1.2.3",
                hostname: "studio",
                instanceID: "instance-1",
                name: "Studio",
                authRequired: true,
                scheme: "https"
            ),
            addedAt: Date(timeIntervalSince1970: 50)
        )
        instance.syncUpdatedAt = updatedAt
        return instance
    }

}

/// One device: its own database and preferences, sharing an iCloud Keychain.
@MainActor
private final class Device {
    let context: ModelContext
    let store: ICloudFleetSyncStore
    let sessions = OperatorSessionFixture.store(InMemoryKeychainItemClient())
    let reminders = ReminderSpy()
    let app: AppState

    init(_ cloud: InMemoryKeychainItemClient) throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        context = ModelContext(try ModelContainer(for: PortOSInstance.self, configurations: configuration))
        let suiteName = "FleetSyncCoordinatorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        store = ICloudFleetSyncStore(keychain: cloud, accessGroup: "test")
        let credentials = KeychainCredentialStore(keychain: cloud, accessGroup: "test") {
            UserDefaults(suiteName: suiteName)!.bool(forKey: AppState.iCloudSyncKey)
        }
        app = AppState(
            api: PortOSAPIClient(transport: ScriptedTransport { _ in .init() }, sessions: sessions),
            credentials: credentials, fleetSyncStore: store, defaults: defaults,
            postPracticeReminders: reminders
        )
    }

    func add(
        password: String?, address: String = "https://studio.example.ts.net:5555", label: String = ""
    ) throws -> PortOSInstance {
        let instance = PortOSInstance(
            baseURL: URL(string: address)!, localLabel: label,
            health: PortOSHealth(status: "ok", hostname: "studio", instanceID: "instance-1",
                                 name: "Studio", authRequired: password != nil)
        )
        context.insert(instance)
        try context.save()
        if let password { try app.credentials.setPassword(password, for: instance.localID) }
        return instance
    }

    func rows() throws -> [PortOSInstance] {
        try context.fetch(FetchDescriptor<PortOSInstance>())
    }
}

@MainActor
private final class ReminderSpy: PostPracticeReminderScheduling {
    private(set) var scheduled: [PostPracticeReminderDestination] = []

    /// Runs during the next call, which then fails.
    var failNext: (() async -> Void)?

    func schedule(destination: PostPracticeReminderDestination, minutes: Int) async throws {
        if let work = failNext {
            failNext = nil
            await work()
            throw PostPracticeReminderError.notificationsDisabled
        }
        scheduled.append(destination)
    }

    func remove() {}
}

private final class FakeFleetSyncStore: FleetSyncStore, @unchecked Sendable {
    var profiles: [SyncedInstanceProfile]

    init(profiles: [SyncedInstanceProfile]) {
        self.profiles = profiles
    }

    func loadProfiles() throws -> [SyncedInstanceProfile] { profiles }
    func saveProfiles(_ profiles: [SyncedInstanceProfile]) throws { self.profiles = profiles }
}

private final class FakeCredentialStore: CredentialStore, @unchecked Sendable {
    struct Migration: Equatable {
        let instanceIDs: [UUID]
        let toICloud: Bool
    }

    private(set) var removedInstanceIDs: [UUID] = []
    private(set) var migrations: [Migration] = []

    var adoptError: (any Error)?

    func adoptPassword(from oldID: UUID, to newID: UUID) throws {
        if let adoptError { throw adoptError }
    }
    func password(for instanceID: UUID) throws -> String? { nil }
    func setPassword(_ password: String, for instanceID: UUID) throws {}
    func removePassword(for instanceID: UUID) throws { removedInstanceIDs.append(instanceID) }
    func migratePasswords(for instanceIDs: [UUID], toICloud: Bool) throws {
        migrations.append(Migration(instanceIDs: instanceIDs, toICloud: toICloud))
    }
}
