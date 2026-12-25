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
        didSet { if text != oldValue { ownership.draftDidChange() } }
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
        defer { ownership.finish(submission) }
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
