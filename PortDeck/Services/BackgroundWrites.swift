import UIKit

/// Counts the write requests in flight and holds a UIKit background task while
/// there are any, so leaving the app right after sending does not interrupt them.
@MainActor
final class BackgroundWrites {
    typealias Action = @MainActor () async -> Void
    /// Ends a background task.
    typealias Release = @MainActor () -> Void
    /// Starts a background task, or returns nil when iOS grants none.
    typealias Acquire = @MainActor @Sendable (_ expired: @escaping @MainActor () -> Void) -> Release?

    nonisolated static let shared = BackgroundWrites()

    private let acquire: Acquire
    private var running = 0
    private var runningActions = 0
    private var release: Release?
    private var idleAction: Action?

    nonisolated init(acquire: @escaping Acquire = BackgroundWrites.systemBackgroundTask) {
        self.acquire = acquire
    }

    func begin() {
        running += 1
        hold()
    }

    func end() {
        running -= 1
        if running == 0 { finish() }
    }

    /// Runs `action` once no write is running or background time has run out,
    /// which is at once when there is nothing to wait for. After the last write,
    /// the background task is held until `action` returns, so the app is not
    /// suspended first. A later call replaces an action that is still waiting.
    func runWhenIdle(_ action: @escaping Action) {
        idleAction = action
        // Writes can outlast an earlier background task. iOS may grant another.
        if running > 0 { hold() }
        if running == 0 || release == nil { finish() }
    }

    /// Drops an action that has not started, because the app is no longer in the background.
    func cancelIdleAction() {
        idleAction = nil
    }

    /// There is never more than one background task, so an expiration is always its own.
    private func hold() {
        guard release == nil else { return }
        release = acquire { [weak self] in self?.expire() }
    }

    /// iOS kills an app that keeps an expired task, so this ends it without waiting
    /// for the action. An app suspended before the action finishes completes it on return.
    private func expire() {
        if idleAction != nil { Task { await runIdleAction() } }
        endBackgroundTask()
    }

    private func finish() {
        if idleAction == nil {
            endBackgroundTaskIfIdle()
        } else {
            Task { await runIdleAction() }
        }
    }

    /// Reads the action only when it starts, so returning to the app can still drop it.
    private func runIdleAction() async {
        // A write that started since this was queued is waited for, while there is time.
        if running == 0 || release == nil, let action = idleAction {
            idleAction = nil
            runningActions += 1
            await action()
            runningActions -= 1
        }
        endBackgroundTaskIfIdle()
    }

    private func endBackgroundTaskIfIdle() {
        if running == 0 && runningActions == 0 { endBackgroundTask() }
    }

    private func endBackgroundTask() {
        release?()
        release = nil
    }

    @Sendable private static func systemBackgroundTask(expired: @escaping @MainActor () -> Void) -> Release? {
        let identifier = UIApplication.shared.beginBackgroundTask(withName: "PortOS write") {
            // UIKit calls expiration handlers on the main thread.
            MainActor.assumeIsolated { expired() }
        }
        guard identifier != .invalid else { return nil }
        return { UIApplication.shared.endBackgroundTask(identifier) }
    }
}
