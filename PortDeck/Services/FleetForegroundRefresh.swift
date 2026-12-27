import SwiftUI

/// Decides when Fleet refreshes after the app comes back from the background.
///
/// Launch is handled by FleetView's `.task`, so the first `.active` phase never
/// refreshes here. `.inactive` (Control Center, app switcher) is ignored, and a
/// return while another tab is selected waits until Fleet is selected again.
struct FleetForegroundRefresh: Equatable {
    private(set) var wasBackgrounded = false
    private(set) var refreshPendingForFleet = false

    /// Returns `true` when Fleet should sync and refresh now.
    mutating func scenePhaseChanged(to phase: ScenePhase, isFleetSelected: Bool) -> Bool {
        switch phase {
        case .background:
            wasBackgrounded = true
            return false
        case .inactive:
            return false
        case .active:
            guard wasBackgrounded else { return false }
            wasBackgrounded = false
            if isFleetSelected { return true }
            refreshPendingForFleet = true
            return false
        @unknown default:
            return false
        }
    }

    /// Returns `true` when Fleet becomes selected while a return refresh is waiting.
    mutating func fleetSelectionChanged(isFleetSelected: Bool) -> Bool {
        guard isFleetSelected, refreshPendingForFleet else { return false }
        refreshPendingForFleet = false
        return true
    }
}
