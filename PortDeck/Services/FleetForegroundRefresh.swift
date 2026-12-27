import SwiftUI

/// Decides when Fleet refreshes after the app comes back from the background.
///
/// Launch is handled by FleetView's `.task`, so the first `.active` phase never
/// requests a refresh here. `.inactive` (Control Center, app switcher) is ignored.
/// A return while another tab is selected stays pending until Fleet is selected.
/// The pending flag is consumed once, so both change callbacks can ask safely.
struct FleetForegroundRefresh: Equatable {
    private(set) var wasBackgrounded = false
    private(set) var refreshPending = false

    mutating func scenePhaseChanged(to phase: ScenePhase) {
        switch phase {
        case .background:
            wasBackgrounded = true
        case .inactive:
            break
        case .active:
            guard wasBackgrounded else { return }
            wasBackgrounded = false
            refreshPending = true
        @unknown default:
            break
        }
    }

    /// Returns `true` once per pending return, and only while Fleet is selected.
    mutating func takeRefreshIfFleetSelected(_ isFleetSelected: Bool) -> Bool {
        guard isFleetSelected, refreshPending else { return false }
        refreshPending = false
        return true
    }
}
