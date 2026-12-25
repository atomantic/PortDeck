import Foundation
import SwiftData

enum FleetSyncError: LocalizedError {
    case fleetChanged

    var errorDescription: String? {
        "The fleet changed during sync. Try again to sync the latest changes."
    }
}

@MainActor
struct FleetSyncCoordinator {
    let worker: FleetSyncWorker

    init(store: any FleetSyncStore, credentials: any CredentialStore, api: PortOSAPIClient? = nil) {
        worker = FleetSyncWorker(store: store, credentials: credentials, api: api)
    }

    func synchronize(
        modelContext: ModelContext, optingIn: Bool = false, willCommit: () -> Void = {}
    ) async throws -> FleetSyncSummary {
        let rows = try modelContext.fetch(FetchDescriptor<PortOSInstance>())
        // Pairings are device-owned. Send only their IDs so an incoming
        // profile cannot overwrite a pairing with the same identifier.
        let protectedIDs = Set(rows.filter(\.usesTailcat).map(\.localID))
        let local = rows.filter { !protectedIDs.contains($0.localID) }.map { SyncedInstanceProfile(instance: $0) }
        let plan = try await worker.prepare(local: local, protectedIDs: protectedIDs, optingIn: optingIn)

        func validatedRows() throws -> [UUID: PortOSInstance] {
            try Task.checkCancellation()
            let current = try modelContext.fetch(FetchDescriptor<PortOSInstance>())
            let byID = Dictionary(uniqueKeysWithValues: current.map { ($0.localID, $0) })
            guard current.count == rows.count,
                  protectedIDs.allSatisfy({ byID[$0]?.usesTailcat == true }),
                  local.allSatisfy({ profile in
                      guard let row = byID[profile.localID] else { return false }
                      return row.syncUpdatedAt == profile.updatedAt && row.baseURLString == profile.baseURLString
                  }) else { throw FleetSyncError.fleetChanged }
            return byID
        }

        // Check before any credential side effects, and again after suspension.
        var localByID = try validatedRows()
        willCommit()
        if optingIn || !plan.retirements.isEmpty {
            try await worker.updateCredentials(plan)
            localByID = try validatedRows()
        }
        var imported = 0
        var updated = 0
        var deleted = 0
        for record in plan.winners {
            if let local = localByID[record.localID] {
                if record.isDeleted {
                    modelContext.delete(local)
                    deleted += 1
                } else if record.updatedAt > local.syncUpdatedAt {
                    local.apply(syncedProfile: record)
                    updated += 1
                }
            } else if !record.isDeleted {
                modelContext.insert(PortOSInstance(syncedProfile: record))
                imported += 1
            }
        }

        try modelContext.save()
        try await worker.publish(plan.winners, comparedTo: plan.previous)
        return FleetSyncSummary(imported: imported, updated: updated, deleted: deleted)
    }

    func recordDeletion(_ instance: PortOSInstance) async throws {
        guard !instance.usesTailcat else { return }
        let revision = instance.syncUpdatedAt
        let route = instance.route
        let previous = try await worker.loadProfiles()
        guard !instance.isDeleted, route == instance.route, revision == instance.syncUpdatedAt else {
            throw FleetSyncError.fleetChanged
        }
        // A profile last edited on a faster clock must stay deleted there too.
        let remote = previous.first { $0.localID == route.id }
        let latest = max(revision, remote?.effectiveDate ?? .distantPast)
        let deletion = SyncedInstanceProfile(instance: instance, deletedAt: max(.now, latest))
        try await worker.publish(previous.filter { $0.localID != route.id } + [deletion], comparedTo: previous)
    }
}

/// Only immutable values cross this boundary. All synchronous fleet Keychain
/// operations (including JSON coding and migration) run serially off main.
actor FleetSyncWorker {
    private let store: any FleetSyncStore
    private let credentials: any CredentialStore
    private let api: PortOSAPIClient?

    init(store: any FleetSyncStore, credentials: any CredentialStore, api: PortOSAPIClient?) {
        self.store = store
        self.credentials = credentials
        self.api = api
    }

    struct Plan: Sendable {
        let previous: [SyncedInstanceProfile]
        let winners: [SyncedInstanceProfile]
        let uploads: [UUID]?
        let retirements: [(local: SyncedInstanceProfile, deleted: Bool)]
    }

    func loadProfiles() throws -> [SyncedInstanceProfile] {
        try Task.checkCancellation()
        return try store.loadProfiles()
    }

    func prepare(local: [SyncedInstanceProfile], protectedIDs: Set<UUID>, optingIn: Bool) throws -> Plan {
        let previous = try loadProfiles()
        try Task.checkCancellation()
        var winners = Dictionary(uniqueKeysWithValues: previous.filter {
            guard !protectedIDs.contains($0.localID) else { return false }
            guard let url = URL(string: $0.baseURLString) else { return true }
            return !TailcatEndpoint.isTailcat(url)
        }.map { ($0.localID, $0) })

        var uploads: [UUID] = []
        var retirements: [(SyncedInstanceProfile, Bool)] = []
        for profile in local {
            if let remote = winners[profile.localID], remote.supersedes(profile) {
                if remote.isDeleted || remote.baseURLString != profile.baseURLString {
                    retirements.append((profile, remote.isDeleted))
                }
            } else {
                // Rejoining sync must never replace a newer remote password.
                if optingIn { uploads.append(profile.localID) }
                if let remote = winners[profile.localID], !profile.supersedes(remote) { continue }
                winners[profile.localID] = profile
            }
        }
        return Plan(previous: previous, winners: Array(winners.values),
                    uploads: optingIn ? uploads : nil, retirements: retirements)
    }

    func updateCredentials(_ plan: Plan) throws {
        try Task.checkCancellation()
        if let uploads = plan.uploads {
            try credentials.migratePasswords(for: uploads, toICloud: true)
        }
        for (local, deleted) in plan.retirements {
            try Task.checkCancellation()
            if deleted {
                try credentials.removePassword(for: local.localID)
            } else {
                // A moved endpoint must not inherit the old device-only password.
                try credentials.discardDeviceFallback(for: local.localID)
            }
            let token = try api?.sessions.removePersistedToken(for: local.baseURLString)
            if let url = URL(string: local.baseURLString) { api?.revokeSession(baseURL: url, token: token) }
        }
    }

    func publish(_ profiles: [SyncedInstanceProfile], comparedTo previous: [SyncedInstanceProfile]) throws {
        try Task.checkCancellation()
        // This also rewrites deletion records that earlier versions saved in full.
        try store.saveChanges(profiles.map(\.minimized), comparedTo: previous)
    }

    func retainLocalPasswords(for ids: [UUID]) throws {
        try credentials.migratePasswords(for: ids, toICloud: false)
    }

    func savePassword(_ password: String?, for id: UUID) throws {
        if let password {
            try credentials.setPassword(password, for: id)
        } else {
            try credentials.removePassword(for: id)
        }
    }

    func removeSecureState(id: UUID, endpoint: String, usesTailcat: Bool, tailcat: TailcatTunnelPool) throws
        -> (FleetInstanceRemoval, FleetInstanceRemoval.Compensation, String?) {
        let removal = try FleetInstanceRemoval(id: id, usesTailcat: usesTailcat, credentials: credentials, tailcat: tailcat)
        let compensation = try removal.removeSecureState()
        do {
            let token = try api?.sessions.removePersistedToken(for: endpoint)
            return (removal, compensation, token)
        } catch {
            try compensation.restoreAfterPersistenceFailure()
            throw error
        }
    }

    /// Separate from `restore`, so a pairing that cannot be restored does not
    /// also cost the session. `endpoint` is the one whose token was removed.
    func restoreSession(_ token: String?, for endpoint: String) {
        if let token { api?.sessions.restorePersistedToken(token, for: endpoint) }
    }

    func restore(_ compensation: FleetInstanceRemoval.Compensation) throws {
        try compensation.restoreAfterPersistenceFailure()
    }
}
