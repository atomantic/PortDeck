import Foundation
import Observation

enum ReviewQueueTab: String, CaseIterable, Hashable, Sendable {
    case today
    case snoozed

    var title: String { rawValue.capitalized }
}

struct ReviewQueueScope: Hashable, Sendable {
    let route: PortOSInstance.Route
    let tab: ReviewQueueTab
}

enum ReviewTriageOperation: String, Encodable, Sendable {
    case snooze
    case unsnooze
}

struct ReviewQueueRow: Decodable, Identifiable, Sendable {
    struct Capability: Decodable, Sendable {
        let id: String
        let available: Bool?
    }

    struct Triage: Decodable, Sendable {
        let snoozedUntil: String?
    }

    let id: String
    let source: String
    let title: String
    let summary: String?
    let reason: String?
    let triage: Triage?
    let triageOperations: [Capability]?

    func allows(_ operation: ReviewTriageOperation) -> Bool {
        triageOperations?.contains { $0.id == operation.rawValue && $0.available == true } == true
    }

    var context: String? {
        [summary, reason].compactMap { $0 }.first { !$0.isEmpty && $0 != title }
    }
}

struct ReviewQueueSource: Decodable, Sendable {
    let label: String?
    let availability: String?
    let available: Bool?
    let truncation: Bool?
    let incomplete: Bool?
    let error: String?

    var issueDescription: String? {
        if availability == "unavailable" || available == false || error != nil {
            return "unavailable"
        }
        if availability == "partial" || truncation == true || incomplete == true {
            return "incomplete"
        }
        return nil
    }
}

struct ReviewQueuePage: Decodable, Sendable {
    let items: [ReviewQueueRow]
    let sources: [String: ReviewQueueSource]
    let nextCursor: String?
    let partial: Bool
}

private struct ReviewTriageRequest: Encodable {
    let id: String
    let operation: ReviewTriageOperation
    let snoozedUntil: String?
}

private struct ReviewTriageResponse: Decodable {
    let triaged: Bool
}

extension PortOSAPIClient {
    func reviewQueue(
        _ tab: ReviewQueueTab, cursor: String?, baseURL: URL, password: String?
    ) async throws -> ReviewQueuePage {
        var query = [
            URLQueryItem(name: "view", value: tab.rawValue),
            URLQueryItem(name: "limit", value: "20")
        ]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        return try await request(baseURL: baseURL, path: "/api/review/queue", queryItems: query, password: password)
    }

    func triageReviewRow(
        id: String, operation: ReviewTriageOperation, snoozedUntil: Date?, baseURL: URL, password: String?
    ) async throws {
        let until: String?
        if operation == .snooze {
            guard let snoozedUntil, snoozedUntil > .now else { throw PortOSAPIError.invalidResponse }
            until = snoozedUntil.ISO8601Format()
        } else {
            until = nil
        }
        let body = try JSONEncoder().encode(ReviewTriageRequest(id: id, operation: operation, snoozedUntil: until))
        let response: ReviewTriageResponse = try await request(
            baseURL: baseURL,
            path: "/api/review/queue/triage",
            method: "POST",
            password: password,
            body: body
        )
        guard response.triaged else { throw PortOSAPIError.invalidResponse }
    }
}

@MainActor
@Observable
final class ReviewQueueModel {
    private(set) var scope: ReviewQueueScope?
    private(set) var rows: [ReviewQueueRow] = []
    private(set) var sources: [String: ReviewQueueSource] = [:]
    private(set) var partial = false
    private(set) var nextCursor: String?
    private(set) var isLoading = false
    private(set) var hasLoaded = false
    private(set) var loadError: String?
    private(set) var triageError: String?
    private(set) var activeRowID: String?

    private var requestID = UUID()
    private var mutationID = UUID()

    func sourceLabel(for source: String) -> String {
        sources[source]?.label ?? source.replacingOccurrences(of: "-", with: " ").capitalized
    }

    func load(
        for instance: PortOSInstance,
        tab: ReviewQueueTab,
        more: Bool = false,
        api: PortOSAPIClient,
        credentials: any CredentialStore
    ) async {
        let scope = ReviewQueueScope(route: instance.route, tab: tab)
        guard !Task.isCancelled, !more || (self.scope == scope && nextCursor != nil && !isLoading) else { return }
        if self.scope != scope {
            if self.scope?.route != scope.route {
                activeRowID = nil
                mutationID = UUID()
            }
            self.scope = scope
            rows = []
            sources = [:]
            partial = false
            hasLoaded = false
            triageError = nil
            nextCursor = nil
        }
        let id = UUID()
        requestID = id
        let cursor = more ? nextCursor : nil
        isLoading = true
        loadError = nil
        defer { if requestID == id { isLoading = false } }

        do {
            guard let baseURL = instance.baseURL else { throw PortOSAPIError.invalidResponse }
            let password = try credentials.password(for: scope.route.id)
            let page: ReviewQueuePage
            var append = more
            do {
                page = try await api.reviewQueue(tab, cursor: cursor, baseURL: baseURL, password: password)
            } catch PortOSAPIError.reviewCursorExpired where cursor != nil {
                try Task.checkCancellation()
                guard requestID == id, instance.route == scope.route else { return }
                nextCursor = nil
                append = false
                page = try await api.reviewQueue(tab, cursor: nil, baseURL: baseURL, password: password)
            }
            try Task.checkCancellation()
            guard requestID == id, instance.route == scope.route else { return }
            if !append { rows = [] }
            var existing = Set(rows.map(\.id))
            rows.append(contentsOf: page.items.filter { existing.insert($0.id).inserted })
            sources = page.sources
            partial = page.partial || page.sources.values.contains { $0.issueDescription != nil }
            nextCursor = page.nextCursor
            hasLoaded = true
        } catch {
            guard !(error is CancellationError), !Task.isCancelled, requestID == id, instance.route == scope.route else {
                return
            }
            if case PortOSAPIError.server(status: 404, message: _) = error {
                loadError = "Review is unavailable on \(instance.displayName)."
            } else {
                loadError = error.portOSDescription(instanceName: instance.displayName)
            }
        }
    }

    func triage(
        rowID: String,
        operation: ReviewTriageOperation,
        until: Date?,
        for instance: PortOSInstance,
        tab: ReviewQueueTab,
        api: PortOSAPIClient,
        credentials: any CredentialStore
    ) async {
        let scope = ReviewQueueScope(route: instance.route, tab: tab)
        guard !Task.isCancelled, self.scope == scope, activeRowID == nil,
              rows.first(where: { $0.id == rowID })?.allows(operation) == true else { return }
        let id = UUID()
        mutationID = id
        activeRowID = rowID
        triageError = nil
        defer { if mutationID == id { activeRowID = nil } }

        do {
            guard let baseURL = instance.baseURL else { throw PortOSAPIError.invalidResponse }
            let password = try credentials.password(for: scope.route.id)
            try await api.triageReviewRow(
                id: rowID, operation: operation, snoozedUntil: until, baseURL: baseURL, password: password
            )
            try Task.checkCancellation()
        } catch {
            guard !(error is CancellationError), !Task.isCancelled, mutationID == id, instance.route == scope.route,
                  let current = self.scope, current.route == scope.route else { return }
            triageError = error.portOSDescription(instanceName: instance.displayName)
        }

        guard mutationID == id, instance.route == scope.route,
              let current = self.scope, current.route == scope.route else { return }
        await load(for: instance, tab: current.tab, api: api, credentials: credentials)
    }
}
