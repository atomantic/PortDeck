import Foundation
import Security
import os

/// Device-only Keychain items for PortOS operator-session tokens. A token is a
/// bearer credential for one server: it is never synchronizable and never part
/// of `SyncedInstanceProfile`.
struct OperatorSessionKeychain: Sendable {
    static let defaultService = "net.shadowpuppet.PortDeck.portos-session"

    let client: any KeychainItemClient
    var service: String = Self.defaultService
    var accessGroup: String? = Bundle.main.object(forInfoDictionaryKey: "PrivateKeychainAccessGroup") as? String

    func token(for key: String) throws -> String? {
        var query = try baseQuery(key)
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
        let query = try baseQuery(key)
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
        let status = client.delete(try baseQuery(key))
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CredentialStoreError.keychain(status)
        }
    }

    private func baseQuery(_ key: String) throws -> [String: Any] {
        guard let accessGroup, !accessGroup.isEmpty else {
            throw CredentialStoreError.missingAccessGroup
        }
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: accessGroup,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecAttrSynchronizable as String: false
        ]
    }
}

/// PortOS operator sessions, keyed by the profile's `baseURLString` (unique per
/// fleet entry). Persisting the token avoids opening a new 30-day server session
/// on every cold launch; without a Keychain the store is memory-only.
final class OperatorSessionStore: Sendable {
    // Fleet cleanup is synchronous. Serialize its Keychain deletion with the
    // cache and login commits so a late completion cannot restore the token.
    // No lock is held across an await.
    private let state: OSAllocatedUnfairLock<State>

    private struct PendingLogin: Sendable {
        let id: UUID
        let task: Task<String, Error>
    }

    private struct State: Sendable {
        let keychain: OperatorSessionKeychain?
        var tokens: [String: String] = [:]
        var logins: [String: PendingLogin] = [:]

        mutating func token(for key: String) -> String? {
            if let token = tokens[key] { return token }
            // An unreadable item only costs a fresh login.
            guard let token = try? keychain?.token(for: key), !token.isEmpty else { return nil }
            tokens[key] = token
            return token
        }

        mutating func store(_ token: String, for key: String) {
            tokens[key] = token
            // Memory still carries the session for this launch if the Keychain refuses it.
            try? keychain?.setToken(token, for: key)
        }

        mutating func remove(for key: String, requireDeletion: Bool) throws -> String? {
            let current = token(for: key)
            do {
                try keychain?.removeToken(for: key)
            } catch {
                if requireDeletion { throw error }
            }
            logins[key] = nil
            tokens[key] = nil
            return current
        }
    }

    init(keychain: OperatorSessionKeychain? = nil) {
        state = OSAllocatedUnfairLock(initialState: State(keychain: keychain))
    }

    /// The app's persistent store, backed by the device Keychain.
    static func deviceKeychain() -> OperatorSessionStore {
        OperatorSessionStore(keychain: OperatorSessionKeychain(client: SystemKeychainItemClient()))
    }

    func token(for key: String) async -> String? {
        state.withLock { $0.token(for: key) }
    }

    /// Runs `perform` at most once at a time per profile; concurrent callers share
    /// its result. A login superseded by `seed` or removal is never stored.
    func login(for key: String, using perform: @escaping @Sendable () async throws -> String) async throws -> String {
        let pending = state.withLock { state in
            if let pending = state.logins[key] { return pending }
            let pending = PendingLogin(id: UUID(), task: Task { try await perform() })
            state.logins[key] = pending
            return pending
        }
        let result = await pending.task.result
        state.withLock { state in
            guard state.logins[key]?.id == pending.id else { return }
            state.logins[key] = nil
            if case .success(let token) = result { state.store(token, for: key) }
        }
        return try result.get()
    }

    /// Stores a session obtained by an explicit, validated login.
    func seed(_ token: String, for key: String) async {
        state.withLock { state in
            state.logins[key] = nil
            state.store(token, for: key)
        }
    }

    /// A late 401 from an older session must not discard a newer one.
    func invalidate(_ token: String, for key: String) async {
        state.withLock { state in
            guard state.token(for: key) == token else { return }
            state.tokens[key] = nil
            try? state.keychain?.removeToken(for: key)
        }
    }

    /// Forgets the profile's session and returns its token so it can be revoked.
    @discardableResult
    func remove(for key: String) async -> String? {
        try? state.withLock { try $0.remove(for: key, requireDeletion: false) }
    }

    /// Fleet cleanup must also invalidate in-memory sessions and pending logins.
    /// If Keychain deletion fails, the caller can abort the profile change.
    func removePersistedToken(for key: String) throws -> String? {
        try state.withLock { try $0.remove(for: key, requireDeletion: true) }
    }

    /// Puts back a token taken by `removePersistedToken` when the profile is
    /// kept after all. A newer session or a pending login wins.
    func restorePersistedToken(_ token: String, for key: String) {
        state.withLock { state in
            guard state.logins[key] == nil, state.token(for: key) == nil else { return }
            state.store(token, for: key)
        }
    }
}
