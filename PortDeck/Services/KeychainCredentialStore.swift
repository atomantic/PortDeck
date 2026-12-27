import Foundation
import Security

protocol CredentialStore: Sendable {
    func password(for instanceID: UUID) throws -> String?
    func setPassword(_ password: String, for instanceID: UUID) throws
    func removePassword(for instanceID: UUID) throws
    func migratePasswords(for instanceIDs: [UUID], toICloud: Bool) throws
    func discardDeviceFallback(for instanceID: UUID) throws
    /// Gives `newID` a device-only copy of `oldID`'s password if it has none.
    func adoptPassword(from oldID: UUID, to newID: UUID) throws
}

extension CredentialStore {
    // Single-namespace stores have no fallback copy.
    func discardDeviceFallback(for instanceID: UUID) throws {}
    func adoptPassword(from oldID: UUID, to newID: UUID) throws {}
}

enum CredentialStoreError: LocalizedError {
    case keychain(OSStatus)
    case invalidData
    case missingAccessGroup

    var errorDescription: String? {
        switch self {
        case .keychain(let status): "Keychain operation failed (\(status))."
        case .invalidData: "The saved secure data could not be read."
        case .missingAccessGroup: "Keychain access group is not configured."
        }
    }
}

final class KeychainCredentialStore: CredentialStore, @unchecked Sendable {
    private let keychain: any KeychainItemClient
    private let service: String
    private let accessGroup: String?
    private let iCloudEnabled: @Sendable () -> Bool

    init(
        service: String = "net.shadowpuppet.PortDeck.portos-password",
        keychain: any KeychainItemClient = SystemKeychainItemClient(),
        accessGroup: String? = Bundle.main.object(forInfoDictionaryKey: "PrivateKeychainAccessGroup") as? String,
        iCloudEnabled: @escaping @Sendable () -> Bool = {
            UserDefaults.standard.bool(forKey: AppState.iCloudSyncKey)
        }
    ) {
        self.keychain = keychain
        self.service = service
        self.accessGroup = accessGroup
        self.iCloudEnabled = iCloudEnabled
    }

    func password(for instanceID: UUID) throws -> String? {
        let preferred = iCloudEnabled()
        let password = try readPassword(for: instanceID, synchronizable: preferred)
            ?? readPassword(for: instanceID, synchronizable: !preferred)
        // An empty device item records a removal; see removePassword.
        return password?.isEmpty == true ? nil : password
    }

    func setPassword(_ password: String, for instanceID: UUID) throws {
        if password.isEmpty {
            try removePassword(for: instanceID)
            return
        }
        let sync = iCloudEnabled()
        try writePassword(password, for: instanceID, synchronizable: sync)
        if sync { try deletePassword(for: instanceID, synchronizable: false) }
    }

    func removePassword(for instanceID: UUID) throws {
        if iCloudEnabled() {
            try deletePassword(for: instanceID, synchronizable: false)
            try deletePassword(for: instanceID, synchronizable: true)
        } else {
            // Opted-in devices keep, or may later add, an iCloud copy. An empty
            // device item stops this one from using it, possibly for another host.
            try writePassword("", for: instanceID, synchronizable: false)
        }
    }

    func discardDeviceFallback(for instanceID: UUID) throws {
        try deletePassword(for: instanceID, synchronizable: false)
    }

    func adoptPassword(from oldID: UUID, to newID: UUID) throws {
        guard try password(for: newID) == nil, let password = try password(for: oldID) else { return }
        // Never synchronizable: an iCloud password still in transit must not be overwritten.
        try writePassword(password, for: newID, synchronizable: false)
    }

    func migratePasswords(for instanceIDs: [UUID], toICloud: Bool) throws {
        for instanceID in instanceIDs {
            let sourceIsICloud = !toICloud
            let password = try readPassword(for: instanceID, synchronizable: sourceIsICloud)
                ?? readPassword(for: instanceID, synchronizable: toICloud)
            guard let password else { continue }
            if password.isEmpty {
                // Rejoining sync carries a removal made while opted out. The marker
                // goes last so a failure cannot expose the iCloud copy again.
                if toICloud {
                    try deletePassword(for: instanceID, synchronizable: true)
                    try deletePassword(for: instanceID, synchronizable: false)
                }
                continue
            }
            try writePassword(password, for: instanceID, synchronizable: toICloud)
            if toICloud { try deletePassword(for: instanceID, synchronizable: false) }
        }
    }

    private func readPassword(for instanceID: UUID, synchronizable: Bool) throws -> String? {
        var query = try baseQuery(instanceID, synchronizable: synchronizable)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, item) = keychain.copyMatching(query)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw CredentialStoreError.keychain(status) }
        guard let data = item as? Data, let password = String(data: data, encoding: .utf8) else {
            throw CredentialStoreError.invalidData
        }
        return password
    }

    private func writePassword(_ password: String, for instanceID: UUID, synchronizable: Bool) throws {
        let data = Data(password.utf8)
        let query = try baseQuery(instanceID, synchronizable: synchronizable)
        let update = [kSecValueData as String: data]
        let updateStatus = keychain.update(query, attributes: update)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw CredentialStoreError.keychain(updateStatus) }

        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = synchronizable
            ? kSecAttrAccessibleAfterFirstUnlock
            : kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = keychain.add(insert)
        guard addStatus == errSecSuccess else { throw CredentialStoreError.keychain(addStatus) }
    }

    private func deletePassword(for instanceID: UUID, synchronizable: Bool) throws {
        let status = keychain.delete(try baseQuery(instanceID, synchronizable: synchronizable))
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.keychain(status)
        }
    }

    private func baseQuery(_ instanceID: UUID, synchronizable: Bool) throws -> [String: Any] {
        guard let accessGroup, !accessGroup.isEmpty else {
            throw CredentialStoreError.missingAccessGroup
        }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: service,
            kSecAttrAccount as String: instanceID.uuidString,
            kSecAttrSynchronizable as String: synchronizable
        ]
    }
}
