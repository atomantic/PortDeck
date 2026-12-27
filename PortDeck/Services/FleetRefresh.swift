import Foundation
import Observation
import SwiftData

/// A fleet check owns only transient UI state. Saving another profile during
/// discovery must never persist "Checking" for a cancelled request.
@MainActor
@Observable
final class FleetRefresh {
    private(set) var checking: Set<UUID> = []
    private static let concurrencyLimit = 4

    func run(_ instances: [PortOSInstance], api: PortOSAPIClient, credentials: any CredentialStore) async {
        await withTaskGroup(of: Void.self) { group in
            var inFlight = 0
            for instance in instances {
                if inFlight == Self.concurrencyLimit {
                    await group.next()
                    inFlight -= 1
                }
                guard !Task.isCancelled else { break }
                guard let check = InstanceRefresh(instance) else { continue }
                inFlight += 1
                group.addTask { @MainActor in
                    self.checking.insert(check.id)
                    defer { self.checking.remove(check.id) }
                    // Each failure is recorded on its own profile by the shared check.
                    _ = try? await check.run(api: api, credentials: credentials) { api, baseURL, password in
                        try await Self.accessCheck(api: api, baseURL: baseURL, password: password) { check.isCurrent }
                    }
                }
            }
        }
    }

    /// Fleet only needs to learn whether the saved password works. `/api/instances/assignable`
    /// applies the same access rule as `/api/instances` without the federation details.
    /// PortOS builds from before 2026-08-18 lack that route and answer 404, so fall back to topology.
    /// The fallback sends the password again, so it runs only while the profile is still current.
    static func accessCheck(
        api: PortOSAPIClient, baseURL: URL, password: String?, isCurrent: () -> Bool
    ) async throws {
        do {
            _ = try await api.assignableInstances(baseURL: baseURL, password: password)
        } catch PortOSAPIError.server(status: 404, _) {
            guard isCurrent() else { throw CancellationError() }
            _ = try await api.topology(baseURL: baseURL, password: password)
        }
    }
}

/// Fleet and detail refresh must both discard results for removed or edited
/// profiles, especially before reading a new password for an old endpoint.
@MainActor
struct InstanceRefresh {
    let id: UUID
    let baseURL: URL
    private let instance: PortOSInstance
    private let updatedAt: Date

    init?(_ instance: PortOSInstance) {
        guard instance.modelContext != nil, !instance.isDeleted, let baseURL = instance.baseURL else { return nil }
        self.instance = instance
        self.id = instance.localID
        self.baseURL = baseURL
        self.updatedAt = instance.syncUpdatedAt
    }

    var isCurrent: Bool {
        !Task.isCancelled && instance.modelContext != nil && !instance.isDeleted
            && instance.baseURL == baseURL && instance.syncUpdatedAt == updatedAt
    }

    /// Checks health, then runs `secondRequest` with the saved password once health passes.
    func run<Response>(
        api: PortOSAPIClient,
        credentials: any CredentialStore,
        secondRequest: (PortOSAPIClient, URL, String?) async throws -> Response
    ) async throws -> (response: Response, password: String?) {
        guard isCurrent else { throw CancellationError() }
        var discovered: PortOSHealth?
        do {
            let health = try await api.discover(baseURL: baseURL)
            guard isCurrent else { throw CancellationError() }
            discovered = health
            let password = try credentials.password(for: id)
            if health.authRequired && (password?.isEmpty ?? true) {
                throw PortOSAPIError.authenticationRequired
            }
            let response = try await secondRequest(api, baseURL, password)
            guard isCurrent else { throw CancellationError() }
            instance.apply(health: health)
            return (response, password)
        } catch {
            guard isCurrent, !(error is CancellationError) else { throw CancellationError() }
            if let discovered { instance.apply(health: discovered) }
            if case PortOSAPIError.authenticationRequired = error { instance.authRequired = true }
            instance.markFailure(error)
            throw error
        }
    }
}
