import Foundation
import Observation

extension PortOSAPIClient {
    static let practiceProgressDays = 30

    func postPracticeProgress(baseURL: URL, password: String?) async throws -> PostPracticeProgress {
        try await request(
            baseURL: baseURL,
            path: "/api/meatspace/post/progress",
            queryItems: [URLQueryItem(name: "days", value: String(Self.practiceProgressDays))],
            password: password
        )
    }

    func startPostMultiplication(baseURL: URL, password: String?) async throws -> PostMultiplicationDrill {
        let drill: PostMultiplicationDrill = try await request(
            baseURL: baseURL,
            path: "/api/meatspace/post/drill",
            method: "POST",
            password: password,
            body: Data(#"{"type":"multiplication","config":{"count":5}}"#.utf8)
        )
        guard drill.type == "multiplication", (1...500).contains(drill.questions.count),
              drill.questions.allSatisfy({ $0.expected >= 0 }) else { throw PortOSAPIError.invalidResponse }
        return drill
    }

    func submitPostPractice(_ pending: PendingPostPractice, password: String?) async throws {
        struct Receipt: Decodable {
            let id: UUID
            let mode: String
            let attemptCount: Int
        }

        guard let originalURL = URL(string: pending.endpoint) else { throw PortOSAPIError.invalidResponse }
        let receipt: Receipt = try await request(
            baseURL: originalURL,
            path: "/api/meatspace/post/training/runs",
            method: "POST",
            password: password,
            body: pending.body
        )
        guard receipt.id == pending.id, receipt.mode == "training", receipt.attemptCount == 1 else {
            throw PortOSAPIError.invalidResponse
        }
    }
}

extension Error {
    func postPracticeDescription(instanceName: String) -> String {
        if let apiError = self as? PortOSAPIError, case .server(let status, _) = apiError,
           [404, 405, 501].contains(status) {
            return "POST practice is unavailable on \(instanceName). Update PortOS on that instance and try again."
        }
        return portOSDescription(instanceName: instanceName)
    }
}

/// The local copy exists only until the original host acknowledges the run, the user
/// discards it or its profile leaves the fleet.
@MainActor
@Observable
final class PostPracticeRunStore {
    private(set) var pending: [UUID: PendingPostPractice]
    private(set) var submitting: Set<UUID> = []
    private let defaults: UserDefaults?
    private static let key = "pendingPostPracticeRuns"

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        self.pending = defaults?.data(forKey: Self.key).flatMap {
            try? JSONDecoder().decode([UUID: PendingPostPractice].self, from: $0)
        } ?? [:]
    }

    func stage(_ run: PendingPostPractice, for route: PortOSInstance.Route) -> Bool {
        guard route == run.route, pending[run.profileID] == nil else { return false }
        pending[run.profileID] = run
        persist()
        return true
    }

    func discard(_ run: PendingPostPractice) {
        guard !submitting.contains(run.id), pending[run.profileID]?.id == run.id else { return }
        pending.removeValue(forKey: run.profileID)
        persist()
    }

    /// A removed profile leaves no screen that could save or discard its run.
    func reconcile(with profiles: [PortOSInstance]) {
        let ids = Set(profiles.map(\.localID))
        let kept = pending.filter { ids.contains($0.key) }
        guard kept.count != pending.count else { return }
        pending = kept
        persist()
    }

    func submit(
        _ run: PendingPostPractice,
        for route: PortOSInstance.Route,
        api: PortOSAPIClient,
        password: String?
    ) async throws -> Bool {
        guard route == run.route, let saved = pending[run.profileID], saved.id == run.id,
              submitting.insert(run.id).inserted else { return false }
        defer { submitting.remove(run.id) }
        try await api.submitPostPractice(saved, password: password)
        pending.removeValue(forKey: run.profileID)
        persist()
        return true
    }

    private func persist() {
        guard let defaults, let data = try? JSONEncoder().encode(pending) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
