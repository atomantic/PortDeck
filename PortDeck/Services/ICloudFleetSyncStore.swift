import Foundation
import Security

protocol FleetSyncStore: Sendable {
    func loadProfiles() throws -> [SyncedInstanceProfile]
    func saveProfiles(_ profiles: [SyncedInstanceProfile]) throws
}

/// Stores one fleet profile per synchronizable Keychain item so edits to separate
/// instances on separate devices cannot overwrite the whole fleet as one blob.
final class ICloudFleetSyncStore: FleetSyncStore, @unchecked Sendable {
    private let keychain: any KeychainItemClient
    private let service: String
    private let legacyIndexAccount = "fleet-index-v1"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(
        service: String = "net.shadowpuppet.PortDeck.icloud-fleet",
        keychain: any KeychainItemClient = SystemKeychainItemClient()
    ) {
        self.keychain = keychain
        self.service = service
        encoder.outputFormatting = .sortedKeys
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    func loadProfiles() throws -> [SyncedInstanceProfile] {
        Array(try readFleet().profiles.values)
    }

    private struct Fleet {
        var profiles: [UUID: SyncedInstanceProfile] = [:]
        var individualItems: [UUID: Data] = [:]
        var legacyIDs: Set<UUID> = []
        var hasLegacyIndex = false
    }

    private func readFleet() throws -> Fleet {
        var query = serviceQuery
        query[kSecReturnAttributes as String] = true
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        let (status, item) = keychain.copyMatching(query)
        if status == errSecItemNotFound { return Fleet() }
        guard status == errSecSuccess else { throw CredentialStoreError.keychain(status) }

        let rawItems: [[String: Any]]
        if let matches = item as? [[String: Any]] {
            rawItems = matches
        } else if let match = item as? [String: Any] {
            rawItems = [match]
        } else {
            throw CredentialStoreError.invalidData
        }

        var fleet = Fleet()
        for rawItem in rawItems {
            guard let data = rawItem[kSecValueData as String] as? Data else {
                throw CredentialStoreError.invalidData
            }
            if let profile = try? decoder.decode(SyncedInstanceProfile.self, from: data) {
                fleet.individualItems[profile.localID] = data
                merge(profile, into: &fleet.profiles)
                continue
            }
            // Migrate the short-lived fleet-index format used by early development builds.
            if let legacyProfiles = try? decoder.decode([SyncedInstanceProfile].self, from: data) {
                fleet.hasLegacyIndex = true
                fleet.legacyIDs.formUnion(legacyProfiles.map(\.localID))
                for profile in legacyProfiles { merge(profile, into: &fleet.profiles) }
                continue
            }
            throw CredentialStoreError.invalidData
        }
        return fleet
    }

    func saveProfiles(_ profiles: [SyncedInstanceProfile]) throws {
        // Keychain can change while SwiftData is applying a merge. Recheck once
        // for the batch so an older snapshot cannot overwrite a newer arrival.
        let current = try readFleet()
        var unmigrated = current.legacyIDs
        for profile in profiles {
            if let existing = current.profiles[profile.localID], existing.supersedes(profile) { continue }
            unmigrated.remove(profile.localID)
            let data = try encoder.encode(profile)
            guard current.individualItems[profile.localID] != data else { continue }
            try save(data, account: profile.localID.uuidString)
        }
        guard current.hasLegacyIndex, unmigrated.isEmpty else { return }

        // Once every profile has its own item, the old all-fleet blob is redundant.
        let legacyDeleteStatus = keychain.delete(profileQuery(account: legacyIndexAccount))
        guard legacyDeleteStatus == errSecSuccess || legacyDeleteStatus == errSecItemNotFound else {
            throw CredentialStoreError.keychain(legacyDeleteStatus)
        }
    }

    private func save(_ data: Data, account: String) throws {
        let query = profileQuery(account: account)
        let updateStatus = keychain.update(query, attributes: [kSecValueData as String: data])
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw CredentialStoreError.keychain(updateStatus) }

        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = keychain.add(insert)
        guard addStatus == errSecSuccess else { throw CredentialStoreError.keychain(addStatus) }
    }

    private func merge(
        _ profile: SyncedInstanceProfile,
        into profilesByID: inout [UUID: SyncedInstanceProfile]
    ) {
        if let existing = profilesByID[profile.localID], !profile.supersedes(existing) {
            return
        }
        profilesByID[profile.localID] = profile
    }

    private var serviceQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: true
        ]
    }

    private func profileQuery(account: String) -> [String: Any] {
        var query = serviceQuery
        query[kSecAttrAccount as String] = account
        return query
    }
}
