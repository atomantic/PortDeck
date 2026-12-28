import Foundation

struct BrainDemo: Sendable {
    private let logPath = "/api/brain/daily-log"
    private let inboxPath = "/api/brain/inbox"
    private let sampleDate = "2026-07-16"
    private let sampleLog = "Finished the federation check across Atlas and Home Lab. The field kit joins the next round."
    private let firstID = "A7100000-0000-4000-8000-000000000067"
    private let secondID = "A7100000-0000-4000-8000-000000000068"
    private let refreshedID = "A7100000-0000-4000-8000-000000000069"
    private let state = State()
    /// When true, every inbox load after the first gains a capture, so a refresh is observable.
    let refreshChanges: Bool

    init(refreshChanges: Bool = false) {
        self.refreshChanges = refreshChanges
    }

    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var appended: [String: [String: [String]]] = [:]
        var resolved: [String: [String: String]] = [:]
        var inboxLoads: [String: Int] = [:]
    }

    func response(for request: URLRequest) -> (Int, String)? {
        guard let url = request.url, let host = url.host else { return nil }
        let path = url.path
        let method = request.httpMethod
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []

        return state.lock.withLock {
            if method == "GET", path == logPath {
                let offset = Int(query.first { $0.name == "offset" }?.value ?? "") ?? 0
                var days = Set(["2026-07-14", "2026-07-15", sampleDate])
                if let appendedDays = state.appended[host]?.keys { days.formUnion(appendedDays) }
                let records = days.sorted(by: >).dropFirst(max(0, offset)).prefix(20).map { date in
                    JSONValue.object(["date": .string(date), "segmentCount": .number(Double(segments(host: host, date: date).count))])
                }
                return (200, JSONValue.object(["total": .number(Double(days.count)), "records": .array(Array(records))]).compactJSON)
            }

            if path.hasPrefix(logPath + "/") {
                let date = String(path.dropFirst(logPath.count + 1).prefix(while: { $0 != "/" }))
                if method == "GET", path == "\(logPath)/\(date)" {
                    return (200, logBody(host: host, date: date))
                }
                if method == "POST", path == "\(logPath)/\(date)/append", let text = payload(request)?["text"]?.stringValue {
                    state.appended[host, default: [:]][date, default: []].append(text)
                    return (200, logBody(host: host, date: date, appended: true))
                }
            }

            if method == "GET", path == inboxPath {
                state.inboxLoads[host, default: 0] += 1
                let ids = refreshChanges && state.inboxLoads[host, default: 0] > 1
                    ? [firstID, secondID, refreshedID] : [firstID, secondID]
                let entries = ids.filter { state.resolved[host]?[$0] == nil }.map { inboxItem($0, host: host) }
                return (200, JSONValue.object(["entries": .array(entries), "nextCursor": .null]).compactJSON)
            }
            if method == "GET", path.hasPrefix(inboxPath + "/") {
                let id = String(path.dropFirst(inboxPath.count + 1))
                guard id == firstID || id == secondID else { return (404, #"{"error":"Inbox entry not found"}"#) }
                return (200, inboxItem(id, host: host).compactJSON)
            }

            if method == "POST", path == "/api/brain/review/resolve", let body = payload(request),
               let id = body["inboxLogId"]?.stringValue, id == firstID || id == secondID,
               let destination = body["destination"]?.stringValue {
                guard state.resolved[host]?[id] == nil else { return (409, #"{"error":"Capture has already been filed"}"#) }
                state.resolved[host, default: [:]][id] = destination
                return (200, JSONValue.object(["inboxLog": inboxItem(id, host: host)]).compactJSON)
            }
            return nil
        }
    }

    private func segments(host: String, date: String) -> [String] {
        let initial: [String]
        switch date {
        case sampleDate: initial = [sampleLog]
        case "2026-07-15": initial = ["Ran the field kit inventory and ordered a spare charger."]
        case "2026-07-14": initial = ["Cleaned up the release checklist."]
        default: initial = []
        }
        return initial + (state.appended[host]?[date] ?? [])
    }

    private func logBody(host: String, date: String, appended: Bool = false) -> String {
        let text = segments(host: host, date: date)
        var entry: [String: JSONValue] = [
            "content": .string(text.joined(separator: "\n\n")),
            "segments": .array(text.map { .object(["text": .string($0)]) })
        ]
        if appended { entry["summary"] = .string("Added to the daily log.") }
        return JSONValue.object(["date": .string(date), "entry": text.isEmpty ? .null : .object(entry)]).compactJSON
    }

    private func inboxItem(_ id: String, host: String) -> JSONValue {
        .object([
            "id": .string(id),
            "status": .string(state.resolved[host]?[id] == nil ? "needs_review" : "filed"),
            "capturedText": .string(id == firstID
                                    ? "Show peer drift as one badge on the fleet dashboard."
                                    : id == secondID ? "Ask Lena about the revised studio backup window."
                                    : "Pulled capture from the refreshed inbox."),
            "classification": id == firstID ? .object([
                "destination": .string("ideas"),
                "title": .string("Peer drift badge"),
                "extracted": .object(["title": .string("Peer drift badge"), "oneLiner": .string("Summarize peer drift in a single badge.")])
            ]) : .null
        ])
    }

    private func payload(_ request: URLRequest) -> [String: JSONValue]? {
        guard let body = request.httpBody else { return nil }
        return try? JSONDecoder().decode([String: JSONValue].self, from: body)
    }
}
