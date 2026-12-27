import Foundation
import XCTest
@testable import PortDeck

final class FederationPanelStateTests: XCTestCase {
    func testUnloadedTopologyWithNoRefreshIsUnavailableNotEmpty() {
        let state = FederationPanelState(topology: nil, isRefreshing: false)

        XCTAssertEqual(state, .unavailable)
    }

    func testUnloadedTopologyWhileRefreshingIsLoading() {
        let state = FederationPanelState(topology: nil, isRefreshing: true)

        XCTAssertEqual(state, .loading)
    }

    func testLoadedTopologyWithNoPeersIsEmpty() throws {
        let topology = try decodeTopology(peers: "[]")

        XCTAssertEqual(FederationPanelState(topology: topology, isRefreshing: false), .empty)
    }

    func testLoadedTopologyWithPeersListsThem() throws {
        let topology = try decodeTopology(peers: #"[{"id":"peer-1","name":"Studio","address":"100.64.0.2","port":5555,"status":"online","enabled":true}]"#)

        guard case .peers(let peers) = FederationPanelState(topology: topology, isRefreshing: false) else {
            return XCTFail("Expected loaded peers")
        }
        XCTAssertEqual(peers.map(\.id), ["peer-1"])
    }

    private func decodeTopology(peers: String) throws -> PortOSTopology {
        try JSONDecoder().decode(PortOSTopology.self, from: Data(#"{"self":null,"peers":\#(peers)}"#.utf8))
    }
}
