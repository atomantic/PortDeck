import Foundation
import Observation

struct DailyLogHistoryPage: Decodable, Sendable {
    let records: [Record]
    let total: Int

    struct Record: Decodable, Identifiable, Sendable {
        let date: String
        let segmentCount: Int

        var id: String { date }
    }
}

extension PortOSAPIClient {
    func dailyLogHistory(offset: Int, baseURL: URL, password: String?) async throws -> DailyLogHistoryPage {
        try await request(
            baseURL: baseURL,
            path: "/api/brain/daily-log",
            queryItems: [
                URLQueryItem(name: "limit", value: "20"),
                URLQueryItem(name: "offset", value: String(offset))
            ],
            password: password
        )
    }

    func dailyLogDay(_ date: String, baseURL: URL, password: String?) async throws -> DailyLogResponse {
        let result: DailyLogResponse = try await request(
            baseURL: baseURL, path: "/api/brain/daily-log/\(Self.pathID(date))", password: password
        )
        guard result.date == date else { throw PortOSAPIError.invalidResponse }
        return result
    }
}

@MainActor
@Observable
final class DailyLogHistoryModel {
    private(set) var records: [DailyLogHistoryPage.Record] = []
    private(set) var selectedDate: String?
    private(set) var day: DailyLogResponse?
    private(set) var isLoadingPage = false
    private(set) var isLoadingDay = false
    private(set) var hasMore = true
    private(set) var pageError: String?
    private(set) var dayError: String?
    private(set) var appendMessage: (String, InlineMessage.Kind)?
    private(set) var route: PortOSInstance.Route?
    private var generation = UUID()
    private var dayRequestID = UUID()
    private var nextOffset = 0

    func selectTarget(_ newRoute: PortOSInstance.Route?) {
        guard route != newRoute else { return }
        route = newRoute
        generation = UUID()
        nextOffset = 0
        records = []
        showHistory()
        hasMore = true
        isLoadingPage = false
        pageError = nil
    }

    func showHistory() {
        selectedDate = nil
        day = nil
        isLoadingDay = false
        dayError = nil
        appendMessage = nil
        dayRequestID = UUID()
    }

    func loadMore(from instance: PortOSInstance, api: PortOSAPIClient, credentials: any CredentialStore) async {
        let route = instance.route
        guard route == self.route, hasMore, !isLoadingPage, let baseURL = instance.baseURL else { return }
        let generation = self.generation
        let offset = nextOffset
        isLoadingPage = true
        pageError = nil
        defer {
            if generation == self.generation { isLoadingPage = false }
        }
        do {
            let password = try credentials.password(for: route.id)
            let page = try await api.dailyLogHistory(offset: offset, baseURL: baseURL, password: password)
            guard isCurrent(generation, route: route, instance: instance) else { return }
            var dates = Set(records.map(\.date))
            records.append(contentsOf: page.records.filter { dates.insert($0.date).inserted })
            // Offset counts server rows, including dates we have already seen.
            nextOffset += page.records.count
            hasMore = !page.records.isEmpty && nextOffset < page.total
        } catch {
            guard isCurrent(generation, route: route, instance: instance) else { return }
            pageError = error.portOSDescription(instanceName: instance.displayName)
        }
    }

    func loadDay(_ date: String, from instance: PortOSInstance, api: PortOSAPIClient, credentials: any CredentialStore) async {
        let route = instance.route
        guard route == self.route, let baseURL = instance.baseURL else { return }
        let generation = self.generation
        let requestID = UUID()
        dayRequestID = requestID
        selectedDate = date
        day = nil
        dayError = nil
        appendMessage = nil
        isLoadingDay = true
        defer {
            if requestID == dayRequestID { isLoadingDay = false }
        }
        do {
            let password = try credentials.password(for: route.id)
            let response = try await api.dailyLogDay(date, baseURL: baseURL, password: password)
            guard isCurrent(generation, route: route, instance: instance), requestID == dayRequestID else { return }
            day = response
        } catch {
            guard isCurrent(generation, route: route, instance: instance), requestID == dayRequestID else { return }
            dayError = error.portOSDescription(instanceName: instance.displayName)
        }
    }

    func append(
        using composer: CaptureComposerModel,
        captureDate: Date,
        to instance: PortOSInstance,
        api: PortOSAPIClient,
        credentials: any CredentialStore
    ) async {
        let route = instance.route
        guard route == self.route, let day, !composer.isSubmitting,
              !composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let generation = self.generation
        let requestID = dayRequestID
        appendMessage = nil
        let refreshedDay = await composer.append(
            to: instance, captureDate: captureDate, displayedDay: day.date,
            api: api, credentials: credentials
        )
        guard isCurrent(generation, route: route, instance: instance), requestID == dayRequestID else { return }
        appendMessage = composer.message
        guard let refreshedDay else { return }

        self.day = refreshedDay
        if let segments = refreshedDay.entry.objectValue?["segments"]?.arrayValue {
            records.removeAll { $0.date == refreshedDay.date }
            records.append(.init(date: refreshedDay.date, segmentCount: segments.count))
            records.sort { $0.date > $1.date }
        }
    }

    private func isCurrent(_ generation: UUID, route: PortOSInstance.Route, instance: PortOSInstance) -> Bool {
        generation == self.generation && route == instance.route && !Task.isCancelled
    }
}
