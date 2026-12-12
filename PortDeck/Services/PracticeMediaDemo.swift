import Foundation

enum PracticeMediaDemo {
    private final class PracticeRuns: @unchecked Sendable {
        let lock = NSLock()
        var idsByHost: [String: Set<UUID>] = [:]

        func count(for host: String) -> Int {
            lock.withLock { idsByHost[host]?.count ?? 0 }
        }

        func save(_ id: UUID, for host: String) {
            _ = lock.withLock { idsByHost[host, default: []].insert(id) }
        }
    }

    private static let runs = PracticeRuns()

    static func response(for request: URLRequest) -> (Int, String)? {
        guard let url = request.url else { return nil }
        let host = url.host ?? ""
        switch (request.httpMethod ?? "GET", url.path) {
        case ("GET", "/api/meatspace/post/progress"):
            return (200, #"{"totals":{"practiceEntries":\#(runs.count(for: host) + 7)}}"#)
        case ("POST", "/api/meatspace/post/drill"):
            return (200, #"{"type":"multiplication","config":{"level":0,"count":5},"questions":[{"prompt":"3 x 4","expected":12},{"prompt":"2 x 3","expected":6},{"prompt":"4 x 2","expected":8},{"prompt":"3 x 3","expected":9},{"prompt":"2 x 5","expected":10}]}"#)
        case ("POST", "/api/meatspace/post/training/runs"):
            struct RunID: Decodable { let id: UUID }
            guard let data = request.httpBody, let id = try? JSONDecoder().decode(RunID.self, from: data).id else {
                return (400, #"{"error":"Missing practice run ID"}"#)
            }
            runs.save(id, for: host)
            return (201, #"{"id":"\#(id.uuidString)","mode":"training","attemptCount":1}"#)
        case ("GET", "/api/media-jobs/queue"):
            return (200, "[\(running),\(queued),\(failed),\(canceled)]")
        case ("GET", "/api/media-jobs/demo-video"):
            return (200, #"{"id":"demo-video","kind":"video","status":"completed","statusMsg":"Render complete","progress":1}"#)
        case ("GET", "/api/media-jobs/demo-image"):
            return (200, queued)
        case ("GET", "/api/media-jobs/demo-upscale"):
            return (200, failed)
        case ("GET", "/api/media-jobs/demo-canceled"):
            return (200, canceled)
        case ("GET", let path) where path.hasPrefix("/api/media-jobs/"):
            return (404, #"{"message":"Not found"}"#)
        default:
            return nil
        }
    }

    private static let running = #"{"id":"demo-video","kind":"video","status":"running","statusMsg":"Rendering frames","progress":0.64}"#
    private static let queued = #"{"id":"demo-image","kind":"image","status":"queued","statusMsg":"Waiting for the GPU"}"#
    private static let failed = #"{"id":"demo-upscale","kind":"video-upscale","status":"failed","statusMsg":"The renderer ran out of memory"}"#
    private static let canceled = #"{"id":"demo-canceled","kind":"video","status":"canceled","statusMsg":"Canceled while queued"}"#
}
