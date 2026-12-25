import Foundation
import Security

protocol FleetSyncStore: Sendable {
    func loadProfiles() throws -> [SyncedInstanceProfile]
    func saveProfiles(_ profiles: [SyncedInstanceProfile]) throws
    func saveChanges(_ profiles: [SyncedInstanceProfile], comparedTo previous: [SyncedInstanceProfile]) throws
}

extension FleetSyncStore {
    func saveChanges(_ profiles: [SyncedInstanceProfile], comparedTo previous: [SyncedInstanceProfile]) throws {
        try saveProfiles(profiles)
    }
}

/// Stores one fleet profile per synchronizable Keychain item so edits to separate
/// instances on separate devices cannot overwrite the whole fleet as one blob.
final class ICloudFleetSyncStore: FleetSyncStore, @unchecked Sendable {
    private let keychain: any KeychainItemClient
    private let service: String
    private let accessGroup: String?
    private let legacyIndexAccount = "fleet-index-v1"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(
        service: String = "net.shadowpuppet.PortDeck.icloud-fleet",
        keychain: any KeychainItemClient = SystemKeychainItemClient(),
        accessGroup: String? = Bundle.main.object(forInfoDictionaryKey: "PrivateKeychainAccessGroup") as? String
    ) {
        self.keychain = keychain
        self.service = service
        self.accessGroup = accessGroup
        encoder.outputFormatting = .sortedKeys
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    func loadProfiles() throws -> [SyncedInstanceProfile] {
        // SecItemCopyMatching forbids returning all generic-password values
        // in one call. Enumerate account attributes, then read each item by key.
        var query = try serviceQuery()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        let (status, item) = keychain.copyMatching(query)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw CredentialStoreError.keychain(status) }

        let rawItems: [[String: Any]]
        if let matches = item as? [[String: Any]] {
            rawItems = matches
        } else if let match = item as? [String: Any] {
            rawItems = [match]
        } else {
            throw CredentialStoreError.invalidData
        }

        var profiles: [UUID: SyncedInstanceProfile] = [:]
        for item in rawItems {
            // An opt-out or profile change can supersede a long scan.
            try Task.checkCancellation()
            guard let account = item[kSecAttrAccount as String] as? String else {
                throw CredentialStoreError.invalidData
            }
            // Another device can remove an item after enumeration.
            guard let data = try read(account: account) else { continue }
            if account == legacyIndexAccount {
                for profile in try decoder.decode([SyncedInstanceProfile].self, from: data) {
                    merge(profile, into: &profiles)
                }
            } else {
                let profile = try decode(data, account: account)
                merge(profile, into: &profiles)
            }
        }
        return Array(profiles.values)
    }

    private func read(account: String) throws -> Data? {
        var query = try profileQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, item) = keychain.copyMatching(query)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw CredentialStoreError.keychain(status) }
        guard let data = item as? Data else { throw CredentialStoreError.invalidData }
        return data
    }

    private func decode(_ data: Data, account: String) throws -> SyncedInstanceProfile {
        guard let profile = try? decoder.decode(SyncedInstanceProfile.self, from: data),
              profile.localID == UUID(uuidString: account) else { throw CredentialStoreError.invalidData }
        return profile
    }

    func saveProfiles(_ profiles: [SyncedInstanceProfile]) throws {
        try saveChanges(profiles, comparedTo: [])
    }

    func saveChanges(_ profiles: [SyncedInstanceProfile], comparedTo previous: [SyncedInstanceProfile]) throws {
        let prior = Dictionary(uniqueKeysWithValues: previous.map { ($0.localID, $0) })
        let legacyData = try read(account: legacyIndexAccount)
        var unmigrated: [UUID: SyncedInstanceProfile] = [:]
        if let legacyData {
            for profile in try decoder.decode([SyncedInstanceProfile].self, from: legacyData) {
                merge(profile, into: &unmigrated)
            }
        }
        for profile in profiles {
            let id = profile.localID
            if unmigrated[id] == nil, prior[id] == profile { continue }
            if unmigrated[id]?.supersedes(profile) == true { continue }
            let account = id.uuidString
            let data = try encoder.encode(profile)
            // Recheck only items we intend to change. An intervening edit or
            // deletion must not be overwritten by an older local snapshot.
            if let existing = try read(account: account) {
                let current = try decode(existing, account: account)
                if current.supersedes(profile) || existing == data {
                    unmigrated[id] = nil
                    continue
                }
            }
            try save(data, account: account)
            unmigrated[id] = nil
        }
        guard legacyData != nil, unmigrated.isEmpty else { return }

        // Once every profile has its own item, the old all-fleet blob is redundant.
        let legacyDeleteStatus = keychain.delete(try profileQuery(account: legacyIndexAccount))
        guard legacyDeleteStatus == errSecSuccess || legacyDeleteStatus == errSecItemNotFound else {
            throw CredentialStoreError.keychain(legacyDeleteStatus)
        }
    }

    private func save(_ data: Data, account: String) throws {
        let query = try profileQuery(account: account)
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

    private func serviceQuery() throws -> [String: Any] {
        guard let accessGroup, !accessGroup.isEmpty else {
            throw CredentialStoreError.missingAccessGroup
        }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: true
        ]
    }

    private func profileQuery(account: String) throws -> [String: Any] {
        var query = try serviceQuery()
        query[kSecAttrAccount as String] = account
        return query
    }
}
