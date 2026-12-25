import Foundation

/// Adds a federation peer and makes peers mutual, reporting connect failures as warning text.
///
/// Creating the peer is the commit point. Once it exists on PortOS, a failed
/// mutual connect is returned as a warning instead of thrown, so the caller can
/// dismiss and the same peer is never submitted twice.
struct FederationPeerSetup: Sendable {
    struct PeerRequest: Equatable, Sendable {
        let address: String
        let host: String
        let port: Int
        let name: String
        let peerPassword: String
    }

    struct Outcome: Equatable, Sendable {
        let peer: FederationPeer
        /// Set when the peer was created but the mutual connection did not come up.
        let mutualWarning: String?
    }

    let api: PortOSAPIClient

    /// Throws when PortOS did not confirm the new peer. A connect failure never throws.
    func add(
        _ request: PeerRequest,
        makeMutual: Bool,
        baseURL: URL,
        password: String?,
        instanceName: String
    ) async throws -> Outcome {
        let peer = try await api.addPeer(
            address: request.address,
            host: request.host,
            port: request.port,
            name: request.name,
            peerPassword: request.peerPassword,
            baseURL: baseURL,
            password: password
        )
        guard makeMutual else { return Outcome(peer: peer, mutualWarning: nil) }
        let reason = await connectFailure(peer: peer, baseURL: baseURL, password: password, instanceName: instanceName)
        return Outcome(
            peer: peer,
            mutualWarning: reason.map { Self.warning(peerName: peer.name, reason: $0, justAdded: true) }
        )
    }

    /// Retries making an existing peer mutual. Returns the warning to show, or nil when the peer is online.
    func retryMutual(peer: FederationPeer, baseURL: URL, password: String?, instanceName: String) async -> String? {
        let reason = await connectFailure(peer: peer, baseURL: baseURL, password: password, instanceName: instanceName)
        return reason.map { Self.warning(peerName: peer.name, reason: $0, justAdded: false) }
    }

    /// Returns why the mutual connection failed, or nil when the peer answered online.
    private func connectFailure(peer: FederationPeer, baseURL: URL, password: String?, instanceName: String) async -> String? {
        do {
            let connected = try await api.connect(peerID: peer.id, baseURL: baseURL, password: password)
            // PortOS answers connect with HTTP 200 even when the peer cannot be reached.
            // The follow-up probe reports that as status "offline", so treat it as a failure.
            guard connected.status == "online" else {
                return connected.authRequired == true
                    ? "The peer rejected the connection. Check its PortOS password."
                    : "The peer did not respond."
            }
            return nil
        } catch {
            return error.portOSDescription(instanceName: instanceName)
        }
    }

    private static func warning(peerName: String, reason: String, justAdded: Bool) -> String {
        let sentence = reason.hasSuffix(".") ? reason : reason + "."
        let lead = justAdded
            ? "Added \(peerName), but making the connection mutual failed."
            : "Making \(peerName) mutual failed."
        return "\(lead) \(sentence) Use the peer menu to retry Make mutual."
    }
}
