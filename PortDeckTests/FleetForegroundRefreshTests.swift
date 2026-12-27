import SwiftUI
import XCTest
@testable import PortDeck

final class FleetForegroundRefreshTests: XCTestCase {
    func testReturningFromBackgroundOnFleetRefreshesOnce() {
        var policy = FleetForegroundRefresh()
        policy.scenePhaseChanged(to: .background)
        policy.scenePhaseChanged(to: .active)
        XCTAssertTrue(policy.takeRefreshIfFleetSelected(true))
        XCTAssertFalse(policy.takeRefreshIfFleetSelected(true))
    }

    func testInactiveControlCenterDoesNotRefresh() {
        var policy = FleetForegroundRefresh()
        policy.scenePhaseChanged(to: .inactive)
        policy.scenePhaseChanged(to: .active)
        XCTAssertFalse(policy.takeRefreshIfFleetSelected(true))
        policy.scenePhaseChanged(to: .inactive)
        policy.scenePhaseChanged(to: .active)
        XCTAssertFalse(policy.takeRefreshIfFleetSelected(true))
    }

    func testInactiveBetweenBackgroundAndActiveStillRefreshes() {
        var policy = FleetForegroundRefresh()
        policy.scenePhaseChanged(to: .background)
        policy.scenePhaseChanged(to: .inactive)
        policy.scenePhaseChanged(to: .active)
        XCTAssertTrue(policy.takeRefreshIfFleetSelected(true))
    }

    func testLaunchActiveDoesNotRefresh() {
        var policy = FleetForegroundRefresh()
        policy.scenePhaseChanged(to: .active)
        XCTAssertFalse(policy.takeRefreshIfFleetSelected(true))
        XCTAssertFalse(policy.takeRefreshIfFleetSelected(false))
    }

    func testReturningOnAnotherTabDefersUntilFleetIsSelected() {
        var policy = FleetForegroundRefresh()
        policy.scenePhaseChanged(to: .background)
        policy.scenePhaseChanged(to: .active)
        XCTAssertFalse(policy.takeRefreshIfFleetSelected(false))
        XCTAssertTrue(policy.refreshPending)
        XCTAssertTrue(policy.takeRefreshIfFleetSelected(true))
        XCTAssertFalse(policy.takeRefreshIfFleetSelected(true))
    }

    func testActivationBeforeSelectionInSameUpdateRefreshesOnce() {
        var policy = FleetForegroundRefresh()
        policy.scenePhaseChanged(to: .background)
        policy.scenePhaseChanged(to: .active)
        // Scene-phase callback runs first, then the tab-selection callback.
        XCTAssertTrue(policy.takeRefreshIfFleetSelected(true))
        XCTAssertFalse(policy.takeRefreshIfFleetSelected(true))
    }

    func testSelectionBeforeActivationInSameUpdateRefreshesOnce() {
        var policy = FleetForegroundRefresh()
        policy.scenePhaseChanged(to: .background)
        // Tab-selection callback runs before the activation callback.
        XCTAssertFalse(policy.takeRefreshIfFleetSelected(true))
        policy.scenePhaseChanged(to: .active)
        XCTAssertTrue(policy.takeRefreshIfFleetSelected(true))
        XCTAssertFalse(policy.takeRefreshIfFleetSelected(true))
    }

    func testSelectingFleetWithoutPendingReturnDoesNotRefresh() {
        var policy = FleetForegroundRefresh()
        XCTAssertFalse(policy.takeRefreshIfFleetSelected(true))
    }
}
