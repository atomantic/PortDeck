import Foundation

protocol HTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: HTTPTransport {}

/// Every redirect is checked before URLSession can send the next request.
struct OriginBoundTransport: HTTPTransport {
    /// The shared session's disk cache would keep journal and Brain responses, and
    /// the request's session token, outside the Keychain and after instance removal.
    private static let uncached: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        // Set-Cookie headers are host-scoped, so a stored cookie would reach other
        // ports on the same host and outlive the profile that received it.
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()

    let session: URLSession

    init(session: URLSession? = nil) {
        self.session = session ?? Self.uncached
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, let origin = HTTPOrigin(url: url) else {
            throw PortOSAPIError.invalidResponse
        }
        let delegate = OriginRedirectDelegate(origin: origin, authorization: request.value(forHTTPHeaderField: "Authorization"))
        do {
            let registration = OriginBoundTaskRegistration()
            let result: (Data, URLResponse) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    // Foundation's async overlay can trap when a declined redirect
                    // finishes with no response or error. Guard the optional
                    // response while keeping the same session and task delegate.
                    let task = session.dataTask(with: request) { data, response, error in
                        registration.complete()
                        if delegate.rejectedRedirect {
                            continuation.resume(throwing: PortOSAPIError.redirectedOutsideInstance)
                        } else if let error {
                            continuation.resume(throwing: error)
                        } else if let response {
                            continuation.resume(returning: (data ?? Data(), response))
                        } else {
                            continuation.resume(throwing: PortOSAPIError.invalidResponse)
                        }
                    }
                    task.delegate = delegate
                    registration.start(task)
                }
            } onCancel: {
                registration.cancel()
            }
            try Task.checkCancellation()
            if delegate.rejectedRedirect { throw PortOSAPIError.redirectedOutsideInstance }
            return result
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if delegate.rejectedRedirect { throw PortOSAPIError.redirectedOutsideInstance }
            throw error
        }
    }
}


/// Remembers cancellation even when it arrives before the native task exists.
/// Only URLSession's completion handler resumes the request continuation.
final class OriginBoundTaskRegistration: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionTask?
    private var cancelled = false

    func start(_ task: URLSessionTask) {
        let shouldCancel = lock.withLock {
            self.task = task
            return cancelled
        }
        if shouldCancel { task.cancel() }
        // Even a task cancelled before registration must enter its completion
        // lifecycle so the awaiting continuation is resolved by URLSession.
        task.resume()
    }

    func cancel() {
        let activeTask = lock.withLock {
            cancelled = true
            return task
        }
        activeTask?.cancel()
    }

    func complete() {
        lock.withLock { task = nil }
    }
}

struct HTTPOrigin: Equatable {
    let scheme: String
    let host: String
    let port: Int

    init?(url: URL) {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        self.scheme = scheme
        self.host = host
        self.port = url.port ?? (scheme == "https" ? 443 : 80)
    }
}

private final class OriginRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let origin: HTTPOrigin
    private let authorization: String?
    private let lock = NSLock()
    private var rejected = false

    var rejectedRedirect: Bool { lock.withLock { rejected } }

    init(origin: HTTPOrigin, authorization: String?) {
        self.origin = origin
        self.authorization = authorization
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url, HTTPOrigin(url: url) == origin else {
            lock.withLock { rejected = true }
            completionHandler(nil)
            return
        }
        // Foundation owns redirect method/body semantics. Restore the original
        // credential only after the hop has passed the original-origin check.
        var request = request
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        completionHandler(request)
    }
}

enum PortOSAPIError: LocalizedError, Equatable {
    case authenticationRequired
    /// PortOS refused the request for this caller (HTTP 403). The password is not the problem.
    case forbidden(code: String?, message: String)
    /// A password-free PortOS reserves host control for loopback callers.
    case instancePasswordRequired
    case rateLimited(String)
    case missingSession
    case reviewCursorExpired
    case invalidResponse
    case redirectedOutsideInstance
    case server(status: Int, message: String)
    case unreachable(String)
    /// The request may have reached PortOS, but no answer came back to confirm what it did.
    case outcomeUnknown
    case decoding(String)

    var errorDescription: String? {
        switch self {
        case .authenticationRequired: "The password for this instance is missing or was not accepted. Enter it in Fleet → Edit connection."
        case .forbidden(_, let message): message
        case .instancePasswordRequired: Self.instancePasswordMessage(for: "This PortOS instance")
        case .rateLimited(let message): message
        case .missingSession: "PortOS accepted the password but did not start a session. Update PortOS and try again."
        case .reviewCursorExpired: "The review list changed. Refresh to load the latest items."
        case .invalidResponse: "The host did not return a valid HTTP response."
        case .redirectedOutsideInstance: "This PortOS instance redirected to a different server. Update its configured endpoint before trying again."
        case .server(let status, let message): "PortOS returned HTTP \(status): \(message)"
        case .unreachable(let message): "Could not reach this PortOS instance: \(message)"
        case .outcomeUnknown: "No confirmation from PortOS. It may still be working, so check before trying again."
        case .decoding(let message): "PortOS returned data this app does not understand: \(message)"
        }
    }

    /// The server answered, so the instance is reachable even though this call failed.
    var instanceWasReachable: Bool {
        switch self {
        case .forbidden, .instancePasswordRequired, .rateLimited, .reviewCursorExpired: true
        default: false
        }
    }

    static func instancePasswordMessage(for instanceName: String) -> String {
        "\(instanceName) has no instance password. On that computer, open PortOS at localhost, set one in Settings → Security, then try again."
    }

    /// Sheet copy for an authentication failure, chosen by the password that was actually sent.
    static func passwordFailureMessage(sentPassword: String?) -> String {
        (sentPassword ?? "").isEmpty
            ? "Enter the PortOS password for this instance."
            : "PortOS did not accept this password."
    }
}

extension Error {
    /// User-facing text that names the profile where PortOS asks the user to act on it.
    func portOSDescription(instanceName: String) -> String {
        if let error = self as? PortOSAPIError, error == .instancePasswordRequired {
            return PortOSAPIError.instancePasswordMessage(for: instanceName)
        }
        return localizedDescription
    }
}

/// Talks to one PortOS profile at a time. A non-empty `password` marks a
/// password-enabled profile: every request then carries an operator session as
/// `Authorization: Bearer`, obtained lazily from `POST /api/auth/login`. HTTP Basic
/// is never sent, because PortOS host control (every non-GET `/api/*`) requires a
/// session. See PortOS `docs/COMPANION_APP_API.md`.
struct PortOSAPIClient: Sendable {
    static let defaultTimeout: TimeInterval = 15
    /// For routes that answer only when the work is done. Just over PortOS's 5-minute
    /// provider default, so PortOS can report its own timeout first. The Tailcat
    /// proxy's `ResponseHeaderTimeout` must stay longer.
    static let longRunningTimeout: TimeInterval = 330

    private let transport: any HTTPTransport
    let sessions: OperatorSessionStore
    private let writes: BackgroundWrites
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    /// The default session store is memory-only; the app passes `.deviceKeychain()`.
    init(
        transport: any HTTPTransport = TailcatRoutingTransport(),
        sessions: OperatorSessionStore = OperatorSessionStore(),
        writes: BackgroundWrites = .shared
    ) {
        self.transport = transport
        self.sessions = sessions
        self.writes = writes
    }

    /// Validates `password` by opening a new operator session, which then serves
    /// this profile's requests. Any in-flight lazy login for the profile is superseded.
    @discardableResult
    func login(baseURL: URL, password: String) async throws -> String {
        let token = try await openSession(baseURL: baseURL, password: password)
        await sessions.seed(token, for: Self.sessionKey(baseURL))
        return token
    }

    /// Forgets the profile's session (memory and Keychain) and revokes it on the
    /// server with a best-effort `POST /api/auth/logout`. Removal is complete when
    /// this returns; the returned task only reports when the revocation finishes.
    @discardableResult
    func endSession(baseURL: URL) async -> Task<Void, Never>? {
        let token = await sessions.remove(for: Self.sessionKey(baseURL))
        return revokeSession(baseURL: baseURL, token: token)
    }

    /// Logs in when `password` is set, runs `operation`, and ends the session that
    /// login opened if `operation` throws, including when the task was cancelled.
    /// The session's local token is removed before the error is rethrown; the server
    /// logout runs in its own task and is not awaited, so an unreachable host does
    /// not delay the error. Without a password no session is opened, so nothing is ended.
    func withOpenedSession(baseURL: URL, password: String?, _ operation: () async throws -> Void) async throws {
        guard let password else { return try await operation() }
        let token = try await login(baseURL: baseURL, password: password)
        do {
            try await operation()
        } catch {
            // Only this login's token is removed and revoked. A login that replaced it
            // for the same endpoint while the operation ran keeps its session.
            await sessions.invalidate(token, for: Self.sessionKey(baseURL))
            revokeSession(baseURL: baseURL, token: token)
            throw error
        }
    }

    /// Revoke only the session already removed during fleet cleanup. A replacement
    /// may have logged in at this endpoint in the meantime.
    @discardableResult
    func revokeSession(baseURL: URL, token: String?) -> Task<Void, Never>? {
        guard let token, let url = try? makeURL(baseURL: baseURL, path: "/api/auth/logout") else { return nil }
        let request = makeRequest(url: url, method: "POST", body: Data("{}".utf8), token: token)
        let transport = transport
        return Task { _ = try? await transport.data(for: request) }
    }

    static func sessionKey(_ baseURL: URL) -> String { baseURL.absoluteString }

    /// The session token from a login response's `Set-Cookie`. PortOS names the
    /// cookie `portos_auth` or, port-scoped, `portos_auth_<port>`; it may also clear
    /// a stale legacy cookie in the same response.
    static func sessionToken(from response: HTTPURLResponse) -> String? {
        guard let url = response.url else { return nil }
        var headers: [String: String] = [:]
        for (name, value) in response.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers[name] = value }
        }
        let candidates = HTTPCookie.cookies(withResponseHeaderFields: headers, for: url).filter { cookie in
            let isSessionName = cookie.name == "portos_auth"
                || (cookie.name.hasPrefix("portos_auth_") && Int(cookie.name.dropFirst("portos_auth_".count)) != nil)
            let isLive = cookie.expiresDate.map { $0 > Date() } ?? true
            return isSessionName && isLive && !cookie.value.isEmpty
        }
        let cookie = candidates.first { $0.name != "portos_auth" } ?? candidates.first
        guard let value = cookie?.value else { return nil }
        let token = value.removingPercentEncoding ?? value
        return token.isEmpty ? nil : token
    }

    func discover(baseURL: URL) async throws -> PortOSHealth {
        try await request(baseURL: baseURL, path: "/api/system/health")
    }

    func topology(baseURL: URL, password: String?) async throws -> PortOSTopology {
        try await request(baseURL: baseURL, path: "/api/instances", password: password)
    }

    func remoteDesktopStatus(baseURL: URL, password: String?) async throws -> RemoteDesktopStatus {
        try await request(baseURL: baseURL, path: "/api/remote-desktop/status", password: password)
    }

    func createRemoteDesktopSession(baseURL: URL, password: String?) async throws -> RemoteDesktopSession {
        try await request(
            baseURL: baseURL,
            path: "/api/remote-desktop/sessions",
            method: "POST",
            password: password,
            body: Data("{}".utf8)
        )
    }

    func paletteManifest(baseURL: URL, password: String?) async throws -> PaletteManifest {
        // `actionsOnly=1` skips the ~80 KB `nav` list PortDeck never decodes. Servers
        // older than PortOS #17007 ignore it and return the full manifest, which still decodes.
        try await request(
            baseURL: baseURL,
            path: "/api/palette/manifest",
            queryItems: [URLQueryItem(name: "actionsOnly", value: "1")],
            password: password
        )
    }

    func invokeAction(
        id: String,
        arguments: [String: JSONValue],
        baseURL: URL,
        password: String?
    ) async throws -> PaletteActionResponse {
        let id = try Self.pathID(id)
        let body = try encoder.encode(ActionRequest(args: arguments))
        return try await request(
            baseURL: baseURL,
            path: "/api/palette/action/\(id)",
            method: "POST",
            password: password,
            body: body,
            timeout: Self.longRunningTimeout
        )
    }

    func appendDailyLog(
        text: String,
        date: String,
        source: String,
        baseURL: URL,
        password: String?
    ) async throws -> DailyLogResponse {
        let date = try Self.pathID(date)
        let body = try encoder.encode(DailyLogRequest(text: text, source: source))
        return try await request(
            baseURL: baseURL,
            path: "/api/brain/daily-log/\(date)/append",
            method: "POST",
            password: password,
            body: body
        )
    }

    func assignableInstances(baseURL: URL, password: String?) async throws -> AssignableInstancesResponse {
        try await request(baseURL: baseURL, path: "/api/instances/assignable", password: password)
    }

    func createTask(
        description: String,
        targetInstanceID: String?,
        baseURL: URL,
        password: String?
    ) async throws -> CreatedTask {
        let body = try encoder.encode(CreateTaskRequest(
            description: description,
            type: "user",
            targetInstanceID: targetInstanceID
        ))
        return try await request(
            baseURL: baseURL,
            path: "/api/cos/tasks",
            method: "POST",
            password: password,
            body: body
        )
    }

    func renameSelf(name: String, baseURL: URL, password: String?) async throws -> PortOSIdentity {
        let body = try encoder.encode(RenameRequest(name: name))
        return try await request(
            baseURL: baseURL,
            path: "/api/instances/self",
            method: "PUT",
            password: password,
            body: body
        )
    }

    func probe(peerID: String, baseURL: URL, password: String?) async throws -> FederationPeer {
        let peerID = try Self.pathID(peerID)
        return try await request(
            baseURL: baseURL,
            path: "/api/instances/peers/\(peerID)/probe",
            method: "POST",
            password: password,
            body: Data("{}".utf8)
        )
    }

    func addPeer(
        address: String,
        host: String?,
        port: Int,
        name: String?,
        peerPassword: String?,
        baseURL: URL,
        password: String?
    ) async throws -> FederationPeer {
        var payload: [String: JSONValue] = [
            "address": .string(address),
            "port": .number(Double(port))
        ]
        if let host, !host.isEmpty { payload["host"] = .string(host) }
        if let name, !name.isEmpty { payload["name"] = .string(name) }
        if let peerPassword, !peerPassword.isEmpty {
            payload["auth"] = .object(["username": .string(""), "password": .string(peerPassword)])
        }
        return try await request(
            baseURL: baseURL,
            path: "/api/instances/peers",
            method: "POST",
            password: password,
            body: try encoder.encode(JSONValue.object(payload))
        )
    }

    func updatePeer(
        peerID: String,
        enabled: Bool? = nil,
        fullSync: Bool? = nil,
        baseURL: URL,
        password: String?
    ) async throws -> FederationPeer {
        let peerID = try Self.pathID(peerID)
        var payload: [String: JSONValue] = [:]
        if let enabled { payload["enabled"] = .bool(enabled) }
        if let fullSync { payload["fullSync"] = .bool(fullSync) }
        return try await request(
            baseURL: baseURL,
            path: "/api/instances/peers/\(peerID)",
            method: "PUT",
            password: password,
            body: try encoder.encode(JSONValue.object(payload))
        )
    }

    func connect(peerID: String, baseURL: URL, password: String?) async throws -> FederationPeer {
        let peerID = try Self.pathID(peerID)
        return try await request(
            baseURL: baseURL,
            path: "/api/instances/peers/\(peerID)/connect",
            method: "POST",
            password: password,
            body: Data("{}".utf8)
        )
    }

    func removePeer(peerID: String, baseURL: URL, password: String?) async throws -> JSONValue {
        let peerID = try Self.pathID(peerID)
        return try await request(
            baseURL: baseURL,
            path: "/api/instances/peers/\(peerID)",
            method: "DELETE",
            password: password
        )
    }

    func sync(peerID: String, baseURL: URL, password: String?) async throws -> JSONValue {
        let peerID = try Self.pathID(peerID)
        return try await request(
            baseURL: baseURL,
            path: "/api/instances/peers/\(peerID)/sync",
            method: "POST",
            password: password,
            body: Data("{}".utf8),
            timeout: Self.longRunningTimeout
        )
    }

    /// URLComponents escapes the path. Reject separators and dot segments
    /// before putting an opaque server identifier into a route.
    static func pathID(_ id: String) throws -> String {
        guard !id.isEmpty, id != ".", id != "..",
              id.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\?#%").union(.controlCharacters)) == nil
        else { throw PortOSAPIError.invalidResponse }
        return id
    }

    func request<Response: Decodable>(
        baseURL: URL,
        path: String,
        queryItems: [URLQueryItem]? = nil,
        method: String = "GET",
        password: String? = nil,
        body: Data? = nil,
        timeout: TimeInterval = PortOSAPIClient.defaultTimeout
    ) async throws -> Response {
        let url = try makeURL(baseURL: baseURL, path: path, queryItems: queryItems)
        // A read can be repeated safely. Anything else keeps running after the app
        // leaves the foreground, including a sign-in and the retry after it.
        guard method != "GET" else {
            return try await authorizedRequest(
                baseURL: baseURL, url: url, method: method, password: password, body: body, timeout: timeout
            )
        }
        await writes.begin()
        let result: Result<Response, any Error>
        do {
            result = .success(try await authorizedRequest(
                baseURL: baseURL, url: url, method: method, password: password, body: body, timeout: timeout
            ))
        } catch {
            result = .failure(error)
        }
        await writes.end()
        return try result.get()
    }

    /// Sends one request, signing in first when the profile needs a session.
    private func authorizedRequest<Response: Decodable>(
        baseURL: URL,
        url: URL,
        method: String,
        password: String?,
        body: Data?,
        timeout: TimeInterval
    ) async throws -> Response {
        guard let password, !password.isEmpty else {
            let request = makeRequest(url: url, method: method, body: body, token: nil, timeout: timeout)
            return try await perform(request, passwordFree: true)
        }

        let key = Self.sessionKey(baseURL)
        let login: @Sendable () async throws -> String = { [self] in
            try await openSession(baseURL: baseURL, password: password)
        }
        if let cached = await sessions.token(for: key) {
            do {
                return try await sendWithSession(url: url, method: method, body: body, token: cached, key: key, timeout: timeout)
            } catch PortOSAPIError.authenticationRequired {
                // PortOS rejected the expired or revoked session before dispatching
                // the request, so one fresh login and one retry are safe.
            }
        }
        // Another request may already have replaced a rejected session.
        let token: String
        if let current = await sessions.token(for: key) {
            token = current
        } else {
            token = try await sessions.login(for: key, using: login)
            // The profile may have disappeared or changed while login was in flight.
            guard await sessions.token(for: key) == token else { throw CancellationError() }
        }
        return try await sendWithSession(url: url, method: method, body: body, token: token, key: key, timeout: timeout)
    }

    /// Sends one session-authenticated request. A 401 retires the session it carried.
    private func sendWithSession<Response: Decodable>(
        url: URL,
        method: String,
        body: Data?,
        token: String,
        key: String,
        timeout: TimeInterval
    ) async throws -> Response {
        do {
            let request = makeRequest(url: url, method: method, body: body, token: token, timeout: timeout)
            return try await perform(request, passwordFree: false)
        } catch PortOSAPIError.authenticationRequired {
            await sessions.invalidate(token, for: key)
            throw PortOSAPIError.authenticationRequired
        }
    }

    private func openSession(baseURL: URL, password: String) async throws -> String {
        let url = try makeURL(baseURL: baseURL, path: "/api/auth/login")
        let request = makeRequest(url: url, method: "POST", body: try encoder.encode(LoginRequest(password: password)), token: nil)
        let (_, response) = try await send(request, passwordFree: false)
        guard let token = Self.sessionToken(from: response) else { throw PortOSAPIError.missingSession }
        return token
    }

    private func makeRequest(
        url: URL,
        method: String,
        body: Data?,
        token: String?,
        timeout: TimeInterval = PortOSAPIClient.defaultTimeout
    ) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        // The token is read from login's Set-Cookie header and kept per profile, never
        // in HTTPCookieStorage.shared, which would mix instances that share a host.
        request.httpShouldHandleCookies = false
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return request
    }

    private func perform<Response: Decodable>(_ request: URLRequest, passwordFree: Bool) async throws -> Response {
        let result = try await send(request, passwordFree: passwordFree)
        do {
            return try decode(result)
        } catch where Self.mayChangeData(request) {
            throw PortOSAPIError.outcomeUnknown
        }
    }

    /// Whether losing the answer leaves PortOS possibly changed. Login is a POST,
    /// but its failure means the caller's own request was never sent.
    private static func mayChangeData(_ request: URLRequest) -> Bool {
        request.httpMethod != "GET" && request.url?.path != "/api/auth/login"
    }

    private func send(_ request: URLRequest, passwordFree: Bool) async throws -> (Data, HTTPURLResponse) {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.data(for: request)
        } catch {
            if error is CancellationError || Task.isCancelled {
                throw CancellationError()
            }
            if let error = error as? PortOSAPIError { throw error }
            // These can happen after the request left. Other failures mean no connection was made.
            let afterSending: [URLError.Code] = [
                .networkConnectionLost, .timedOut, .badServerResponse, .cannotParseResponse,
                .cannotDecodeContentData, .cannotDecodeRawData
            ]
            if Self.mayChangeData(request), let code = (error as? URLError)?.code, afterSending.contains(code) {
                throw PortOSAPIError.outcomeUnknown
            }
            throw PortOSAPIError.unreachable(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse else {
            throw Self.mayChangeData(request) ? PortOSAPIError.outcomeUnknown : .invalidResponse
        }
        guard (200...299).contains(http.statusCode) else {
            // A gateway may time out, and the Tailcat proxy answers 502 itself, after
            // PortOS received the request.
            if Self.mayChangeData(request), http.statusCode == 504 || (http.statusCode == 502
                && (try? decoder.decode(ServerErrorEnvelope.self, from: data))?.error == "TAILCAT_UNREACHABLE") {
                throw PortOSAPIError.outcomeUnknown
            }
            throw Self.error(status: http.statusCode, data: data, passwordFree: passwordFree, decoder: decoder)
        }
        return (data, http)
    }

    private static func error(status: Int, data: Data, passwordFree: Bool, decoder: JSONDecoder) -> PortOSAPIError {
        let envelope = try? decoder.decode(ServerErrorEnvelope.self, from: data)
        let message = envelope?.message ?? envelope?.error ?? HTTPURLResponse.localizedString(forStatusCode: status)
        switch (status, envelope?.code) {
        case (401, _): return .authenticationRequired
        case (400, "AUTH_NOT_ENABLED"): return .instancePasswordRequired
        case (403, "HOST_CONTROL_FORBIDDEN") where passwordFree: return .instancePasswordRequired
        case (403, let code): return .forbidden(code: code, message: message)
        case (409, "CURSOR_EXPIRED"): return .reviewCursorExpired
        case (429, "AUTH_RATE_LIMITED"): return .rateLimited(message)
        default: return .server(status: status, message: message)
        }
    }

    private func decode<Response: Decodable>(_ result: (Data, HTTPURLResponse)) throws -> Response {
        do {
            return try decoder.decode(Response.self, from: result.0)
        } catch {
            throw PortOSAPIError.decoding(error.localizedDescription)
        }
    }

    private func makeURL(baseURL: URL, path: String, queryItems: [URLQueryItem]? = nil) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            throw PortOSAPIError.invalidResponse
        }
        components.path = path
        if let queryItems {
            components.queryItems = queryItems
            // A literal plus in an opaque cursor is data, even for form-style parsers.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw PortOSAPIError.invalidResponse }
        return url
    }
}

private struct ActionRequest: Encodable { let args: [String: JSONValue] }
private struct DailyLogRequest: Encodable { let text: String; let source: String }
private struct RenameRequest: Encodable { let name: String }
private struct CreateTaskRequest: Encodable {
    let description: String
    let type: String
    let targetInstanceID: String?

    enum CodingKeys: String, CodingKey {
        case description, type
        case targetInstanceID = "targetInstanceId"
    }
}
private struct LoginRequest: Encodable { let password: String }
private struct ServerErrorEnvelope: Decodable { let error: String?; let message: String?; let code: String? }
