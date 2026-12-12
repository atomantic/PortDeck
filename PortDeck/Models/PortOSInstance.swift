import Foundation
import SwiftData

enum InstanceConnectionState: String, Codable, CaseIterable {
    case unknown
    case checking
    case online
    case needsPassword
    case offline
}

@Model
final class PortOSInstance {
    @Attribute(.unique) var localID: UUID
    var baseURLString: String
    var localLabel: String
    var instanceID: String?
    var remoteName: String
    var hostname: String
    var version: String?
    var authRequired: Bool
    var connectionStateRaw: String
    var lastCheckedAt: Date?
    var lastReachableAt: Date?
    var lastError: String?
    var addedAt: Date
    var syncUpdatedAt: Date = Date.now

    init(
        localID: UUID = UUID(),
        baseURL: URL,
        localLabel: String = "",
        health: PortOSHealth,
        addedAt: Date = .now
    ) {
        self.localID = localID
        self.baseURLString = baseURL.absoluteString
        self.localLabel = localLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        instanceID = health.instanceID
        remoteName = health.name
        hostname = health.hostname
        version = health.version
        authRequired = health.authRequired
        connectionStateRaw = InstanceConnectionState.online.rawValue
        lastCheckedAt = addedAt
        lastReachableAt = addedAt
        lastError = nil
        self.addedAt = addedAt
        syncUpdatedAt = addedAt
    }

    init(syncedProfile: SyncedInstanceProfile) {
        localID = syncedProfile.localID
        baseURLString = syncedProfile.baseURLString
        localLabel = syncedProfile.localLabel
        instanceID = syncedProfile.instanceID
        remoteName = syncedProfile.remoteName
        hostname = syncedProfile.hostname
        version = syncedProfile.version
        authRequired = syncedProfile.authRequired
        connectionStateRaw = InstanceConnectionState.unknown.rawValue
        lastCheckedAt = nil
        lastReachableAt = nil
        lastError = nil
        addedAt = syncedProfile.addedAt
        syncUpdatedAt = syncedProfile.updatedAt
    }

    /// An endpoint edit keeps the SwiftData id but invalidates host-specific results.
    struct Route: Hashable, Sendable {
        let id: UUID
        let endpoint: String
    }

    var route: Route { Route(id: localID, endpoint: baseURLString) }

    var baseURL: URL? { URL(string: baseURLString) }
    var usesTailcat: Bool { baseURL.map(TailcatEndpoint.isTailcat) ?? false }

    var displayName: String {
        let trimmedLabel = localLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedLabel.isEmpty { return trimmedLabel }
        if !remoteName.isEmpty { return remoteName }
        if !hostname.isEmpty { return hostname }
        return baseURL?.host ?? "PortOS"
    }

    var connectionState: InstanceConnectionState {
        get { InstanceConnectionState(rawValue: connectionStateRaw) ?? .unknown }
        set { connectionStateRaw = newValue.rawValue }
    }

    func apply(health: PortOSHealth, checkedAt: Date = .now) {
        instanceID = health.instanceID
        remoteName = health.name
        hostname = health.hostname
        version = health.version
        if health.authRequiredWasReported { authRequired = health.authRequired }
        lastCheckedAt = checkedAt
        lastReachableAt = checkedAt
        lastError = nil
        connectionState = .online
    }

    func markFailure(_ error: Error, checkedAt: Date = .now) {
        lastCheckedAt = checkedAt
        lastError = error.portOSDescription(instanceName: displayName)
        guard let apiError = error as? PortOSAPIError else {
            connectionState = .offline
            return
        }
        if apiError == .authenticationRequired {
            connectionState = .needsPassword
        } else if apiError.instanceWasReachable {
            // A refusal is not a credential problem; keep the known state.
            if connectionState == .checking { connectionState = .online }
        } else {
            connectionState = .offline
        }
    }

    func apply(syncedProfile: SyncedInstanceProfile) {
        if baseURLString != syncedProfile.baseURLString {
            connectionState = .unknown
            lastCheckedAt = nil
            lastReachableAt = nil
            lastError = nil
        }
        baseURLString = syncedProfile.baseURLString
        localLabel = syncedProfile.localLabel
        instanceID = syncedProfile.instanceID
        remoteName = syncedProfile.remoteName
        hostname = syncedProfile.hostname
        version = syncedProfile.version
        authRequired = syncedProfile.authRequired
        addedAt = syncedProfile.addedAt
        syncUpdatedAt = syncedProfile.updatedAt
    }

    func markSyncMetadataChanged(at date: Date = .now) {
        syncUpdatedAt = date
    }
}
