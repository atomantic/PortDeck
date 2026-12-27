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

    private struct Target: Equatable {
        let profileID: UUID?
        let endpoint: String?
        let destination: CaptureDestination
        let day: String?

        init(profileID: UUID?, endpoint: String?, destination: CaptureDestination, day: String) {
            self.profileID = profileID
            self.endpoint = endpoint
            self.destination = destination
            // The date only says where a Daily Log entry goes.
            self.day = destination == .dailyLog ? day : nil
        }

        init(_ selection: Selection) {
            self.init(profileID: selection.profileID, endpoint: selection.endpoint,
                      destination: selection.destination, day: CaptureComposerModel.dateString(selection.date))
        }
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
            // Surrounding whitespace is not sent, so changing it is not an edit.
            if text.trimmingCharacters(in: .whitespacesAndNewlines) != unconfirmed?.text { unconfirmed = nil }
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
        didSet {
            guard selection != oldValue else { return }
            ownership.draftDidChange()
            // A restored draft has no known target, so only an edit releases it.
            if let oldValue, let selection, unconfirmed?.targets.contains(nil) == false,
               Target(oldValue) != Target(selection) {
                unconfirmed = nil
            }
        }
    }
    private(set) var acceptedCapture: AcceptedCapture?
    private var ownership = ComposerSubmissionOwnership()
    var isSubmitting: Bool { ownership.isSubmitting }
    private(set) var message: (String, InlineMessage.Kind)?
    private var draftStore: CaptureDraftStore?
    // Set once the stored item has been read or replaced. Until then an empty
    // editor must not delete a draft that has not been restored yet.
    private var ownsStoredDraft = false
    // The text of the request in flight; newer edits are not marked as sent.
    private var textBeingSent: String?
    // Submitted text that may already be saved, and where it went; sending it there
    // again needs confirmation. A nil target (restored draft) matches any.
    private var unconfirmed: (text: String, targets: [Target?])?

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
            if draft.sendInProgress {
                unconfirmed = (text.trimmingCharacters(in: .whitespacesAndNewlines), [nil])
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
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            try draftStore.save(CaptureDraft(
                text: text,
                destination: selection?.destination ?? .brain,
                usedDictation: usedDictation,
                sendInProgress: textBeingSent == trimmed
                    || unconfirmed?.text == trimmed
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

    /// Whether sending the current draft there could save it a second time.
    func needsSendConfirmation(
        to instance: PortOSInstance,
        destination: CaptureDestination,
        date: Date,
        displayedDay: String? = nil
    ) -> Bool {
        guard let unconfirmed,
              unconfirmed.text == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        let target = Target(profileID: instance.localID, endpoint: instance.baseURLString,
                            destination: destination, day: displayedDay ?? Self.dateString(date))
        return unconfirmed.targets.contains { $0 == nil || $0 == target }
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
        let target = Target(profileID: profileID, endpoint: instance.baseURLString,
                            destination: destination, day: submittedDate)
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
                // PortOS accepted the append but did not confirm this day.
                guard response.date == submittedDate else { throw PortOSAPIError.outcomeUnknown }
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
            unconfirmed = nil
            if ownership.ownsDraft(submission), instance.route == route {
                text = ""
                transcript = ""
                usedDictation = false
            }
            return refreshedDay
        } catch {
            guard ownership.ownsRequest(submission) else { return nil }
            if error as? PortOSAPIError == .outcomeUnknown {
                // Text edited during the request has not been sent.
                if text.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed {
                    unconfirmed = (trimmed, (unconfirmed?.targets ?? []) + [target])
                }
                let place = destination == .dailyLog ? "Daily Log" : "Brain"
                message = ("No confirmation from \(profileName). This may already be saved. Check \(place) before sending again.", .error)
            } else {
                message = (error.portOSDescription(instanceName: profileName), .error)
            }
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

    nonisolated static func dateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
