import Foundation
import SwiftData

@MainActor
struct FleetSyncCoordinator {
    let store: any FleetSyncStore
    let credentials: any CredentialStore
    /// Device-only operator sessions are never synced, but must follow their profile out.
    var api: PortOSAPIClient?

    func synchronize(modelContext: ModelContext, optingIn: Bool = false) throws -> FleetSyncSummary {
        // A pairing is device-owned. Neither its capability nor its routing
        // placeholder should be offered to another device through fleet sync.
        let allLocalInstances = try modelContext.fetch(FetchDescriptor<PortOSInstance>())
        let protectedIDs = Set(allLocalInstances.filter(\.usesTailcat).map(\.localID))
        let localInstances = allLocalInstances.filter { !$0.usesTailcat }
        let localByID = Dictionary(uniqueKeysWithValues: localInstances.map { ($0.localID, $0) })
        let previous = try store.loadProfiles()
        var winners = Dictionary(uniqueKeysWithValues: previous.filter {
            guard !protectedIDs.contains($0.localID) else { return false }
            guard let url = URL(string: $0.baseURLString) else { return true }
            return !TailcatEndpoint.isTailcat(url)
        }.map { ($0.localID, $0) })

        if optingIn {
            // Decide which profile owns the password before publishing local
            // copies. A phone rejoining sync may have an obsolete password.
            let uploadIDs = localInstances.compactMap { instance -> UUID? in
                if let remote = winners[instance.localID],
                   remote.supersedes(SyncedInstanceProfile(instance: instance)) { return nil }
                return instance.localID
            }
            try credentials.migratePasswords(for: uploadIDs, toICloud: true)
        }

        for instance in localInstances {
            let local = SyncedInstanceProfile(instance: instance)
            if let remote = winners[instance.localID], !local.supersedes(remote) { continue }
            winners[instance.localID] = local
        }

        var imported = 0
        var updated = 0
        var deleted = 0
        for record in winners.values {
            if record.isDeleted {
                if let local = localByID[record.localID], record.effectiveDate >= local.syncUpdatedAt {
                    try credentials.removePassword(for: local.localID)
                    try retireSession(for: local)
                    modelContext.delete(local)
                    deleted += 1
                }
                continue
            }
            if let local = localByID[record.localID] {
                if record.updatedAt > local.syncUpdatedAt {
                    if record.baseURLString != local.baseURLString {
                        // The new endpoint must never inherit an old device-only
                        // password while its separate Keychain item is in transit.
                        try credentials.discardDeviceFallback(for: local.localID)
                        try retireSession(for: local)
                    }
                    local.apply(syncedProfile: record)
                    updated += 1
                }
            } else {
                modelContext.insert(PortOSInstance(syncedProfile: record))
                imported += 1
            }
        }

        try modelContext.save()
        try store.saveChanges(Array(winners.values), comparedTo: previous)
        return FleetSyncSummary(imported: imported, updated: updated, deleted: deleted)
    }

    private func retireSession(for instance: PortOSInstance) throws {
        let token = try api?.sessions.removePersistedToken(for: instance.baseURLString)
        if let url = instance.baseURL { api?.revokeSession(baseURL: url, token: token) }
    }

    func recordDeletion(_ instance: PortOSInstance) throws {
        guard !instance.usesTailcat else { return }
        let previous = try store.loadProfiles()
        var profiles = Dictionary(uniqueKeysWithValues: previous.map { ($0.localID, $0) })
        // A profile last edited on a faster clock must stay deleted there too.
        let latest = max(instance.syncUpdatedAt, profiles[instance.localID]?.effectiveDate ?? .distantPast)
        profiles[instance.localID] = SyncedInstanceProfile(instance: instance, deletedAt: max(.now, latest))
        try store.saveChanges(Array(profiles.values), comparedTo: previous)
    }
}
