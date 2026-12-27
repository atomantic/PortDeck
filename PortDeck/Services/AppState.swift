import Foundation
import Observation
import SwiftData

enum AppTab: String, Hashable {
    case fleet
    case capture
    case tasks
    case actions
    case settings
}

enum CaptureDestination: String, CaseIterable, Identifiable {
    case brain = "Brain"
    case dailyLog = "Daily Log"

    var id: String { rawValue }
    var icon: String { self == .brain ? "brain.head.profile" : "book.pages" }
}

@MainActor
@Observable
final class AppState {
    var selectedTab: AppTab = .fleet
    var captureDestination: CaptureDestination = .brain
    private(set) var dailyLogCaptureDate = Date()
    /// True only while the user has picked a log date; otherwise the date follows today.
    private(set) var dailyLogCaptureDateIsUserChosen = false
    var postPracticeReminderDestination: PostPracticeReminderDestination?
    private(set) var dailyLogReminderEnabled: Bool
    private(set) var dailyLogReminderMinutes: Int
    private(set) var dailyLogReminderAuthorization: DailyLogReminderAuthorization = .unknown
    var selectedInstanceID: UUID? {
        didSet {
            if let selectedInstanceID {
                defaults.set(selectedInstanceID.uuidString, forKey: Self.selectedInstanceKey)
            } else {
                defaults.removeObject(forKey: Self.selectedInstanceKey)
            }
        }
    }

    let api: PortOSAPIClient
    let postPracticeRuns: PostPracticeRunStore
    let postPracticeReminder: PostPracticeReminderSettings
    let credentials: any CredentialStore
    let isOfflineDemo: Bool
    /// Demo and in-memory launches must not read or write drafts in the Keychain.
    var persistsDrafts: Bool { !isOfflineDemo && !ProcessInfo.processInfo.arguments.contains("-UseInMemoryStore") }
    let tailcat: TailcatTunnelPool
    private(set) var iCloudSyncEnabled: Bool
    private(set) var fleetSyncError: String?
    private let fleetSyncCoordinator: FleetSyncCoordinator
    @ObservationIgnored private var fleetSyncTask: Task<FleetSyncSummary, Error>?
    @ObservationIgnored private var fleetSyncCommitting = false
    @ObservationIgnored private var fleetMutationInProgress = false
    @ObservationIgnored private var fleetMutationWaiters: [CheckedContinuation<Void, Never>] = []
    private let dailyLogReminders: any DailyLogReminderScheduling
    @ObservationIgnored private var dailyLogReminderUpdateInProgress = false
    @ObservationIgnored private var dailyLogReminderUpdateWaiters: [CheckedContinuation<Void, Never>] = []
    private let saveFleetRemoval: (ModelContext) throws -> Void
    private let defaults: UserDefaults
    private static let selectedInstanceKey = "selectedPortOSInstanceID"
    private static let dailyLogReminderEnabledKey = "dailyLogReminderEnabled"
    private static let dailyLogReminderMinutesKey = "dailyLogReminderMinutes"
    private static let defaultDailyLogReminderMinutes = 22 * 60
    nonisolated static let iCloudSyncKey = "iCloudFleetAndPasswordSyncEnabled"

    init(
        api: PortOSAPIClient? = nil,
        credentials: (any CredentialStore)? = nil,
        fleetSyncStore: any FleetSyncStore = ICloudFleetSyncStore(),
        dailyLogReminders: (any DailyLogReminderScheduling)? = nil,
        defaults: UserDefaults = .standard,
        isOfflineDemo: Bool = false,
        postPracticeReminders: (any PostPracticeReminderScheduling)? = nil,
        tailcat: TailcatTunnelPool = .shared,
        saveFleetRemoval: @escaping (ModelContext) throws -> Void = { try $0.save() }
    ) {
        self.saveFleetRemoval = saveFleetRemoval
        self.tailcat = tailcat
        self.api = api ?? PortOSAPIClient(
            transport: TailcatRoutingTransport(pool: tailcat),
            sessions: .deviceKeychain()
        )
        self.credentials = credentials ?? TailcatAwareCredentialStore(tailcat: tailcat.store)
        self.defaults = defaults
        self.isOfflineDemo = isOfflineDemo
        let practiceDefaults = isOfflineDemo ? nil : defaults
        self.postPracticeRuns = PostPracticeRunStore(defaults: practiceDefaults)
        self.postPracticeReminder = PostPracticeReminderSettings(
            defaults: practiceDefaults, scheduler: postPracticeReminders
        )
        self.dailyLogReminders = dailyLogReminders ?? DailyLogReminderScheduler()
        iCloudSyncEnabled = defaults.bool(forKey: Self.iCloudSyncKey)
        dailyLogReminderEnabled = defaults.bool(forKey: Self.dailyLogReminderEnabledKey)
        dailyLogReminderMinutes = defaults.object(forKey: Self.dailyLogReminderMinutesKey) == nil
            ? Self.defaultDailyLogReminderMinutes
            : defaults.integer(forKey: Self.dailyLogReminderMinutesKey)
        fleetSyncCoordinator = FleetSyncCoordinator(
            store: fleetSyncStore,
            credentials: self.credentials,
            api: self.api
        )
        if let value = defaults.string(forKey: Self.selectedInstanceKey) {
            selectedInstanceID = UUID(uuidString: value)
        }
    }

    func select(_ instance: PortOSInstance) {
        selectedInstanceID = instance.localID
    }

    var dailyLogReminderTime: Date {
        Self.reminderTime(minutes: dailyLogReminderMinutes, on: Date())
    }

    static func reminderTime(minutes: Int, on date: Date, calendar: Calendar = .current) -> Date {
        // A skipped DST time must keep its hour/minute for the repeating trigger.
        calendar.date(
            bySettingHour: minutes / 60,
            minute: minutes % 60,
            second: 0,
            of: date,
            matchingPolicy: .strict
        ) ?? date
    }

    func setDailyLogReminderEnabled(_ enabled: Bool) async throws {
        await beginDailyLogReminderUpdate()
        defer { finishDailyLogReminderUpdate() }
        if enabled {
            try await scheduleDailyLogReminder(at: dailyLogReminderTime)
        } else {
            dailyLogReminders.removeDailyReminder()
        }
        dailyLogReminderEnabled = enabled
        defaults.set(enabled, forKey: Self.dailyLogReminderEnabledKey)
    }

    func setDailyLogReminderTime(_ time: Date) async throws {
        await beginDailyLogReminderUpdate()
        defer { finishDailyLogReminderUpdate() }
        let components = Calendar.current.dateComponents([.hour, .minute], from: time)
        if dailyLogReminderEnabled {
            try await scheduleDailyLogReminder(at: time)
        }
        dailyLogReminderMinutes = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        defaults.set(dailyLogReminderMinutes, forKey: Self.dailyLogReminderMinutesKey)
    }

    private func scheduleDailyLogReminder(at time: Date) async throws {
        do {
            try await dailyLogReminders.scheduleDailyReminder(at: time)
            dailyLogReminderAuthorization = .allowed
        } catch {
            dailyLogReminderAuthorization = await dailyLogReminders.authorizationStatus()
            throw error
        }
    }

    private func beginDailyLogReminderUpdate() async {
        if dailyLogReminderUpdateInProgress {
            await withCheckedContinuation { dailyLogReminderUpdateWaiters.append($0) }
        } else {
            dailyLogReminderUpdateInProgress = true
        }
    }

    private func finishDailyLogReminderUpdate() {
        if dailyLogReminderUpdateWaiters.isEmpty {
            dailyLogReminderUpdateInProgress = false
        } else {
            dailyLogReminderUpdateWaiters.removeFirst().resume()
        }
    }

    func refreshDailyLogReminderAuthorization() async {
        dailyLogReminderAuthorization = await dailyLogReminders.authorizationStatus()
    }

    func openPostPractice(_ destination: PostPracticeReminderDestination) {
        guard !isOfflineDemo else { return }
        selectedTab = .fleet
        postPracticeReminderDestination = destination
    }

    func chooseDailyLogCaptureDate(_ date: Date) {
        dailyLogCaptureDate = date
        dailyLogCaptureDateIsUserChosen = true
    }

    /// Moves an untouched Daily Log date to today. Call on activation and at day change.
    func followTodayForDailyLogCapture(now: Date = Date(), calendar: Calendar = .current) {
        guard !dailyLogCaptureDateIsUserChosen,
              !calendar.isDate(dailyLogCaptureDate, inSameDayAs: now) else { return }
        dailyLogCaptureDate = now
    }

    /// A successful send ends the user's date choice; the date follows today again.
    func dailyLogEntrySent(now: Date = Date()) {
        dailyLogCaptureDateIsUserChosen = false
        dailyLogCaptureDate = now
    }

    func openDailyLogCapture(now: Date = Date()) {
        dailyLogCaptureDateIsUserChosen = false
        dailyLogCaptureDate = now
        captureDestination = .dailyLog
        selectedTab = .capture
    }

    func setICloudSyncEnabled(_ enabled: Bool, modelContext: ModelContext) async throws -> FleetSyncSummary {
        if enabled { return try await synchronizeFleet(modelContext: modelContext, optingIn: true) }

        await beginFleetMutation()
        defer { finishFleetMutation() }
        guard iCloudSyncEnabled else { return .noChanges }
        let instances = try modelContext.fetch(FetchDescriptor<PortOSInstance>())
        let ids = instances.filter { !$0.usesTailcat }.map(\.localID)
        try await fleetSyncCoordinator.worker.retainLocalPasswords(for: ids)
        iCloudSyncEnabled = false
        defaults.set(false, forKey: Self.iCloudSyncKey)
        fleetSyncError = nil
        return .noChanges
    }

    /// Automatic and manual callers share one job. Cancelling a view's task
    /// must not cancel a sync another caller is waiting for.
    func synchronizeFleet(modelContext: ModelContext, optingIn: Bool = false) async throws -> FleetSyncSummary {
        while fleetMutationInProgress {
            await withCheckedContinuation { fleetMutationWaiters.append($0) }
        }
        if let fleetSyncTask { return try await fleetSyncTask.value }
        guard iCloudSyncEnabled || optingIn else { return .noChanges }
        let enabling = !iCloudSyncEnabled
        if enabling {
            iCloudSyncEnabled = true
            defaults.set(true, forKey: Self.iCloudSyncKey)
        }
        let task = Task { @MainActor in
            defer {
                fleetSyncCommitting = false
                fleetSyncTask = nil
            }
            do {
                let result = try await fleetSyncCoordinator.synchronize(
                    modelContext: modelContext, optingIn: enabling,
                    unsentResultIDs: { Set(postPracticeRuns.pending.keys) },
                    willCommit: { fleetSyncCommitting = true },
                    didReplace: { await follow($0) }
                )
                try reconcileSelectedInstance(modelContext: modelContext)
                fleetSyncError = nil
                return result
            } catch {
                if enabling {
                    fleetSyncError = nil
                    iCloudSyncEnabled = false
                    defaults.set(false, forKey: Self.iCloudSyncKey)
                } else if !(error is CancellationError) {
                    fleetSyncError = "iCloud fleet sync failed: \(error.localizedDescription)"
                }
                throw error
            }
        }
        fleetSyncTask = task
        return try await task.value
    }

    /// A failed background sync must not turn a successful local edit into a
    /// failed save. Fleet shows the error independently of server reachability.
    func syncFleetIfEnabled(modelContext: ModelContext) async {
        _ = try? await synchronizeFleet(modelContext: modelContext)
    }

    /// Supersede a pending scan before touching credentials. Wait for any
    /// synchronous Keychain call already in progress before starting the edit.
    private func beginFleetMutation() async {
        while fleetMutationInProgress {
            await withCheckedContinuation { fleetMutationWaiters.append($0) }
        }
        fleetMutationInProgress = true
        if let fleetSyncTask {
            // After the first credential change, finish applying the
            // matching SwiftData changes before an edit or opt-out.
            if !fleetSyncCommitting { fleetSyncTask.cancel() }
            _ = await fleetSyncTask.result
        }
    }

    private func finishFleetMutation() {
        fleetMutationInProgress = false
        let waiters = fleetMutationWaiters
        fleetMutationWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func saveFleetProfile(
        _ instance: PortOSInstance, password: String?, modelContext: ModelContext,
        inserting: Bool = false, apply: () -> Void = {}
    ) async throws {
        await beginFleetMutation()
        defer { finishFleetMutation() }
        if inserting {
            if let password { try await fleetSyncCoordinator.worker.savePassword(password, for: instance.localID) }
            modelContext.insert(instance)
        } else {
            guard !instance.isDeleted, instance.modelContext === modelContext else { throw FleetSyncError.fleetChanged }
            try await fleetSyncCoordinator.worker.savePassword(password, for: instance.localID)
        }
        apply()
        try modelContext.save()
    }

    /// Sync-disabled removal is local-only; enabling sync later can import a remote copy.
    func removeFleetInstance(_ instance: PortOSInstance, modelContext: ModelContext) async throws {
        await beginFleetMutation()
        defer { finishFleetMutation() }
        guard !instance.isDeleted, instance.modelContext === modelContext else { throw FleetSyncError.fleetChanged }
        // Persist existing edits first so rollback below only undoes this deletion.
        try modelContext.save()
        let route = instance.route
        let revision = instance.syncUpdatedAt
        let sessionURL = instance.baseURL
        if iCloudSyncEnabled { try await fleetSyncCoordinator.recordDeletion(instance) }
        let (secureRemoval, compensation, revokedSession) = try await fleetSyncCoordinator.worker.removeSecureState(
            id: route.id, endpoint: route.endpoint, usesTailcat: instance.usesTailcat, tailcat: tailcat
        )
        do {
            guard !instance.isDeleted, instance.modelContext === modelContext,
                  instance.route == route, instance.syncUpdatedAt == revision else { throw FleetSyncError.fleetChanged }
            let remaining = try modelContext.fetch(FetchDescriptor<PortOSInstance>()).filter { $0.localID != route.id }
            modelContext.delete(instance)
            do {
                try saveFleetRemoval(modelContext)
            } catch {
                modelContext.rollback()
                throw error
            }
            postPracticeReminder.reconcile(with: remaining)
            postPracticeRuns.reconcile(with: remaining)
            if !remaining.contains(where: { $0.localID == selectedInstanceID }) {
                selectedInstanceID = remaining.first?.localID
            }
        } catch {
            await fleetSyncCoordinator.worker.restoreSession(revokedSession, for: route.endpoint)
            try await fleetSyncCoordinator.worker.restore(compensation)
            throw error
        }
        secureRemoval.revokeAfterPersistence(baseURL: sessionURL, token: revokedSession, api: api)
    }

    /// Keeps the selection and reminder on a server whose local profile sync replaced.
    private func follow(_ replacements: [UUID: PortOSInstance]) async {
        if let selectedInstanceID, let replacement = replacements[selectedInstanceID] {
            select(replacement)
        }
        await postPracticeReminder.move(replacements.mapValues {
            PostPracticeReminderDestination(profileID: $0.localID, profileName: $0.displayName)
        })
    }

    private func reconcileSelectedInstance(modelContext: ModelContext) throws {
        let instances = try modelContext.fetch(FetchDescriptor<PortOSInstance>())
        postPracticeReminder.reconcile(with: instances)
        postPracticeRuns.reconcile(with: instances)
        guard let selectedInstanceID else {
            self.selectedInstanceID = instances.first?.localID
            return
        }
        if !instances.contains(where: { $0.localID == selectedInstanceID }) {
            self.selectedInstanceID = instances.first?.localID
        }
    }

    func handle(url: URL) {
        let destination = url.host ?? url.pathComponents.dropFirst().first
        switch destination {
        case "capture":
            if url.pathComponents.contains("daily-log") {
                openDailyLogCapture()
            }
            selectedTab = .capture
        case "tasks": selectedTab = .tasks
        case "actions": selectedTab = .actions
        case "settings": selectedTab = .settings
        default: selectedTab = .fleet
        }
    }
}
