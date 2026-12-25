import Foundation

/// Adds a federation peer and, when requested, makes the connection mutual.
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

    /// Throws only when the peer was not created. Connect failures are reported in `Outcome.mutualWarning`.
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

        do {
            let connected = try await api.connect(peerID: peer.id, baseURL: baseURL, password: password)
            // PortOS answers connect with HTTP 200 even when the peer cannot be reached.
            // The follow-up probe reports that as status "offline", so treat it as a failure.
            guard connected.status == "online" else {
                let reason = connected.authRequired == true
                    ? "The peer rejected the connection. Check its PortOS password."
                    : "The peer did not respond."
                return Outcome(peer: connected, mutualWarning: Self.warning(peerName: peer.name, reason: reason))
            }
            return Outcome(peer: connected, mutualWarning: nil)
        } catch {
            let reason = error.portOSDescription(instanceName: instanceName)
            return Outcome(peer: peer, mutualWarning: Self.warning(peerName: peer.name, reason: reason))
        }
    }

    private static func warning(peerName: String, reason: String) -> String {
        let sentence = reason.hasSuffix(".") ? reason : reason + "."
        return "Added \(peerName), but making the connection mutual failed. \(sentence) Use the peer menu to retry Make mutual."
    }
}
