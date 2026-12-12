import Foundation

private struct SharedCapturePayload: Encodable {
    let text: String
    let note: String?
}

private struct SharedCaptureReceipt: Decodable {
    struct InboxLog: Decodable { let id: String }
    let inboxLog: InboxLog
    let message: String?
}

extension PortOSAPIClient {
    func captureShared(_ draft: SharedDraft, baseURL: URL, password: String?) async throws -> String {
        let body = try JSONEncoder().encode(SharedCapturePayload(text: draft.text, note: draft.note))
        let receipt: SharedCaptureReceipt = try await request(
            baseURL: baseURL, path: "/api/brain/capture", method: "POST", password: password, body: body
        )
        guard !receipt.inboxLog.id.isEmpty else { throw ShareError.invalidReceipt }
        return receipt.message ?? "Captured in Brain."
    }
}

@MainActor
@Observable
final class SharedCapture {
    private(set) var draft: SharedDraft
    private(set) var sending = false
    private(set) var receipt: String?
    private(set) var failure: String?

    init(_ draft: SharedDraft) { self.draft = draft }

    func send(to destination: PortOSInstance.Route, lookup: () -> PortOSInstance?,
              api: PortOSAPIClient, credentials: any CredentialStore, store: SharedDraftStore = .live) async {
        guard !sending, receipt == nil else { return }
        sending = true
        failure = nil
        defer { sending = false }
        do {
            guard lookup()?.route == destination else { throw ShareError.unavailable }
            try await store.markAttempt(draft)
            guard let instance = lookup(), instance.route == destination, !instance.isDeleted,
                  let url = instance.baseURL, !draft.expired else { throw ShareError.unavailable }
            let name = instance.displayName
            let password = try credentials.password(for: destination.id)
            draft.attempted = true
            let message = try await api.captureShared(draft, baseURL: url, password: password)
            receipt = "\(name) · \(message)"
            do { try await store.discard(draft.id) }
            catch { failure = "Sent, but local cleanup failed. Discard this draft if it appears again." }
        } catch {
            failure = error.localizedDescription
        }
    }
}
