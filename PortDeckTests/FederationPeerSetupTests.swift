import Foundation
import XCTest
@testable import PortDeck

final class FederationPeerSetupTests: XCTestCase {
    private let baseURL = URL(string: "http://100.64.0.1:5555")!
    private let peerRequest = FederationPeerSetup.PeerRequest(
        address: "100.64.0.2",
        host: "",
        port: 5555,
        name: "Studio",
        peerPassword: ""
    )

    func testBothRequestsSucceedWithoutWarning() async throws {
        let transport = PeerTransport(add: .ok(peerJSON(status: "offline")), connect: .ok(peerJSON(status: "online")))
        let result = try await setup(transport).add(peerRequest, makeMutual: true, baseURL: baseURL, password: nil, instanceName: "Mac")

        XCTAssertNil(result.mutualWarning)
        let addCount = await transport.addCount
        let connectCount = await transport.connectCount
        XCTAssertEqual(addCount, 1)
        XCTAssertEqual(connectCount, 1)
    }

    func testMutualOffSkipsConnect() async throws {
        let transport = PeerTransport(add: .ok(peerJSON(status: "offline")))
        let result = try await setup(transport).add(peerRequest, makeMutual: false, baseURL: baseURL, password: nil, instanceName: "Mac")

        XCTAssertNil(result.mutualWarning)
        let connectCount = await transport.connectCount
        XCTAssertEqual(connectCount, 0)
    }

    func testConnectErrorKeepsPeerAndReturnsWarning() async throws {
        let transport = PeerTransport(add: .ok(peerJSON(status: "offline")), connect: .init(status: 502, body: #"{"error":"Bad gateway"}"#))
        let result = try await setup(transport).add(peerRequest, makeMutual: true, baseURL: baseURL, password: nil, instanceName: "Mac")

        XCTAssertEqual(result.peer.name, "Studio")
        let warning = try XCTUnwrap(result.mutualWarning)
        XCTAssertTrue(warning.hasPrefix("Added Studio, but making the connection mutual failed."), warning)
        XCTAssertTrue(warning.contains("Bad gateway"), warning)
        XCTAssertTrue(warning.hasSuffix("Use the peer menu to retry Make mutual."), warning)
    }

    func testOfflineConnectResponseIsTreatedAsFailure() async throws {
        // connect answers 200 when the peer is unreachable; the probe leaves it offline.
        let transport = PeerTransport(add: .ok(peerJSON(status: "offline")), connect: .ok(peerJSON(status: "offline")))
        let result = try await setup(transport).add(peerRequest, makeMutual: true, baseURL: baseURL, password: nil, instanceName: "Mac")

        XCTAssertEqual(result.mutualWarning, "Added Studio, but making the connection mutual failed. The peer did not respond. Use the peer menu to retry Make mutual.")
    }

    func testRetryOnlineReturnsNoWarning() async throws {
        let transport = PeerTransport(add: .ok(peerJSON(status: "offline")), connect: .ok(peerJSON(status: "online")))
        let peer = try await addedPeer(transport)
        let warning = await setup(transport).retryMutual(peer: peer, baseURL: baseURL, password: nil, instanceName: "Mac")

        XCTAssertNil(warning)
    }

    func testRetryOfflineReplacesWithLatestReason() async throws {
        let transport = PeerTransport(add: .ok(peerJSON(status: "offline")), connect: .ok(peerJSON(status: "offline", authRequired: true)))
        let peer = try await addedPeer(transport)
        let warning = await setup(transport).retryMutual(peer: peer, baseURL: baseURL, password: nil, instanceName: "Mac")

        XCTAssertEqual(warning, "Making Studio mutual failed. The peer rejected the connection. Check its PortOS password. Use the peer menu to retry Make mutual.")
    }

    func testRetryThrowReturnsWarningInsteadOfThrowing() async throws {
        let transport = PeerTransport(add: .ok(peerJSON(status: "offline")), connect: .init(status: 502, body: #"{"error":"Bad gateway"}"#))
        let peer = try await addedPeer(transport)
        let warning = await setup(transport).retryMutual(peer: peer, baseURL: baseURL, password: nil, instanceName: "Mac")

        XCTAssertTrue(warning?.hasPrefix("Making Studio mutual failed.") == true, warning ?? "nil")
        XCTAssertTrue(warning?.contains("Bad gateway") == true, warning ?? "nil")
    }

    func testAuthRequiredConnectResponseNamesThePassword() async throws {
        let transport = PeerTransport(add: .ok(peerJSON(status: "offline")), connect: .ok(peerJSON(status: "offline", authRequired: true)))
        let result = try await setup(transport).add(peerRequest, makeMutual: true, baseURL: baseURL, password: nil, instanceName: "Mac")

        XCTAssertTrue(result.mutualWarning?.contains("Check its PortOS password.") == true, result.mutualWarning ?? "nil")
    }

    func testAddFailureThrowsAndNeverConnects() async throws {
        let transport = PeerTransport(add: .init(status: 400, body: #"{"error":"Invalid address"}"#))

        do {
            _ = try await setup(transport).add(peerRequest, makeMutual: true, baseURL: baseURL, password: nil, instanceName: "Mac")
            XCTFail("Expected addPeer failure to throw")
        } catch {
            XCTAssertNotNil(error as? PortOSAPIError)
        }
        let addCount = await transport.addCount
        let connectCount = await transport.connectCount
        XCTAssertEqual(addCount, 1)
        XCTAssertEqual(connectCount, 0)
    }

    private func setup(_ transport: PeerTransport) -> FederationPeerSetup {
        FederationPeerSetup(api: PortOSAPIClient(transport: transport))
    }

    private func addedPeer(_ transport: PeerTransport) async throws -> FederationPeer {
        try await setup(transport).add(peerRequest, makeMutual: false, baseURL: baseURL, password: nil, instanceName: "Mac").peer
    }

    private func peerJSON(status: String, authRequired: Bool = false) -> String {
        #"{"id":"peer-1","name":"Studio","address":"100.64.0.2","port":5555,"status":"\#(status)","enabled":true,"authRequired":\#(authRequired)}"#
    }
}

private actor PeerTransport: HTTPTransport {
    struct Reply {
        let status: Int
        let body: String

        static func ok(_ body: String) -> Reply { Reply(status: 200, body: body) }
    }

    private let addReply: Reply
    private let connectReply: Reply
    private(set) var addCount = 0
    private(set) var connectCount = 0

    init(add: Reply, connect: Reply = .ok("{}")) {
        addReply = add
        connectReply = connect
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let path = request.url?.path ?? ""
        let reply: Reply
        if path.hasSuffix("/connect") {
            connectCount += 1
            reply = connectReply
        } else if path == "/api/instances/peers" {
            addCount += 1
            reply = addReply
        } else {
            XCTFail("Unexpected request path \(path)")
            reply = Reply(status: 404, body: "{}")
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: reply.status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        return (Data(reply.body.utf8), response)
    }
}
