import Foundation
import Security

protocol CredentialStore: Sendable {
    func password(for instanceID: UUID) throws -> String?
    func setPassword(_ password: String, for instanceID: UUID) throws
    func removePassword(for instanceID: UUID) throws
    func migratePasswords(for instanceIDs: [UUID], toICloud: Bool) throws
    func discardDeviceFallback(for instanceID: UUID) throws
}

extension CredentialStore {
    // Single-namespace stores have no fallback copy.
    func discardDeviceFallback(for instanceID: UUID) throws {}
}

enum CredentialStoreError: LocalizedError {
    case keychain(OSStatus)
    case invalidData

    var errorDescription: String? {
        switch self {
        case .keychain(let status): "Keychain operation failed (\(status))."
        case .invalidData: "The saved secure data could not be read."
        }
    }
}

final class KeychainCredentialStore: CredentialStore, @unchecked Sendable {
    private let keychain: any KeychainItemClient
    private let service: String
    private let iCloudEnabled: @Sendable () -> Bool

    init(
        service: String = "net.shadowpuppet.PortDeck.portos-password",
        keychain: any KeychainItemClient = SystemKeychainItemClient(),
        iCloudEnabled: @escaping @Sendable () -> Bool = {
            UserDefaults.standard.bool(forKey: AppState.iCloudSyncKey)
        }
    ) {
        self.keychain = keychain
        self.service = service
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
            try removeBothCopies(for: instanceID)
        } else if keychain.copyMatching(baseQuery(instanceID, synchronizable: true)).status == errSecItemNotFound {
            try deletePassword(for: instanceID, synchronizable: false)
        } else {
            // Opted-in devices keep the iCloud copy. An empty device item stops
            // this one from falling back to it, possibly for a different host.
            try writePassword("", for: instanceID, synchronizable: false)
        }
    }

    func discardDeviceFallback(for instanceID: UUID) throws {
        try deletePassword(for: instanceID, synchronizable: false)
    }

    func migratePasswords(for instanceIDs: [UUID], toICloud: Bool) throws {
        for instanceID in instanceIDs {
            let sourceIsICloud = !toICloud
            let password = try readPassword(for: instanceID, synchronizable: sourceIsICloud)
                ?? readPassword(for: instanceID, synchronizable: toICloud)
            guard let password else { continue }
            if password.isEmpty {
                // Rejoining sync also carries a removal made while opted out.
                if toICloud { try removeBothCopies(for: instanceID) }
                continue
            }
            try writePassword(password, for: instanceID, synchronizable: toICloud)
            if toICloud { try deletePassword(for: instanceID, synchronizable: false) }
        }
    }

    private func readPassword(for instanceID: UUID, synchronizable: Bool) throws -> String? {
        var query = baseQuery(instanceID, synchronizable: synchronizable)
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
        let query = baseQuery(instanceID, synchronizable: synchronizable)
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

    /// Clears iCloud first so a failure cannot expose its copy again.
    private func removeBothCopies(for instanceID: UUID) throws {
        try deletePassword(for: instanceID, synchronizable: true)
        try deletePassword(for: instanceID, synchronizable: false)
    }

    private func deletePassword(for instanceID: UUID, synchronizable: Bool) throws {
        let status = keychain.delete(baseQuery(instanceID, synchronizable: synchronizable))
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.keychain(status)
        }
    }

    private func baseQuery(_ instanceID: UUID, synchronizable: Bool) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: instanceID.uuidString,
            kSecAttrSynchronizable as String: synchronizable
        ]
    }
}
