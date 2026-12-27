import Foundation
import Observation
import UserNotifications

struct PostPracticeReminderDestination: Identifiable, Codable, Equatable {
    let profileID: UUID
    let profileName: String

    var id: UUID { profileID }
}

@MainActor
protocol PostPracticeReminderScheduling {
    func schedule(destination: PostPracticeReminderDestination, minutes: Int) async throws
    func remove()
}

struct PostPracticeReminderScheduler: PostPracticeReminderScheduling {
    nonisolated static let identifier = "post-practice-reminder"
    private nonisolated static let profileKey = "profile-id"
    private nonisolated static let nameKey = "profile-name"

    private let center = UNUserNotificationCenter.current()

    func schedule(destination: PostPracticeReminderDestination, minutes: Int) async throws {
        let status = await center.notificationSettings().authorizationStatus
        switch status {
        case .authorized, .provisional, .ephemeral:
            break
        case .notDetermined:
            guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                throw PostPracticeReminderError.notificationsDisabled
            }
        default:
            throw PostPracticeReminderError.notificationsDisabled
        }
        try await center.add(Self.request(destination: destination, minutes: minutes))
    }

    func remove() {
        center.removePendingNotificationRequests(withIdentifiers: [Self.identifier])
    }

    static func request(destination: PostPracticeReminderDestination, minutes: Int) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "Time for POST practice"
        content.body = "Open \(destination.profileName) for a short multiplication drill."
        content.sound = .default
        content.userInfo = [profileKey: destination.profileID.uuidString, nameKey: destination.profileName]
        let time = DateComponents(hour: minutes / 60, minute: minutes % 60)
        return UNNotificationRequest(
            identifier: identifier,
            content: content,
            trigger: UNCalendarNotificationTrigger(dateMatching: time, repeats: true)
        )
    }

    nonisolated static func destination(for request: UNNotificationRequest) -> PostPracticeReminderDestination? {
        guard request.identifier == identifier,
              let value = request.content.userInfo[profileKey] as? String,
              let profileID = UUID(uuidString: value),
              let profileName = request.content.userInfo[nameKey] as? String else { return nil }
        return PostPracticeReminderDestination(profileID: profileID, profileName: profileName)
    }
}

enum PostPracticeReminderError: LocalizedError {
    case notificationsDisabled

    var errorDescription: String? {
        "Notifications are disabled for PortOS. Enable them in Settings to receive POST practice reminders."
    }
}

@MainActor
@Observable
final class PostPracticeReminderSettings {
    struct Configuration: Codable, Equatable {
        let destination: PostPracticeReminderDestination
        let minutes: Int
    }

    private(set) var configuration: Configuration?
    private(set) var isUpdating = false
    private var scheduling: PostPracticeReminderDestination?
    private let defaults: UserDefaults?
    private let scheduler: (any PostPracticeReminderScheduling)?
    private static let key = "postPracticeReminder"

    init(defaults: UserDefaults?, scheduler: (any PostPracticeReminderScheduling)? = nil) {
        self.defaults = defaults
        self.scheduler = defaults == nil ? nil : scheduler ?? PostPracticeReminderScheduler()
        self.configuration = defaults?.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode(Configuration.self, from: $0)
        }
    }

    func set(destination: PostPracticeReminderDestination, time: Date) async throws {
        guard let scheduler, !isUpdating else { return }
        isUpdating = true
        scheduling = destination
        defer {
            scheduling = nil
            isUpdating = false
        }
        let components = Calendar.current.dateComponents([.hour, .minute], from: time)
        let minutes = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        var destination = destination
        let previous = configuration
        while true {
            do {
                try await scheduler.schedule(destination: destination, minutes: minutes)
            } catch {
                // `move` left the saved reminder's notification to this update.
                if let current = configuration, current != previous {
                    try? await scheduler.schedule(destination: current.destination, minutes: current.minutes)
                }
                throw error
            }
            // A sync may remove or replace the destination while the system asks for permission.
            guard let current = scheduling else {
                clear()
                return
            }
            if current == destination { break }
            destination = current
        }
        let new = Configuration(destination: destination, minutes: minutes)
        try save(new)
    }

    /// Follows profiles to their replacements, keeping the chosen time.
    func move(_ replacements: [UUID: PostPracticeReminderDestination]) async {
        if let id = scheduling?.profileID, let new = replacements[id] { scheduling = new }
        guard let current = configuration,
              let new = replacements[current.destination.profileID] else { return }
        try? save(Configuration(destination: new, minutes: current.minutes))
        // An update in flight schedules the final destination itself.
        guard !isUpdating else { return }
        try? await scheduler?.schedule(destination: new, minutes: current.minutes)
        // Removed while scheduling: do not leave the notification behind.
        if configuration == nil { scheduler?.remove() }
    }

    func remove(for profileID: UUID) {
        guard !isUpdating, configuration?.destination.profileID == profileID else { return }
        clear()
    }

    func reconcile(with profiles: [PortOSInstance]) {
        if let id = scheduling?.profileID, !profiles.contains(where: { $0.localID == id }) {
            scheduling = nil
        }
        if let id = configuration?.destination.profileID, !profiles.contains(where: { $0.localID == id }) {
            clear()
        }
    }

    private func save(_ new: Configuration) throws {
        defaults?.set(try JSONEncoder().encode(new), forKey: Self.key)
        configuration = new
    }

    private func clear() {
        scheduler?.remove()
        configuration = nil
        defaults?.removeObject(forKey: Self.key)
    }
}
