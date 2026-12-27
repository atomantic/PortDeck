import Foundation
import Security

extension CaptureDestination: Codable {}

/// The unsent Capture draft. The Daily Log date is deliberately not stored.
struct CaptureDraft: Codable, Equatable {
    let text: String
    let destination: CaptureDestination
    let usedDictation: Bool
    let sendInProgress: Bool
}

/// One device-only Keychain item, so unsent text survives iOS closing the app.
struct CaptureDraftStore {
    var client: any KeychainItemClient = SystemKeychainItemClient()
    var service = "net.shadowpuppet.PortDeck.capture-draft"
    var accessGroup: String? = Bundle.main.object(forInfoDictionaryKey: "PrivateKeychainAccessGroup") as? String

    func load() throws -> CaptureDraft? {
        var query = try baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, item) = client.copyMatching(query)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw CredentialStoreError.keychain(status) }
        // An unreadable item is not worth retrying; the next draft replaces it.
        return (item as? Data).flatMap { try? JSONDecoder().decode(CaptureDraft.self, from: $0) }
    }

    func save(_ draft: CaptureDraft) throws {
        let data = try JSONEncoder().encode(draft)
        let query = try baseQuery()
        let updateStatus = client.update(query, attributes: [kSecValueData as String: data])
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw CredentialStoreError.keychain(updateStatus) }
        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let addStatus = client.add(insert)
        guard addStatus == errSecSuccess else { throw CredentialStoreError.keychain(addStatus) }
    }

    func clear() throws {
        let status = client.delete(try baseQuery())
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.keychain(status)
        }
    }

    private func baseQuery() throws -> [String: Any] {
        guard let accessGroup, !accessGroup.isEmpty else {
            throw CredentialStoreError.missingAccessGroup
        }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "draft",
            kSecAttrSynchronizable as String: false
        ]
    }
}
