import Foundation
import Observation

extension PortOSAPIClient {
    func mediaJobQueue(baseURL: URL, password: String?) async throws -> [MediaJob] {
        try await request(
            baseURL: baseURL,
            path: "/api/media-jobs/queue",
            queryItems: [URLQueryItem(name: "limit", value: "10")],
            password: password
        )
    }

    func mediaJob(id: String, baseURL: URL, password: String?) async throws -> MediaJob {
        let job: MediaJob = try await request(
            baseURL: baseURL,
            path: "/api/media-jobs/\(Self.pathID(id))",
            password: password
        )
        guard job.id == id else { throw PortOSAPIError.invalidResponse }
        return job
    }
}

@MainActor
@Observable
final class MediaJobMonitor {
    enum Target: Hashable {
        case queue(PortOSInstance.Route)
        case job(PortOSInstance.Route, String)

        var route: PortOSInstance.Route {
            switch self {
            case .queue(let route), .job(let route, _): route
            }
        }
    }

    enum Detail: Equatable {
        case job(MediaJob), unavailable

        var isFinished: Bool {
            switch self {
            case .job(let job): job.state?.isTerminal == true
            case .unavailable: true
            }
        }
    }

    private(set) var queue: (route: PortOSInstance.Route, jobs: [MediaJob])?
    private(set) var detail: (target: Target, value: Detail)?
    private(set) var lastError: (target: Target, message: String)?
    private(set) var inFlight: Target?

    func clearDetail() {
        detail = nil
    }

    func follow(
        _ target: Target,
        api: PortOSAPIClient,
        instanceName: String,
        password: () throws -> String?,
        isCurrent: () -> Bool,
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async {
        guard let baseURL = URL(string: target.route.endpoint) else { return }
        var failures = 0
        while !Task.isCancelled && isCurrent() {
            if detail?.target == target, detail?.value.isFinished == true { return }
            // A canceled request can still be unwinding in the transport when a new target starts.
            if inFlight != nil {
                guard (try? await sleep(.milliseconds(100))) != nil else { return }
                continue
            }
            inFlight = target
            do {
                let secret = try password()
                switch target {
                case .queue(let route):
                    let rows = try await api.mediaJobQueue(baseURL: baseURL, password: secret)
                    if isCurrent(), !Task.isCancelled { queue = (route, rows) }
                case .job(_, let id):
                    let job = try await api.mediaJob(id: id, baseURL: baseURL, password: secret)
                    if isCurrent(), !Task.isCancelled { detail = (target, .job(job)) }
                }
                if isCurrent(), !Task.isCancelled { lastError = nil }
                failures = 0
            } catch PortOSAPIError.server(let status, _) where status == 404 {
                if isCurrent(), !Task.isCancelled {
                    if case .job = target {
                        detail = (target, .unavailable)
                        lastError = nil
                    } else {
                        lastError = (target, "Media jobs are unavailable on \(instanceName). Update PortOS on that instance and try again.")
                    }
                }
                inFlight = nil
                return
            } catch {
                if isCurrent(), !Task.isCancelled {
                    lastError = (target, error.portOSDescription(instanceName: instanceName))
                }
                failures = min(failures + 1, 3)
            }
            inFlight = nil
            guard !Task.isCancelled, isCurrent(),
                  !(detail?.target == target && detail?.value.isFinished == true),
                  (try? await sleep(.seconds(min(60, 12 << failures)))) != nil else { return }
        }
    }
}
