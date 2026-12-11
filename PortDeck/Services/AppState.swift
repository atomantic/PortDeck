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
    var dailyLogCaptureDate = Date()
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
    let credentials: any CredentialStore
    let isOfflineDemo: Bool
    let tailcat: TailcatTunnelPool
    private(set) var iCloudSyncEnabled: Bool
    private(set) var fleetSyncError: String?
    private let fleetSyncCoordinator: FleetSyncCoordinator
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

    func openDailyLogCapture() {
        dailyLogCaptureDate = Date()
        captureDestination = .dailyLog
        selectedTab = .capture
    }

    func setICloudSyncEnabled(_ enabled: Bool, modelContext: ModelContext) throws -> FleetSyncSummary {
        if enabled == iCloudSyncEnabled { return try synchronizeFleet(modelContext: modelContext) }
        if !enabled {
            let instances = try modelContext.fetch(FetchDescriptor<PortOSInstance>())
            try credentials.migratePasswords(for: instances.filter { !$0.usesTailcat }.map(\.localID), toICloud: false)
        }
        iCloudSyncEnabled = enabled
        defaults.set(enabled, forKey: Self.iCloudSyncKey)
        guard enabled else {
            fleetSyncError = nil
            return .noChanges
        }

        do {
            return try synchronizeFleet(modelContext: modelContext, optingIn: true)
        } catch {
            fleetSyncError = nil
            iCloudSyncEnabled = false
            defaults.set(false, forKey: Self.iCloudSyncKey)
            throw error
        }
    }

    func synchronizeFleet(modelContext: ModelContext, optingIn: Bool = false) throws -> FleetSyncSummary {
        guard iCloudSyncEnabled else { return .noChanges }
        do {
            let result = try fleetSyncCoordinator.synchronize(modelContext: modelContext, optingIn: optingIn)
            try reconcileSelectedInstance(modelContext: modelContext)
            fleetSyncError = nil
            return result
        } catch {
            fleetSyncError = "iCloud fleet sync failed: \(error.localizedDescription)"
            throw error
        }
    }

    /// A failed background sync must not turn a successful local edit into a
    /// failed save. Fleet shows the error independently of server reachability.
    func syncFleetIfEnabled(modelContext: ModelContext) {
        _ = try? synchronizeFleet(modelContext: modelContext)
    }

    func recordFleetDeletion(_ instance: PortOSInstance) throws {
        guard iCloudSyncEnabled else { return }
        try fleetSyncCoordinator.recordDeletion(instance)
    }

    /// Sync-disabled removal is local-only; enabling sync later can import a remote copy.
    func removeFleetInstance(_ instance: PortOSInstance, modelContext: ModelContext) throws {
        // Persist existing edits first so rollback below only undoes this deletion.
        try modelContext.save()
        let remaining = try modelContext.fetch(FetchDescriptor<PortOSInstance>())
            .filter { $0.localID != instance.localID }
        try recordFleetDeletion(instance)
        let secureRemoval = try FleetInstanceRemoval(instance: instance, credentials: credentials, tailcat: tailcat)
        let sessionURL = instance.baseURL
        var compensation = FleetInstanceRemoval.Compensation.none
        var revokedSession: String?
        do {
            compensation = try secureRemoval.removeSecureState()
            // Like a direct password, the session stays removed if persistence fails;
            // the profile would simply log in again on its next request.
            revokedSession = try api.sessions.removePersistedToken(for: instance.baseURLString)
            modelContext.delete(instance)
            try saveFleetRemoval(modelContext)
        } catch {
            modelContext.rollback()
            try compensation.restoreAfterPersistenceFailure()
            throw error
        }
        if !remaining.contains(where: { $0.localID == selectedInstanceID }) {
            selectedInstanceID = remaining.first?.localID
        }
        if let sessionURL {
            api.revokeSession(baseURL: sessionURL, token: revokedSession)
        }
        secureRemoval.disconnectAfterPersistence()
    }

    private func reconcileSelectedInstance(modelContext: ModelContext) throws {
        let instances = try modelContext.fetch(FetchDescriptor<PortOSInstance>())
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
