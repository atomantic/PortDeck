import Foundation

/// Captures the secure-state policy before removal, independently of model persistence.
enum FleetInstanceRemoval: Sendable {
    case directCredential(UUID, any CredentialStore)
    case devicePairing(UUID, TailcatTunnelPool, previous: TailcatConnection?)

    init(id: UUID, usesTailcat: Bool, credentials: any CredentialStore, tailcat: TailcatTunnelPool) throws {
        if usesTailcat {
            self = .devicePairing(id, tailcat, previous: try tailcat.store.connection(for: id))
        } else {
            self = .directCredential(id, credentials)
        }
    }

    /// Compensation becomes available only after secure removal succeeds.
    func removeSecureState() throws -> Compensation {
        switch self {
        case let .directCredential(id, credentials):
            try credentials.removePassword(for: id)
            // Direct passwords deliberately remain absent if model persistence fails.
            return .none
        case let .devicePairing(id, pool, previous):
            try pool.removeSavedConnection(for: id)
            guard let previous else { return .none }
            return .restorePairing(id, pool.store, previous)
        }
    }

    /// Revokes the removed profile's session without blocking the caller. A Tailcat
    /// session is only reachable through its tunnel, which closes after the attempt.
    @MainActor
    func revokeAfterPersistence(baseURL: URL?, token: String?, api: PortOSAPIClient) {
        switch self {
        case .directCredential:
            if let baseURL { api.revokeSession(baseURL: baseURL, token: token) }
        case let .devicePairing(id, pool, previous):
            let generation = pool.endPairing(for: id)
            Task {
                var logout: (@Sendable () async -> Void)?
                if let baseURL, let token {
                    logout = { await api.revokeSession(baseURL: baseURL, token: token)?.value }
                }
                await pool.retire(id, generation: generation, previous: previous, revoke: logout)
            }
        }
    }

    enum Compensation: Sendable {
        case none
        case restorePairing(UUID, any TailcatConnectionStoring, TailcatConnection)

        func restoreAfterPersistenceFailure() throws {
            guard case let .restorePairing(id, store, previous) = self else { return }
            do {
                // The device-only pairing contains its password as well.
                try store.setConnection(previous, for: id)
            } catch {
                // Restoration failure takes precedence over the original save error.
                throw TailcatError.pairingRestoreFailed
            }
        }
    }
}
