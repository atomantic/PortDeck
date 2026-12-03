import Foundation
import Security

/// Device-only Keychain items for PortOS operator-session tokens. A token is a
/// bearer credential for one server: it is never synchronizable and never part
/// of `SyncedInstanceProfile`.
struct OperatorSessionKeychain: Sendable {
    static let defaultService = "net.shadowpuppet.PortDeck.portos-session"

    let client: any KeychainItemClient
    var service: String = Self.defaultService

    func token(for key: String) throws -> String? {
        var query = baseQuery(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        let (status, item) = client.copyMatching(query)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw CredentialStoreError.keychain(status) }
        guard let data = item as? Data, let token = String(data: data, encoding: .utf8) else {
            throw CredentialStoreError.invalidData
        }
        return token
    }

    func setToken(_ token: String, for key: String) throws {
        let data = Data(token.utf8)
        let query = baseQuery(key)
        let updateStatus = client.update(query, attributes: [kSecValueData as String: data])
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else { throw CredentialStoreError.keychain(updateStatus) }
        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = client.add(insert)
        guard addStatus == errSecSuccess else { throw CredentialStoreError.keychain(addStatus) }
    }

    func removeToken(for key: String) throws {
        let status = client.delete(baseQuery(key))
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.keychain(status)
        }
    }

    private func baseQuery(_ key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: false
        ]
    }
}

/// PortOS operator sessions, keyed by the profile's `baseURLString` (unique per
/// fleet entry). Persisting the token avoids opening a new 30-day server session
/// on every cold launch; without a Keychain the store is memory-only.
actor OperatorSessionStore {
    nonisolated let keychain: OperatorSessionKeychain?
    private var tokens: [String: String] = [:]
    private var logins: [String: PendingLogin] = [:]

    private struct PendingLogin {
        let id: UUID
        let task: Task<String, Error>
    }

    init(keychain: OperatorSessionKeychain? = nil) {
        self.keychain = keychain
    }

    /// The app's persistent store, backed by the device Keychain.
    static func deviceKeychain() -> OperatorSessionStore {
        OperatorSessionStore(keychain: OperatorSessionKeychain(client: SystemKeychainItemClient()))
    }

    func token(for key: String) -> String? {
        if let token = tokens[key] { return token }
        // An unreadable item only costs a fresh login; it must not block requests.
        guard let token = (try? keychain?.token(for: key)) ?? nil, !token.isEmpty else { return nil }
        tokens[key] = token
        return token
    }

    /// Runs `perform` at most once at a time per profile; concurrent callers share
    /// its result. A login superseded by `seed` or `remove` is never stored.
    func login(for key: String, using perform: @escaping @Sendable () async throws -> String) async throws -> String {
        if let pending = logins[key] { return try await pending.task.value }
        let pending = PendingLogin(id: UUID(), task: Task { try await perform() })
        logins[key] = pending
        defer { if logins[key]?.id == pending.id { logins[key] = nil } }
        let token = try await pending.task.value
        if logins[key]?.id == pending.id { store(token, for: key) }
        return token
    }

    /// Stores a session obtained by an explicit, validated login.
    func seed(_ token: String, for key: String) {
        logins[key] = nil
        store(token, for: key)
    }

    /// Drops `token` only while it is current, so a late 401 from an older
    /// session cannot discard a newer one.
    func invalidate(_ token: String, for key: String) {
        guard self.token(for: key) == token else { return }
        tokens[key] = nil
        try? keychain?.removeToken(for: key)
    }

    /// Forgets the profile's session and returns its token so it can be revoked.
    @discardableResult
    func remove(for key: String) -> String? {
        let token = self.token(for: key)
        logins[key] = nil
        tokens[key] = nil
        try? keychain?.removeToken(for: key)
        return token
    }

    /// Synchronous removal of the persisted token for secure-state cleanup paths
    /// that cannot await. Returns the token so it can still be revoked.
    nonisolated func removePersistedToken(for key: String) throws -> String? {
        guard let keychain else { return nil }
        let token = try? keychain.token(for: key)
        try keychain.removeToken(for: key)
        return token ?? nil
    }

    private func store(_ token: String, for key: String) {
        tokens[key] = token
        // Memory still carries the session for this launch if the Keychain refuses it.
        try? keychain?.setToken(token, for: key)
    }
}
