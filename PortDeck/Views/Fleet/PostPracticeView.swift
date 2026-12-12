import SwiftData
import SwiftUI

struct PostPracticeView: View {
    let instance: PortOSInstance

    @Environment(AppState.self) private var appState
    @State private var session: PostPracticeSession?
    @State private var answer = ""
    @State private var progress: (route: PortOSInstance.Route, value: PostPracticeProgress)?
    @State private var progressError: String?
    @State private var practiceError: String?
    @State private var savedMessage: String?
    @State private var isStarting = false
    @State private var isDiscardPromptPresented = false
    @State private var refreshID = UUID()
    @State private var visible = false

    private let layout = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
    private var pending: PendingPostPractice? { appState.postPracticeRuns.pending[instance.localID] }
    private var canUseProfile: Bool { !instance.isDeleted && instance.modelContext != nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(instance.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                if let pending {
                    summary(pending, staged: true)
                } else if let session {
                    sessionContent(session)
                } else {
                    recentProgress
                    startPanel
                    if !appState.isOfflineDemo { PostPracticeReminderPanel(instance: instance) }
                }
                if let practiceError { InlineMessage(text: practiceError, kind: .error) }
                if let savedMessage { InlineMessage(text: savedMessage, kind: .success) }
            }
            .padding(16)
        }
        .background(Color.portCanvas.ignoresSafeArea())
        .navigationTitle("POST Practice")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await loadProgress(for: instance.route) }
        .onAppear { visible = true }
        .onDisappear { visible = false }
        .task(id: ProgressRequest(route: instance.route, refreshID: refreshID)) {
            await loadProgress(for: instance.route)
        }
        .confirmationDialog("Discard practice?", isPresented: $isDiscardPromptPresented, titleVisibility: .visible) {
            Button("Discard", role: .destructive) {
                if let pending { appState.postPracticeRuns.discard(pending) }
                session = nil
                answer = ""
                practiceError = nil
                refreshID = UUID()
            }
        }
    }

    private var recentProgress: some View {
        PortPanel {
            VStack(alignment: .leading, spacing: 8) {
                Label("Recent Practice", systemImage: "chart.bar.xaxis")
                    .font(.headline)
                if let progress, progress.route == instance.route {
                    Text("\(progress.value.totals.practiceEntries) practice entries")
                        .font(.title2.weight(.semibold))
                        .accessibilityIdentifier("postPractice.progressCount")
                    Text("Past \(PortOSAPIClient.practiceProgressDays) days")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if let progressError {
                    InlineMessage(text: progressError, kind: .error)
                    Button("Refresh Progress") { refreshID = UUID() }
                        .buttonStyle(.bordered)
                } else if progress?.route != instance.route {
                    ProgressView("Loading progress…")
                }
            }
        }
    }

    private var startPanel: some View {
        PortPanel {
            VStack(alignment: .leading, spacing: 10) {
                Text("Multiplication")
                    .font(.headline)
                Text("Solve a short set of questions and save your result to \(instance.displayName).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button {
                    Task { await start() }
                } label: {
                    Label(isStarting ? "Loading Drill…" : "Start Multiplication", systemImage: "multiply")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("postPractice.start")
                .disabled(isStarting || !canUseProfile)
            }
        }
    }

    @ViewBuilder
    private func sessionContent(_ session: PostPracticeSession) -> some View {
        if session.route != instance.route || !canUseProfile {
            InlineMessage(text: routeChangedMessage(session.profileName), kind: .error)
            discardButton
        } else if let result = try? PendingPostPractice(session: session) {
            summary(result, staged: false)
        } else if let question = session.currentQuestion {
            PortPanel {
                VStack(spacing: 16) {
                    Text("Question \(session.questionNumber) of \(session.drill.questions.count)")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(question.prompt.replacingOccurrences(of: " x ", with: " × "))
                        .font(.largeTitle.weight(.semibold).monospacedDigit())
                        .accessibilityIdentifier("postPractice.question")
                    Text(answer.isEmpty ? "Enter answer" : answer)
                        .font(.title2.monospacedDigit())
                        .foregroundStyle(answer.isEmpty ? .secondary : .primary)
                        .accessibilityLabel(answer.isEmpty ? "Enter answer" : "Answer: \(answer)")
                        .accessibilityIdentifier("postPractice.answer")
                    LazyVGrid(columns: layout, spacing: 6) {
                        ForEach(1...9, id: \.self) { keypadDigit($0) }
                        Color.clear.accessibilityHidden(true)
                        keypadDigit(0)
                        Button {
                            if !answer.isEmpty { answer.removeLast() }
                        } label: {
                            Image(systemName: "delete.left").frame(maxWidth: .infinity, minHeight: 48)
                        }
                        .buttonStyle(.bordered)
                        .disabled(answer.isEmpty)
                        .accessibilityLabel("Delete Digit")
                    }
                    Button {
                        if let value = Int(answer) {
                            self.session?.record(answer: value)
                            answer = ""
                        }
                    } label: {
                        Text("Submit Answer").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(Int(answer) == nil)
                    .accessibilityIdentifier("postPractice.checkAnswer")
                }
            }
            discardButton
        }
    }

    private func keypadDigit(_ digit: Int) -> some View {
        Button {
            if answer.count < 16 { answer.append(String(digit)) }
        } label: {
            Text(digit, format: .number)
                .font(.title2.monospacedDigit())
                .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(.bordered)
        .accessibilityIdentifier("postPractice.digit.\(digit)")
    }

    private func summary(_ run: PendingPostPractice, staged: Bool) -> some View {
        let sending = appState.postPracticeRuns.submitting.contains(run.id)
        let canSave = run.route == instance.route && canUseProfile
        return PortPanel {
            VStack(alignment: .leading, spacing: 12) {
                Text("Drill Complete").font(.headline)
                Text("\(run.correctCount) of \(run.questionCount) correct")
                    .font(.title2.weight(.semibold))
                    .accessibilityIdentifier("postPractice.summary")
                Text("Elapsed time \(Duration.seconds(run.elapsedSeconds).formatted(.units(allowed: [.minutes, .seconds], fractionalPart: .show(length: 1))))")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if !canSave {
                    InlineMessage(text: routeChangedMessage(run.profileName), kind: .error)
                } else {
                    Text("Save to \(run.profileName)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Button {
                    Task { await save(run, staged: staged) }
                } label: {
                    Text(sending ? "Saving…" : staged ? "Retry Save" : "Save Practice")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("postPractice.save")
                .disabled(sending || !canSave)
                discardButton.disabled(sending)
            }
        }
    }

    private var discardButton: some View {
        Button("Discard Practice", role: .destructive) { isDiscardPromptPresented = true }
            .accessibilityIdentifier("postPractice.discard")
    }

    private func routeChangedMessage(_ name: String) -> String {
        "This drill belongs to the original endpoint for \(name). Restore that endpoint to continue or discard the drill."
    }

    private func loadProgress(for route: PortOSInstance.Route) async {
        guard pending == nil else { return }
        guard canUseProfile, let url = instance.baseURL else {
            progressError = "This profile is unavailable."
            return
        }
        let name = instance.displayName
        progressError = nil
        do {
            let password = try appState.credentials.password(for: route.id)
            let result = try await appState.api.postPracticeProgress(baseURL: url, password: password)
            guard !Task.isCancelled, canUseProfile, instance.route == route else { return }
            progress = (route, result)
        } catch {
            guard !Task.isCancelled, canUseProfile, instance.route == route else { return }
            progressError = error.postPracticeDescription(instanceName: name)
        }
    }

    private func start() async {
        guard !isStarting, session == nil, pending == nil, visible,
              canUseProfile, let url = instance.baseURL else { return }
        let route = instance.route
        let name = instance.displayName
        isStarting = true
        practiceError = nil
        savedMessage = nil
        defer { isStarting = false }
        do {
            let password = try appState.credentials.password(for: route.id)
            let drill = try await appState.api.startPostMultiplication(baseURL: url, password: password)
            guard visible, canUseProfile, instance.route == route else { return }
            session = PostPracticeSession(route: route, profileName: name, drill: drill)
        } catch {
            guard visible, canUseProfile, instance.route == route else { return }
            practiceError = error.postPracticeDescription(instanceName: name)
        }
    }

    private func save(_ run: PendingPostPractice, staged: Bool) async {
        guard visible, canUseProfile, run.route == instance.route else { return }
        if !staged {
            guard appState.postPracticeRuns.stage(run, for: instance.route) else { return }
            session = nil
        }
        practiceError = nil
        do {
            let password = try appState.credentials.password(for: run.profileID)
            let confirmed = try await appState.postPracticeRuns.submit(
                run, for: instance.route, api: appState.api, password: password
            )
            guard confirmed, visible, canUseProfile, instance.route == run.route else { return }
            savedMessage = "Practice saved to \(run.profileName)."
            refreshID = UUID()
        } catch {
            guard visible, canUseProfile, instance.route == run.route else { return }
            practiceError = error.postPracticeDescription(instanceName: run.profileName)
        }
    }

    private struct ProgressRequest: Hashable {
        let route: PortOSInstance.Route
        let refreshID: UUID
    }
}

private struct PostPracticeReminderPanel: View {
    let instance: PortOSInstance

    @Environment(AppState.self) private var appState
    @State private var time = AppState.reminderTime(minutes: 19 * 60, on: .now)
    @State private var message: String?

    private var settings: PostPracticeReminderSettings { appState.postPracticeReminder }
    private var isSetHere: Bool { settings.configuration?.destination.profileID == instance.localID }

    var body: some View {
        PortPanel {
            VStack(alignment: .leading, spacing: 10) {
                Label("Daily Practice Reminder", systemImage: "bell")
                    .font(.headline)
                if let configuration = settings.configuration, !isSetHere {
                    Text("The reminder currently opens \(configuration.destination.profileName).")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                DatePicker("Reminder Time", selection: $time, displayedComponents: .hourAndMinute)
                    .accessibilityIdentifier("postPractice.reminderTime")
                Button(isSetHere ? "Update Reminder" : "Set Reminder for \(instance.displayName)") {
                    let destination = PostPracticeReminderDestination(
                        profileID: instance.localID, profileName: instance.displayName
                    )
                    Task {
                        message = nil
                        do { try await settings.set(destination: destination, time: time) }
                        catch { message = error.localizedDescription }
                    }
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("postPractice.setReminder")
                if isSetHere {
                    Button("Turn Off Reminder", role: .destructive) {
                        message = nil
                        settings.remove(for: instance.localID)
                    }
                }
                if let message { InlineMessage(text: message, kind: .error) }
            }
            .disabled(settings.isUpdating)
            .onAppear {
                if isSetHere, let minutes = settings.configuration?.minutes {
                    time = AppState.reminderTime(minutes: minutes, on: .now)
                }
            }
        }
    }
}
