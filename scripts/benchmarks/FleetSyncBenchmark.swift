// Copied into an isolated test target by run_fleet_benchmark.sh.
// No live servers or device credentials are read.
import Security
import SwiftData
import SwiftUI
import XCTest
import os
@testable import PortDeck

@MainActor
final class FleetSyncBenchmark: XCTestCase {
    private struct Sample {
        let container: ModelContainer
        let state: AppState
        let client: SlowKeychain
        let reads: Int
        let row: String
    }

    func testFleetSync() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        // Complete all sync timings before presenting any windows. Otherwise
        // SwiftUI can tear down a previous view while the main actor is free.
        var samples: [Sample] = []
        for count in [1, 20, 100] {
            for sample in 1...3 {
                samples.append(try await measureFleet(count, sample: sample))
            }
        }
        for sample in samples {
            try await present(sample, scene: scene)
            try await Task.sleep(for: .milliseconds(350))
        }
    }

    private func measureFleet(_ count: Int, sample: Int) async throws -> Sample {
        let container = try ModelContainer(for: PortOSInstance.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        let context = container.mainContext
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var items: [String: Data] = [:]
        for index in 0..<(count + 2) {
            let instance = PortOSInstance(
                baseURL: URL(string: "https://fleet-\(index).invalid:5555")!, localLabel: "Host \(index)",
                health: PortOSHealth(status: "ok", hostname: "host-\(index)", name: "Host \(index)", authRequired: false)
            )
            if index < count { context.insert(instance) }
            let profile = SyncedInstanceProfile(instance: instance, deletedAt: index < count ? nil : .now)
            items[instance.localID.uuidString] = try encoder.encode(profile)
        }
        try context.save()
        let suite = "FleetSyncBenchmark.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AppState.iCloudSyncKey)
        let client = SlowKeychain(items: items)
        let state = AppState(api: PortOSAPIClient(transport: DemoHTTPTransport()),
                             credentials: DemoCredentialStore(),
                             fleetSyncStore: ICloudFleetSyncStore(keychain: client),
                             defaults: defaults, isOfflineDemo: true)

        let start = CACurrentMediaTime()
        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let result = try await state.synchronizeFleet(modelContext: context)
        let cpuMS = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e6
        let elapsedMS = (CACurrentMediaTime() - start) * 1000
        let counters = client.counters
        XCTAssertEqual(result, .noChanges)
        XCTAssertEqual(counters.writes, 0)
        XCTAssertGreaterThanOrEqual(counters.reads, count + 2)

        let row = String(format: "FLEET_SAMPLE %d %d %d %d %.2f %.2f %.2f", count, sample,
                         counters.reads, counters.writes, counters.mainMS, cpuMS, elapsedMS)
        return Sample(container: container, state: state, client: client, reads: counters.reads, row: row)
    }

    private func present(_ sample: Sample, scene: UIWindowScene) async throws {
        let state = sample.state
        let container = sample.container
        let context = container.mainContext
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .normal + 1
        window.rootViewController = UIHostingController(rootView: FleetView().environment(state).modelContainer(container))
        let probe = FrameProbe()
        let link = CADisplayLink(target: probe, selector: #selector(FrameProbe.tick))
        defer {
            link.invalidate()
            window.isHidden = true
            window.rootViewController = nil
        }
        let models = try context.fetch(FetchDescriptor<PortOSInstance>())
        let refreshStart = Date()
        let presentation = CACurrentMediaTime()
        window.isHidden = false
        window.layoutIfNeeded()
        link.add(to: .main, forMode: .common)
        await fulfillment(of: [probe.ready], timeout: 15)
        let frameMS = (probe.first - presentation) * 1000
        // Drain the Fleet view's sync and health checks before the next sample.
        let deadline = CACurrentMediaTime() + 15
        func refreshFinished() -> Bool {
            models.allSatisfy { ($0.lastCheckedAt ?? .distantPast) >= refreshStart }
        }
        while !refreshFinished(), CACurrentMediaTime() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(refreshFinished())
        XCTAssertGreaterThanOrEqual(sample.client.counters.reads, 2 * sample.reads)
        print(sample.row, String(format: "%.2f", frameMS))
    }
}

@MainActor
private final class FrameProbe: NSObject {
    let ready = XCTestExpectation(description: "First display tick after fleet layout")
    private(set) var first = 0.0

    @objc func tick() {
        guard first == 0 else { return }
        first = CACurrentMediaTime()
        ready.fulfill()
    }
}

private final class SlowKeychain: KeychainItemClient {
    struct Counters: Sendable {
        var reads = 0
        var writes = 0
        var mainMS = 0.0
    }

    private let items: [String: Data]
    private let counts = OSAllocatedUnfairLock(initialState: Counters())
    var counters: Counters { counts.withLock { $0 } }
    init(items: [String: Data]) { self.items = items }

    func copyMatching(_ query: [String: Any]) -> (status: OSStatus, item: Any?) {
        let start = CACurrentMediaTime()
        defer {
            counts.withLock {
                $0.reads += 1
                if Thread.isMainThread { $0.mainMS += (CACurrentMediaTime() - start) * 1000 }
            }
        }
        Thread.sleep(forTimeInterval: 0.005)
        if let account = query[kSecAttrAccount as String] as? String {
            guard let data = items[account] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, data)
        }
        return (errSecSuccess, items.keys.map { [kSecAttrAccount as String: $0] })
    }

    private func write() -> OSStatus {
        counts.withLock { $0.writes += 1 }
        return errSecSuccess
    }
    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus { write() }
    func add(_ attributes: [String: Any]) -> OSStatus { write() }
    func delete(_ query: [String: Any]) -> OSStatus { write() }
}
