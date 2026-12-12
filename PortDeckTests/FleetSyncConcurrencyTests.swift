import SwiftData
import XCTest
@testable import PortDeck

@MainActor
func assertAsyncThrows<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath, line: UInt = #line,
    _ verify: (Error) -> Void = { _ in }
) async {
    do {
        _ = try await expression()
        XCTFail("Expected an error", file: file, line: line)
    } catch { verify(error) }
}

@MainActor
final class FleetSyncConcurrencyTests: XCTestCase {
    func testAutomaticAndManualRequestsShareOneOffMainScan() async throws {
        let fixture = try Fixture()
        let automatic = Task { await fixture.app.syncFleetIfEnabled(modelContext: fixture.context) }
        await fulfillment(of: [fixture.store.started], timeout: 3)

        // The main actor cannot run release until the manual caller has joined.
        Task { @MainActor in fixture.store.release.signal() }
        let summary = try await fixture.app.synchronizeFleet(modelContext: fixture.context)
        await automatic.value
        XCTAssertEqual(summary.updated, 1)
        XCTAssertEqual(fixture.instance.localLabel, "Remote")
        XCTAssertEqual(fixture.store.reads, 1)
        XCTAssertEqual(fixture.store.saves, 1)
    }

    func testEditDuringReadInvalidatesEvenAFutureDatedTombstoneBeforeCredentialRemoval() async throws {
        let fixture = try Fixture(deleted: true)
        let task = Task { try await fixture.app.synchronizeFleet(modelContext: fixture.context) }
        await fulfillment(of: [fixture.store.started], timeout: 3)
        fixture.instance.localLabel = "New phone edit"
        fixture.instance.markSyncMetadataChanged(at: fixture.instance.syncUpdatedAt.addingTimeInterval(1))
        try fixture.context.save()
        fixture.store.release.signal()

        await assertAsyncThrows(try await task.value) { XCTAssertTrue($0 is FleetSyncError) }
        XCTAssertEqual(try fixture.context.fetch(FetchDescriptor<PortOSInstance>()).first?.localLabel, "New phone edit")
        XCTAssertEqual(fixture.store.saves, 0)
        XCTAssertEqual(fixture.store.passwordRemovals, 0)
    }

    func testProfileSaveDuringReadCancelsScanBeforeWritingNewPasswordAndSyncingEdit() async throws {
        let fixture = try Fixture(deleted: true)
        let task = Task { await fixture.app.syncFleetIfEnabled(modelContext: fixture.context) }
        await fulfillment(of: [fixture.store.started], timeout: 3)
        let revision = fixture.instance.syncUpdatedAt.addingTimeInterval(120)
        Task { @MainActor in fixture.store.release.signal() }
        try await fixture.app.saveFleetProfile(fixture.instance, password: "fixture", modelContext: fixture.context) {
            fixture.instance.localLabel = "New phone edit"
            fixture.instance.markSyncMetadataChanged(at: revision)
        }
        await task.value
        await fixture.app.syncFleetIfEnabled(modelContext: fixture.context)

        XCTAssertEqual(fixture.store.reads, 2)
        XCTAssertEqual(fixture.store.saves, 1)
        XCTAssertEqual(fixture.store.profiles.first?.localLabel, "New phone edit")
        XCTAssertEqual(fixture.store.passwordWrites, 1)
        XCTAssertEqual(fixture.store.passwordRemovals, 0)
        XCTAssertNil(fixture.app.fleetSyncError)
    }

    func testRemovalDuringReadCancelsScanAndPublishesOnlyTombstone() async throws {
        let fixture = try Fixture()
        let task = Task { try await fixture.app.synchronizeFleet(modelContext: fixture.context) }
        await fulfillment(of: [fixture.store.started], timeout: 3)
        Task { @MainActor in fixture.store.release.signal() }
        try await fixture.app.removeFleetInstance(fixture.instance, modelContext: fixture.context)

        await assertAsyncThrows(try await task.value) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(fixture.store.saves, 1)
        XCTAssertTrue(try XCTUnwrap(fixture.store.profiles.first).isDeleted)
        XCTAssertEqual(fixture.store.passwordRemovals, 1)
        XCTAssertNil(fixture.app.fleetSyncError)
        _ = try await fixture.app.synchronizeFleet(modelContext: fixture.context)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<PortOSInstance>()), 0)
    }

    func testOptOutDuringCredentialRemovalWaitsForMatchingModelDeletion() async throws {
        let fixture = try Fixture(deleted: true)
        let retiring = expectation(description: "Removing credentials")
        fixture.store.retiring = retiring
        let task = Task { try await fixture.app.synchronizeFleet(modelContext: fixture.context) }
        await fulfillment(of: [fixture.store.started], timeout: 3)
        fixture.store.release.signal()
        await fulfillment(of: [retiring], timeout: 3)

        Task { @MainActor in fixture.store.release.signal() }
        _ = try await fixture.app.setICloudSyncEnabled(false, modelContext: fixture.context)
        let result = try await task.value
        XCTAssertEqual(result.deleted, 1)
        XCTAssertEqual(fixture.store.passwordRemovals, 1)
        XCTAssertEqual(try fixture.context.fetchCount(FetchDescriptor<PortOSInstance>()), 0)
        XCTAssertFalse(fixture.app.iCloudSyncEnabled)
    }

    func testOptOutDuringReadCancelsAutomaticSyncAndInitialOptIn() async throws {
        for enabled in [true, false] {
            let fixture = try Fixture(enabled: enabled)
            let task = Task {
                if enabled { return try await fixture.app.synchronizeFleet(modelContext: fixture.context) }
                return try await fixture.app.setICloudSyncEnabled(true, modelContext: fixture.context)
            }
            await fulfillment(of: [fixture.store.started], timeout: 3)
            Task { @MainActor in fixture.store.release.signal() }
            _ = try await fixture.app.setICloudSyncEnabled(false, modelContext: fixture.context)
            await assertAsyncThrows(try await task.value) { XCTAssertTrue($0 is CancellationError) }
            XCTAssertFalse(fixture.app.iCloudSyncEnabled)
            XCTAssertFalse(fixture.defaults.bool(forKey: AppState.iCloudSyncKey))
            XCTAssertEqual(fixture.instance.localLabel, "Local")
            XCTAssertEqual(fixture.store.saves, 0)
            XCTAssertEqual(fixture.store.migrations, enabled ? [false] : [])
            XCTAssertNil(fixture.app.fleetSyncError)
        }
    }
}

@MainActor
private final class Fixture {
    let context: ModelContext
    let instance: PortOSInstance
    let app: AppState
    let suite = "FleetSyncConcurrencyTests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let store = PausedStore()

    init(enabled: Bool = true, deleted: Bool = false) throws {
        let container = try ModelContainer(for: PortOSInstance.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = ModelContext(container)
        instance = PortOSInstance(baseURL: URL(string: "https://fixture.example")!, localLabel: "Local",
            health: PortOSHealth(status: "ok", hostname: "fixture", name: "Fixture", authRequired: true))
        context.insert(instance)
        try context.save()
        let remote = PortOSInstance(syncedProfile: SyncedInstanceProfile(instance: instance))
        remote.localLabel = "Remote"
        remote.markSyncMetadataChanged(at: instance.syncUpdatedAt.addingTimeInterval(60))
        store.profiles = [SyncedInstanceProfile(instance: remote, deletedAt: deleted ? remote.syncUpdatedAt : nil)]
        defaults = UserDefaults(suiteName: suite)!
        defaults.set(enabled, forKey: AppState.iCloudSyncKey)
        app = AppState(api: PortOSAPIClient(sessions: OperatorSessionFixture.store(InMemoryKeychainItemClient())),
                       credentials: store, fleetSyncStore: store, defaults: defaults)
    }

    deinit { defaults.removePersistentDomain(forName: suite) }
}

/// State is accessed only by the serialized worker between fixture setup
/// and the test's final await. Suspend a real synchronous read off main.
private final class PausedStore: FleetSyncStore, CredentialStore, @unchecked Sendable {
    let started = XCTestExpectation(description: "Scan started")
    var retiring: XCTestExpectation?
    let release = DispatchSemaphore(value: 0)
    var profiles: [SyncedInstanceProfile] = []
    var reads = 0
    var saves = 0
    var passwordWrites = 0
    var passwordRemovals = 0
    var migrations: [Bool] = []

    func loadProfiles() throws -> [SyncedInstanceProfile] {
        XCTAssertFalse(Thread.isMainThread)
        reads += 1
        if reads == 1 {
            started.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }
        return profiles
    }

    func saveProfiles(_ profiles: [SyncedInstanceProfile]) throws {
        XCTAssertFalse(Thread.isMainThread)
        saves += 1
        self.profiles = profiles
    }

    func password(for instanceID: UUID) throws -> String? { nil }
    func setPassword(_ password: String, for instanceID: UUID) throws {
        XCTAssertFalse(Thread.isMainThread)
        passwordWrites += 1
    }
    func removePassword(for instanceID: UUID) throws {
        XCTAssertFalse(Thread.isMainThread)
        passwordRemovals += 1
        if let retiring {
            retiring.fulfill()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }
    }
    func migratePasswords(for instanceIDs: [UUID], toICloud: Bool) throws {
        XCTAssertFalse(Thread.isMainThread)
        migrations.append(toICloud)
    }
}
