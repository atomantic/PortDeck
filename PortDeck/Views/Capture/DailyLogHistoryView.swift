import SwiftUI

struct DailyLogHistoryView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var model = DailyLogHistoryModel()
    @State private var date: Date
    @State private var confirmResend = false
    @Bindable var composer: CaptureComposerModel
    let instances: [PortOSInstance]

    init(instances: [PortOSInstance], composer: CaptureComposerModel, initialDate: Date) {
        self.instances = instances
        self.composer = composer
        _date = State(initialValue: initialDate)
    }

    private var instance: PortOSInstance? {
        instances.first { $0.localID == appState.selectedInstanceID } ?? instances.first
    }

    var body: some View {
        NavigationStack {
            Form {
                if let instance {
                    Section { ActiveInstancePicker(instances: instances) }
                    if model.route != instance.route {
                        ProgressView("Loading entries…")
                    } else if let selectedDate = model.selectedDate {
                        detail(selectedDate, from: instance)
                    } else {
                        dates(from: instance)
                    }
                } else {
                    Text("Choose a PortOS instance in Fleet.")
                }
            }
            .navigationTitle("Daily Log history")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if model.selectedDate != nil {
                        Button("All dates", systemImage: "chevron.left") { model.showHistory() }
                            .disabled(composer.isSubmitting)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: instance?.route) {
                model.selectTarget(instance?.route)
                if let instance { await loadMore(from: instance) }
            }
        }
    }

    @ViewBuilder
    private func dates(from instance: PortOSInstance) -> some View {
        Section("Choose a date") {
            DatePicker("Log date", selection: $date, displayedComponents: .date)
            Button("View day") { open(CaptureComposerModel.dateString(date), from: instance) }
                .accessibilityIdentifier("daily-log-view-day")
        }

        Section("Recent entries") {
            ForEach(model.records) { record in
                Button {
                    open(record.date, from: instance)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(record.date).foregroundStyle(.primary)
                            Text("\(record.segmentCount) segments")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("daily-log-day-\(record.date)")
            }
            if let error = model.pageError {
                InlineMessage(text: error, kind: .error)
            }
            if model.isLoadingPage {
                ProgressView("Loading entries…")
            } else if model.hasMore {
                Button(model.pageError == nil ? "Load more" : "Try again") {
                    Task { await loadMore(from: instance) }
                }
                .accessibilityIdentifier("daily-log-load-more")
            } else if model.records.isEmpty {
                Text("No Daily Log entries yet.").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func detail(_ date: String, from instance: PortOSInstance) -> some View {
        Section(date) {
            if let day = model.day {
                let content = day.entry.objectValue?["content"]?.stringValue ?? day.entry.stringValue
                if let content, !content.isEmpty {
                    Text(content)
                        .textSelection(.enabled)
                        .accessibilityIdentifier("daily-log-content")
                } else {
                    Text("No entry for this date.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("daily-log-empty-day")
                }
            } else if let error = model.dayError {
                InlineMessage(text: error, kind: .error)
                Button("Try again") { open(date, from: instance) }
            } else {
                ProgressView("Loading entry…")
            }
        }
        if model.day != nil {
            Section("Append to \(date)") {
                TextEditor(text: $composer.text)
                    .frame(minHeight: 100)
                    .accessibilityLabel("Daily Log draft")
                    .accessibilityIdentifier("daily-log-draft")
                Button {
                    if composer.needsSendConfirmation(to: instance, destination: .dailyLog,
                                                      date: appState.dailyLogCaptureDate, displayedDay: date) {
                        confirmResend = true
                    } else {
                        append(to: instance)
                    }
                } label: {
                    if composer.isSubmitting {
                        ProgressView("Appending…")
                    } else {
                        Label("Append to \(instance.displayName)", systemImage: "text.badge.plus")
                    }
                }
                .disabled(composer.isSubmitting || composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("daily-log-append")
                .confirmationDialog("Send this again?", isPresented: $confirmResend, titleVisibility: .visible) {
                    Button("Send again") { append(to: instance) }
                }
                if let message = model.appendMessage {
                    InlineMessage(text: message.0, kind: message.1)
                }
            }
        }
    }

    private func append(to instance: PortOSInstance) {
        Task {
            await model.append(using: composer, captureDate: appState.dailyLogCaptureDate,
                               to: instance, api: appState.api, credentials: appState.credentials)
        }
    }

    private func open(_ date: String, from instance: PortOSInstance) {
        Task {
            await model.loadDay(date, from: instance, api: appState.api, credentials: appState.credentials)
        }
    }

    private func loadMore(from instance: PortOSInstance) async {
        await model.loadMore(from: instance, api: appState.api, credentials: appState.credentials)
    }
}
