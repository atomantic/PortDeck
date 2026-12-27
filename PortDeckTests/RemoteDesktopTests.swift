import XCTest
@testable import PortDeck

final class RemoteDesktopTests: XCTestCase {
    func testTailcatViewerRequiresExplicitServerCapability() throws {
        let oldJSON = Data(#"{"supported":true,"configured":true,"available":true,"requiresPortOSAuth":false,"platform":"darwin","port":5900,"setupCommand":"npm run setup:remote-desktop"}"#.utf8)
        let old = try JSONDecoder().decode(RemoteDesktopStatus.self, from: oldJSON)
        XCTAssertTrue(old.canOpen(usingTailcat: false))
        XCTAssertFalse(old.canOpen(usingTailcat: true))
        var advertised = try JSONSerialization.jsonObject(with: oldJSON) as! [String: Any]
        advertised["tailcatIngressSupported"] = true
        let supported = try JSONDecoder().decode(RemoteDesktopStatus.self, from: JSONSerialization.data(withJSONObject: advertised))
        XCTAssertTrue(supported.canOpen(usingTailcat: true))
        advertised["available"] = false
        let unavailable = try JSONDecoder().decode(RemoteDesktopStatus.self, from: JSONSerialization.data(withJSONObject: advertised))
        XCTAssertFalse(unavailable.canOpen(usingTailcat: true))
    }

    func testUnsupportedHostNeverOpensEvenWhenOtherFlagsAllowIt() throws {
        let json = Data(#"{"supported":false,"configured":true,"available":true,"requiresPortOSAuth":false,"platform":"linux","port":5900,"setupCommand":"","tailcatIngressSupported":true}"#.utf8)
        let status = try JSONDecoder().decode(RemoteDesktopStatus.self, from: json)
        XCTAssertFalse(status.canOpen(usingTailcat: false))
        XCTAssertFalse(status.canOpen(usingTailcat: true))
    }

    func testViewerURLStaysOnConfiguredInstanceOrigin() throws {
        let session = RemoteDesktopSession(
            viewerPath: "/remote-desktop?token=example-token",
            expiresAt: "2030-01-01T00:00:00Z"
        )

        let url = try session.viewerURL(relativeTo: URL(string: "https://host-xxxx.example:5555")!)

        XCTAssertEqual(url.absoluteString, "https://host-xxxx.example:5555/remote-desktop?token=example-token")
    }

    func testViewerURLRejectsAnotherOrigin() {
        let session = RemoteDesktopSession(
            viewerPath: "https://attacker.example/remote-desktop?token=example-token",
            expiresAt: "2030-01-01T00:00:00Z"
        )

        XCTAssertThrowsError(try session.viewerURL(relativeTo: URL(string: "https://host-xxxx.example:5555")!))
    }

    func testFrameIsCoveredOutsideActiveForeground() {
        XCTAssertFalse(RemoteDesktopForegroundPolicy.coversFrame(in: .active))
        XCTAssertTrue(RemoteDesktopForegroundPolicy.coversFrame(in: .inactive))
        XCTAssertTrue(RemoteDesktopForegroundPolicy.coversFrame(in: .background))
    }

    func testOnlyTailcatSessionsDismissOnBackground() {
        XCTAssertTrue(RemoteDesktopForegroundPolicy.dismissesSession(in: .background, tunnelToken: "token"))
        XCTAssertFalse(RemoteDesktopForegroundPolicy.dismissesSession(in: .background, tunnelToken: nil))
        XCTAssertFalse(RemoteDesktopForegroundPolicy.dismissesSession(in: .inactive, tunnelToken: "token"))
        XCTAssertFalse(RemoteDesktopForegroundPolicy.dismissesSession(in: .active, tunnelToken: "token"))
    }
}
