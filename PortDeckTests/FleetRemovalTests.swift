import SwiftData
import XCTest
@testable import PortDeck

@MainActor
final class FleetRemovalTests: XCTestCase {
    func testSyncedRemovalPublishesBeforeCredentialAndSaveAndCannotReturn() async throws {
        let fixture = try Fixture()
        try await fixture.remove()

        XCTAssertEqual(fixture.events.values, ["cloud", "credential", "save"])
        XCTAssertTrue(try fixture.rows().isEmpty)
        let record = try XCTUnwrap(fixture.cloud.profiles.first)
        XCTAssertTrue(record.isDeleted)
        let stored = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        XCTAssertFalse(stored.lowercased().contains("fixture"), "The record must not keep the address or names")
        XCTAssertNil(fixture.credentials.value)
        XCTAssertNil(fixture.state.selectedInstanceID)
        _ = try await fixture.state.synchronizeFleet(modelContext: fixture.context)
        XCTAssertTrue(try fixture.rows().isEmpty)
    }

    func testTombstoneFailurePreservesRowSelectionAndCredentialThenRetryFinishes() async throws {
        let fixture = try Fixture()
        fixture.cloud.failure = .cloud
        await assertAsyncThrows(try await fixture.remove()) { XCTAssertEqual($0 as? Failure, .cloud) }
        XCTAssertEqual(fixture.events.values, ["cloud"])
        XCTAssertEqual(try fixture.rows().map(\.localID), [fixture.instance.localID])
        XCTAssertEqual(fixture.state.selectedInstanceID, fixture.instance.localID)
        XCTAssertEqual(fixture.credentials.value, "fixture-password")
        XCTAssertFalse(try XCTUnwrap(fixture.cloud.profiles.first).isDeleted)

        fixture.cloud.failure = nil
        try await fixture.remove()
        _ = try await fixture.state.synchronizeFleet(modelContext: fixture.context)
        XCTAssertTrue(try fixture.rows().isEmpty)
    }

    func testCloudReadFailurePreventsAllLaterSideEffects() async throws {
        let fixture = try Fixture()
        fixture.cloud.loadFailure = true
        await assertAsyncThrows(try await fixture.remove())
        XCTAssertTrue(fixture.events.values.isEmpty)
        XCTAssertEqual(try fixture.rows().count, 1)
        XCTAssertEqual(fixture.state.selectedInstanceID, fixture.instance.localID)
        XCTAssertEqual(fixture.credentials.value, "fixture-password")
    }

    func testCredentialFailureRetainsRowAndSelectionAndPublishedTombstoneCanBeRetried() async throws {
        let fixture = try Fixture()
        fixture.credentials.failure = .credential
        await assertAsyncThrows(try await fixture.remove()) { XCTAssertEqual($0 as? Failure, .credential) }
        XCTAssertEqual(fixture.events.values, ["cloud", "credential"])
        XCTAssertEqual(try fixture.rows().count, 1)
        XCTAssertEqual(fixture.state.selectedInstanceID, fixture.instance.localID)
        XCTAssertTrue(try XCTUnwrap(fixture.cloud.profiles.first).isDeleted)

        fixture.credentials.failure = nil
        try await fixture.remove()
        XCTAssertTrue(try fixture.rows().isEmpty)
        XCTAssertNil(fixture.state.selectedInstanceID)
    }

    func testDeletionSaveFailureRollsBackRowAndKeepsSelectionUntilRetry() async throws {
        let fixture = try Fixture()
        let destination = PostPracticeReminderDestination(profileID: fixture.instance.localID, profileName: "Fixture")
        try await fixture.state.postPracticeReminder.set(destination: destination, time: .now)
        fixture.events.failSave = true
        fixture.instance.localLabel = "Pending edit"
        await assertAsyncThrows(try await fixture.remove()) { XCTAssertEqual($0 as? Failure, .save) }
        XCTAssertEqual(fixture.events.values, ["cloud", "credential", "save"])
        XCTAssertEqual(try fixture.rows().map(\.localID), [fixture.instance.localID])
        XCTAssertEqual(fixture.instance.localLabel, "Pending edit")
        XCTAssertEqual(fixture.state.selectedInstanceID, fixture.instance.localID)
        XCTAssertFalse(fixture.instance.isDeleted)
        XCTAssertNil(fixture.credentials.value)

        XCTAssertEqual(fixture.state.postPracticeReminder.configuration?.destination, destination)
        XCTAssertEqual(fixture.reminder.removals, 0)
        fixture.events.failSave = false
        try await fixture.remove()
        XCTAssertEqual(fixture.reminder.removals, 1)
        XCTAssertNil(fixture.state.postPracticeReminder.configuration)
        XCTAssertTrue(try fixture.rows().isEmpty)
        XCTAssertNil(fixture.state.selectedInstanceID)
    }

    func testRemovalErasesOnlyThatProfilesUnsentPractice() async throws {
        let fixture = try Fixture(sync: false)
        let other = PortOSInstance(syncedProfile: SyncedInstanceProfile(instance: fixture.instance))
        other.localID = UUID()
        fixture.context.insert(other)
        try fixture.context.save()
        for route in [fixture.instance.route, other.route] {
            var session = PostPracticeSession(
                route: route, profileName: "Fixture",
                drill: .init(type: "multiplication", config: nil, questions: [.init(prompt: "2 x 3", expected: 6)])
            )
            session.record(answer: 6)
            let run = try XCTUnwrap(PendingPostPractice(session: session))
            XCTAssertTrue(fixture.state.postPracticeRuns.stage(run, for: route))
        }

        try await fixture.remove()

        XCTAssertEqual(Array(fixture.state.postPracticeRuns.pending.keys), [other.localID])
        XCTAssertEqual(Array(PostPracticeRunStore(defaults: fixture.defaults).pending.keys), [other.localID])
    }

    func testLocalOnlyRemovalDoesNotReadOrWriteCloud() async throws {
        let fixture = try Fixture(sync: false)
        fixture.cloud.loadFailure = true
        try await fixture.remove()
        XCTAssertEqual(fixture.events.values, ["credential", "save"])
        XCTAssertFalse(try XCTUnwrap(fixture.cloud.profiles.first).isDeleted)
        XCTAssertTrue(try fixture.rows().isEmpty)
    }

    func testRemovalDeletesDeviceOnlySessionAndRevokesIt() async throws {
        let fixture = try Fixture()
        let key = fixture.instance.baseURLString
        await fixture.state.api.sessions.seed("fixture-session", for: key)
        XCTAssertNotNil(fixture.sessionKeychain.data(account: key))

        try await fixture.remove()

        XCTAssertNil(fixture.sessionKeychain.data(account: key), "The token must leave with the profile")
        // Revocation is best-effort and runs after persistence.
        var attempts = 0
        while await fixture.transport.paths.isEmpty, attempts < 200 {
            attempts += 1
            try await Task.sleep(for: .milliseconds(10))
        }
        let logout = await fixture.transport.requests.first
        XCTAssertEqual(logout?.url?.path, "/api/auth/logout")
        XCTAssertEqual(logout?.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-session")
        let remaining = await fixture.state.api.sessions.token(for: key)
        XCTAssertNil(remaining)
    }

    func testFailedSaveKeepsSessionWithoutLogoutUntilRemovalSucceeds() async throws {
        let fixture = try Fixture()
        let key = fixture.instance.baseURLString
        await fixture.state.api.sessions.seed("fixture-session", for: key)
        fixture.events.failSave = true

        await assertAsyncThrows(try await fixture.remove()) { XCTAssertEqual($0 as? Failure, .save) }

        XCTAssertEqual(fixture.sessionKeychain.data(account: key), Data("fixture-session".utf8))
        let kept = await fixture.state.api.sessions.token(for: key)
        XCTAssertEqual(kept, "fixture-session")

        fixture.events.failSave = false
        try await fixture.remove()

        XCTAssertNil(fixture.sessionKeychain.data(account: key))
        let remaining = await fixture.state.api.sessions.token(for: key)
        XCTAssertNil(remaining)
        var attempts = 0
        while await fixture.transport.paths.isEmpty, attempts < 200 {
            attempts += 1
            try await Task.sleep(for: .milliseconds(10))
        }
        let paths = await fixture.transport.paths
        XCTAssertEqual(paths, ["/api/auth/logout"], "Only the successful removal logs out")
    }

    func testEndpointEditDuringRemovalRestoresSessionToTheRemovedEndpoint() async throws {
        let fixture = try Fixture()
        let key = fixture.instance.baseURLString
        let edited = "https://edited.example"
        await fixture.state.api.sessions.seed("fixture-session", for: key)
        nonisolated(unsafe) let instance = fixture.instance
        // The removal is suspended on its worker here, so the main queue is free.
        fixture.credentials.onRemove = { DispatchQueue.main.sync { instance.baseURLString = edited } }

        await assertAsyncThrows(try await fixture.remove()) { error in
            guard case FleetSyncError.fleetChanged = error else {
                return XCTFail("Expected fleetChanged, got \(error)")
            }
        }

        XCTAssertEqual(fixture.sessionKeychain.data(account: key), Data("fixture-session".utf8))
        let kept = await fixture.state.api.sessions.token(for: key)
        XCTAssertEqual(kept, "fixture-session")
        XCTAssertNil(fixture.sessionKeychain.data(account: edited), "A token never follows an edited address")
        let paths = await fixture.transport.paths
        XCTAssertTrue(paths.isEmpty)
    }

    func testRemovalSelectsRemainingRowAndPreservesOtherSelection() async throws {
        let fixture = try Fixture()
        let other = PortOSInstance(syncedProfile: SyncedInstanceProfile(instance: fixture.instance))
        other.localID = UUID()
        fixture.context.insert(other)
        try fixture.context.save()
        try await fixture.remove()
        XCTAssertEqual(fixture.state.selectedInstanceID, other.localID)

        let unselected = PortOSInstance(syncedProfile: SyncedInstanceProfile(instance: other))
        unselected.localID = UUID()
        fixture.context.insert(unselected)
        try fixture.context.save()
        try await fixture.state.removeFleetInstance(unselected, modelContext: fixture.context)
        XCTAssertEqual(fixture.state.selectedInstanceID, other.localID)
    }
}

private enum Failure: Error { case cloud, credential, save }
private final class Events {
    var values: [String] = []
    var failSave = false
}

@MainActor
private final class Fixture {
    let context: ModelContext
    let instance: PortOSInstance
    let events = Events()
    let cloud: RemovalCloudStore
    let credentials: RemovalCredentialStore
    let sessionKeychain = InMemoryKeychainItemClient()
    let transport = ScriptedTransport { _ in .init(body: #"{"ok":true}"#) }
    let reminder = RemovalReminderSpy()
    let state: AppState
    let suiteName = "FleetRemovalTests.\(UUID().uuidString)"
    let defaults: UserDefaults

    init(sync: Bool = true) throws {
        let container = try ModelContainer(for: PortOSInstance.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = ModelContext(container)
        context.autosaveEnabled = false
        instance = PortOSInstance(baseURL: URL(string: "https://fixture.example")!, localLabel: "Fixture",
            health: PortOSHealth(status: "ok", version: "1", hostname: "fixture", instanceID: "fixture",
                                name: "Fixture", authRequired: true, scheme: "https"))
        context.insert(instance)
        try context.save()
        cloud = RemovalCloudStore(events: events, profiles: [SyncedInstanceProfile(instance: instance)])
        credentials = RemovalCredentialStore(events: events)
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(sync, forKey: AppState.iCloudSyncKey)
        let events = events
        state = AppState(
            api: PortOSAPIClient(transport: transport, sessions: OperatorSessionFixture.store(sessionKeychain)),
            credentials: credentials, fleetSyncStore: cloud, defaults: defaults,
            postPracticeReminders: reminder,
            saveFleetRemoval: { context in
                events.values.append("save")
                if events.failSave { throw Failure.save }
                try context.save()
            })
        state.select(instance)
    }

    deinit { defaults.removePersistentDomain(forName: suiteName) }
    func rows() throws -> [PortOSInstance] { try context.fetch(FetchDescriptor<PortOSInstance>()) }
    func remove() async throws { try await state.removeFleetInstance(instance, modelContext: context) }
}

@MainActor
private final class RemovalReminderSpy: PostPracticeReminderScheduling {
    var removals = 0
    func schedule(destination: PostPracticeReminderDestination, minutes: Int) async throws {}
    func remove() { removals += 1 }
}

private final class RemovalCloudStore: FleetSyncStore, @unchecked Sendable {
    let events: Events
    var profiles: [SyncedInstanceProfile]
    var failure: Failure?
    var loadFailure = false
    init(events: Events, profiles: [SyncedInstanceProfile]) { self.events = events; self.profiles = profiles }
    func loadProfiles() throws -> [SyncedInstanceProfile] {
        if loadFailure { throw Failure.cloud }
        return profiles
    }
    func saveProfiles(_ profiles: [SyncedInstanceProfile]) throws {
        events.values.append("cloud")
        if let failure { throw failure }
        self.profiles = profiles
    }
}

private final class RemovalCredentialStore: CredentialStore, @unchecked Sendable {
    let events: Events
    var failure: Failure?
    var value: String? = "fixture-password"
    var onRemove: (@Sendable () -> Void)?
    init(events: Events) { self.events = events }
    func password(for instanceID: UUID) throws -> String? { value }
    func setPassword(_ password: String, for instanceID: UUID) throws { value = password }
    func removePassword(for instanceID: UUID) throws {
        events.values.append("credential")
        if let failure { throw failure }
        value = nil
        onRemove?()
    }
    func migratePasswords(for instanceIDs: [UUID], toICloud: Bool) throws {}
}
