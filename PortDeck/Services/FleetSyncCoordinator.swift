import Foundation
import SwiftData

@MainActor
struct FleetSyncCoordinator {
    let store: any FleetSyncStore
    let credentials: any CredentialStore
    /// Device-only operator sessions are never synced, but must follow their profile out.
    var sessions: OperatorSessionStore?

    func synchronize(modelContext: ModelContext) throws -> FleetSyncSummary {
        // A pairing is device-owned. Neither its capability nor its routing
        // placeholder should be offered to another device through fleet sync.
        let allLocalInstances = try modelContext.fetch(FetchDescriptor<PortOSInstance>())
        let protectedIDs = Set(allLocalInstances.filter(\.usesTailcat).map(\.localID))
        let localInstances = allLocalInstances.filter { !$0.usesTailcat }
        let localByID = Dictionary(uniqueKeysWithValues: localInstances.map { ($0.localID, $0) })
        var winners = Dictionary(uniqueKeysWithValues: try store.loadProfiles().filter {
            guard !protectedIDs.contains($0.localID) else { return false }
            guard let url = URL(string: $0.baseURLString) else { return true }
            return !TailcatEndpoint.isTailcat(url)
        }.map { ($0.localID, $0) })

        for instance in localInstances {
            let local = SyncedInstanceProfile(instance: instance)
            if let remote = winners[instance.localID], remote.effectiveDate > local.effectiveDate { continue }
            winners[instance.localID] = local
        }

        var imported = 0
        var updated = 0
        var deleted = 0
        for record in winners.values {
            if record.isDeleted {
                if let local = localByID[record.localID], record.effectiveDate >= local.syncUpdatedAt {
                    try credentials.removePassword(for: local.localID)
                    _ = try sessions?.removePersistedToken(for: local.baseURLString)
                    modelContext.delete(local)
                    deleted += 1
                }
                continue
            }
            if let local = localByID[record.localID] {
                if record.updatedAt > local.syncUpdatedAt {
                    if record.baseURLString != local.baseURLString {
                        _ = try sessions?.removePersistedToken(for: local.baseURLString)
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
        try store.saveProfiles(Array(winners.values))
        return FleetSyncSummary(imported: imported, updated: updated, deleted: deleted)
    }

    func recordDeletion(_ instance: PortOSInstance) throws {
        guard !instance.usesTailcat else { return }
        var profiles = Dictionary(uniqueKeysWithValues: try store.loadProfiles().map { ($0.localID, $0) })
        profiles[instance.localID] = SyncedInstanceProfile(instance: instance, deletedAt: .now)
        try store.saveProfiles(Array(profiles.values))
    }
}
