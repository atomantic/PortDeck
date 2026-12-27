import Foundation
import Observation

@MainActor
@Observable
final class CaptureComposerModel {
    struct Selection: Equatable {
        let profileID: UUID?
        let destination: CaptureDestination
        let date: Date
        var endpoint: String? = nil
    }

    struct AcceptedCapture {
        let profileID: UUID
        let profileName: String
        let destination: CaptureDestination
        let date: String
        let summary: String

        var attribution: String {
            let target = destination == .dailyLog ? "Daily Log for \(date)" : "Brain"
            return "\(profileName) · \(target)"
        }
    }

    var text = DemoMode.isEnabled ? DemoData.captureText : "" {
        didSet {
            if text != oldValue { ownership.draftDidChange() }
            if text.isEmpty { mayHaveBeenSent = false }
            // Sent or cleared text is removed now, not at the next background save.
            if text != oldValue, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { try? writeDraft() }
        }
    }
    var transcript = "" {
        didSet { if transcript != oldValue { ownership.draftDidChange() } }
    }
    var usedDictation = false {
        didSet { if usedDictation != oldValue { ownership.draftDidChange() } }
    }
    var selection: Selection? {
        didSet { if selection != oldValue { ownership.draftDidChange() } }
    }
    private(set) var acceptedCapture: AcceptedCapture?
    private var ownership = ComposerSubmissionOwnership()
    var isSubmitting: Bool { ownership.isSubmitting }
    private(set) var message: (String, InlineMessage.Kind)?
    private var draftStore: CaptureDraftStore?
    // Set once the stored item has been read or replaced. Until then an empty
    // editor must not delete a draft that has not been restored yet.
    private var ownsStoredDraft = false
    private var mayHaveBeenSent = false
    // The text of the request in flight; newer edits are not marked as sent.
    private var textBeingSent: String?

    /// Restores the stored draft into an empty editor and returns its destination.
    /// A nil store (demo and in-memory launches) disables persistence. A failed
    /// read is retried on the next call.
    func restoreDraft(from store: CaptureDraftStore?) -> CaptureDestination? {
        draftStore = store
        guard !ownsStoredDraft, let store else { return nil }
        do {
            let draft = try store.load()
            ownsStoredDraft = true
            guard let draft, text.isEmpty else { return nil }
            text = draft.text
            usedDictation = draft.usedDictation
            mayHaveBeenSent = draft.sendInProgress
            if mayHaveBeenSent {
                message = ("This draft may already have been sent. Check PortOS before sending it again.", .info)
            }
            return draft.destination
        } catch {
            return nil
        }
    }

    func saveDraft() {
        do {
            try writeDraft()
        } catch {
            message = ("Couldn’t save this draft on this device. It may be lost if PortOS closes.", .error)
        }
    }

    private func writeDraft() throws {
        guard let draftStore else { return }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if ownsStoredDraft { try draftStore.clear() }
        } else {
            try draftStore.save(CaptureDraft(
                text: text,
                destination: selection?.destination ?? .brain,
                usedDictation: usedDictation,
                sendInProgress: mayHaveBeenSent
                    || textBeingSent == text.trimmingCharacters(in: .whitespacesAndNewlines)
            ))
            ownsStoredDraft = true
        }
    }

    // Dictation flows into the composer only. Clearing a submitted transcript must
    // never feed back through the controller and replace a newer typed draft.
    func receiveTranscript(_ value: String) {
        transcript = value
        text = value
    }

    func submit(
        to instance: PortOSInstance,
        destination: CaptureDestination,
        date: Date,
        api: PortOSAPIClient,
        credentials: any CredentialStore
    ) async {
        _ = await submit(to: instance, destination: destination, date: date, displayedDay: nil,
                         api: api, credentials: credentials)
    }

    func append(
        to instance: PortOSInstance,
        captureDate: Date,
        displayedDay: String,
        api: PortOSAPIClient,
        credentials: any CredentialStore
    ) async -> DailyLogResponse? {
        await submit(to: instance, destination: .dailyLog, date: captureDate, displayedDay: displayedDay,
                     api: api, credentials: credentials)
    }

    private func submit(
        to instance: PortOSInstance,
        destination: CaptureDestination,
        date: Date,
        displayedDay: String?,
        api: PortOSAPIClient,
        credentials: any CredentialStore
    ) async -> DailyLogResponse? {
        guard let baseURL = instance.baseURL, !isSubmitting else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        selection = Selection(profileID: instance.localID, destination: destination, date: date, endpoint: instance.baseURLString)
        guard let submission = ownership.begin() else { return nil }
        let route = instance.route
        let profileID = instance.localID
        let profileName = instance.displayName
        let submittedDate = displayedDay ?? Self.dateString(date)
        let submittedDictation = usedDictation
        message = nil
        acceptedCapture = nil
        textBeingSent = trimmed
        // Written before and after the request: a launch that finds it still in
        // progress warns, and sent text is removed. A failed write must not block Send.
        try? writeDraft()
        defer {
            ownership.finish(submission)
            textBeingSent = nil
            try? writeDraft()
        }
        do {
            let password = try credentials.password(for: profileID)
            var refreshedDay: DailyLogResponse?
            let summary: String
            switch destination {
            case .brain:
                let response = try await api.invokeAction(
                    id: "brain_capture",
                    arguments: ["text": .string(trimmed)],
                    baseURL: baseURL,
                    password: password
                )
                guard ownership.ownsRequest(submission), accept(response) else { return nil }
                summary = response.result.summary ?? "Captured to Brain."
            case .dailyLog:
                let response = try await api.appendDailyLog(
                    text: trimmed, date: submittedDate, source: submittedDictation ? "voice" : "text",
                    baseURL: baseURL, password: password
                )
                guard response.date == submittedDate else { throw PortOSAPIError.invalidResponse }
                refreshedDay = response
                summary = "Added to the daily log for \(submittedDate)."
            }
            guard ownership.ownsRequest(submission) else { return nil }
            acceptedCapture = AcceptedCapture(
                profileID: profileID,
                profileName: profileName,
                destination: destination,
                date: submittedDate,
                summary: summary
            )
            message = (summary, .success)
            mayHaveBeenSent = false
            if ownership.ownsDraft(submission), instance.route == route {
                text = ""
                transcript = ""
                usedDictation = false
            }
            return refreshedDay
        } catch {
            guard ownership.ownsRequest(submission) else { return nil }
            message = (error.portOSDescription(instanceName: profileName), .error)
            return nil
        }
    }

    private func accept(_ response: PaletteActionResponse) -> Bool {
        guard response.ok, response.result.okFlag != false else {
            let summary = response.result.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
            message = (summary.flatMap { $0.isEmpty ? nil : $0 } ?? "Could not capture to Brain.", .error)
            return false
        }
        return true
    }

    static func dateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
