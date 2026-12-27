import SwiftUI
import XCTest
@testable import PortDeck

final class FleetForegroundRefreshTests: XCTestCase {
    func testReturningFromBackgroundOnFleetRefreshesOnce() {
        var policy = FleetForegroundRefresh()
        XCTAssertFalse(policy.scenePhaseChanged(to: .background, isFleetSelected: true))
        XCTAssertTrue(policy.scenePhaseChanged(to: .active, isFleetSelected: true))
        XCTAssertFalse(policy.scenePhaseChanged(to: .active, isFleetSelected: true))
        XCTAssertFalse(policy.refreshPendingForFleet)
    }

    func testInactiveControlCenterDoesNotRefresh() {
        var policy = FleetForegroundRefresh()
        XCTAssertFalse(policy.scenePhaseChanged(to: .inactive, isFleetSelected: true))
        XCTAssertFalse(policy.scenePhaseChanged(to: .active, isFleetSelected: true))
        XCTAssertFalse(policy.scenePhaseChanged(to: .inactive, isFleetSelected: true))
        XCTAssertFalse(policy.scenePhaseChanged(to: .active, isFleetSelected: true))
    }

    func testInactiveBetweenBackgroundAndActiveStillRefreshes() {
        var policy = FleetForegroundRefresh()
        XCTAssertFalse(policy.scenePhaseChanged(to: .background, isFleetSelected: true))
        XCTAssertFalse(policy.scenePhaseChanged(to: .inactive, isFleetSelected: true))
        XCTAssertTrue(policy.scenePhaseChanged(to: .active, isFleetSelected: true))
    }

    func testLaunchActiveDoesNotRefresh() {
        var policy = FleetForegroundRefresh()
        XCTAssertFalse(policy.scenePhaseChanged(to: .active, isFleetSelected: true))
        XCTAssertFalse(policy.scenePhaseChanged(to: .active, isFleetSelected: false))
    }

    func testReturningOnAnotherTabDefersUntilFleetIsSelected() {
        var policy = FleetForegroundRefresh()
        XCTAssertFalse(policy.scenePhaseChanged(to: .background, isFleetSelected: false))
        XCTAssertFalse(policy.scenePhaseChanged(to: .active, isFleetSelected: false))
        XCTAssertTrue(policy.refreshPendingForFleet)

        XCTAssertFalse(policy.fleetSelectionChanged(isFleetSelected: false))
        XCTAssertTrue(policy.fleetSelectionChanged(isFleetSelected: true))
        XCTAssertFalse(policy.fleetSelectionChanged(isFleetSelected: true))
    }

    func testSelectingFleetWithoutPendingReturnDoesNotRefresh() {
        var policy = FleetForegroundRefresh()
        XCTAssertFalse(policy.fleetSelectionChanged(isFleetSelected: true))
    }
}
