import AVFoundation
import Foundation
import Observation
import Speech

@MainActor
@Observable
final class DictationController {
    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private var audioObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var sceneActiveContinuations: [UUID: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    private let recognizer = SFSpeechRecognizer(locale: .current)
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var initialText = ""
    private var hasInputTap = false
    private var sessionID: UUID?
    private var audioSessionActive = false
    @ObservationIgnored private var isSceneActive = true
    var isStarting: Bool { sessionID != nil && !isRecording }

    private(set) var transcript: String?
    var isRecording = false
    var errorMessage: String?

    init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
    }

    deinit {
        for observer in audioObservers {
            notificationCenter.removeObserver(observer)
        }
    }

    func toggle(initialText: String) async {
        if isRecording { stop() }
        else { await start(initialText: initialText) }
    }

    func start(initialText: String) async {
        let id = resetForNewSession(initialText: initialText)
        defer { if sessionID == id && !isRecording { sessionID = nil } }

        let speechAllowed = await requestSpeechAuthorization()
        guard sessionID == id, !Task.isCancelled else { return }
        guard speechAllowed else {
            errorMessage = "Speech Recognition permission is required for dictation."
            return
        }
        let microphoneAllowed = await requestMicrophoneAuthorization()
        guard sessionID == id, !Task.isCancelled else { return }
        guard microphoneAllowed else {
            errorMessage = "Microphone permission is required for dictation."
            return
        }
        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "Speech recognition is not available right now."
            return
        }
        guard recognizer.supportsOnDeviceRecognition else {
            errorMessage = "On-device dictation is not available for the current language. You can still type this capture."
            return
        }

        await waitUntilSceneActive(sessionID: id)
        guard isSceneActive, sessionID == id, !Task.isCancelled else { return }

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true)
            audioSessionActive = true
            installAudioObservers(for: id)

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = true
            self.request = request

            let engine = AVAudioEngine()
            audioEngine = engine
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                errorMessage = "No microphone input is available."
                stop()
                return
            }
            input.installTap(onBus: 0, bufferSize: 1_024, format: format) { [weak request] buffer, _ in
                request?.append(buffer)
            }
            hasInputTap = true
            engine.prepare()
            try engine.start()
            isRecording = true

            task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                let spoken = result?.bestTranscription.formattedString
                let isFinal = result?.isFinal ?? false
                let errorDescription = error?.localizedDescription
                Task { @MainActor in
                    self?.handleRecognitionUpdate(
                        sessionID: id,
                        spoken: spoken,
                        isFinal: isFinal,
                        errorDescription: errorDescription
                    )
                }
            }
        } catch {
            errorMessage = error.localizedDescription
            stop()
        }
    }

    func stop() {
        // Invalidate both suspended permission prompts and late recognition callbacks.
        sessionID = nil
        resumeAllSceneActiveContinuations()
        if let engine = audioEngine {
            if engine.isRunning { engine.stop() }
            if hasInputTap {
                engine.inputNode.removeTap(onBus: 0)
                hasInputTap = false
            }
            audioEngine = nil
        } else {
            hasInputTap = false
        }
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        isRecording = false
        if audioSessionActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            audioSessionActive = false
        }
        removeAudioObservers()
    }

    func setSceneActive(_ active: Bool) {
        isSceneActive = active
        if active {
            resumeAllSceneActiveContinuations()
        }
    }

    @discardableResult
    func activateRecordingSession(initialText: String = "") -> UUID {
        let id = resetForNewSession(initialText: initialText)
        audioEngine = AVAudioEngine()
        installAudioObservers(for: id)
        isRecording = true
        return id
    }

    func handleAudioInterruptionBegan(for id: UUID) {
        guard sessionID == id else { return }
        stop()
    }

    func handleMediaServicesReset(for id: UUID) {
        guard sessionID == id else { return }
        stop()
    }

    var hasActiveAudioEngine: Bool { audioEngine != nil }

    func handleRecognitionUpdate(sessionID id: UUID, spoken: String?, isFinal: Bool, errorDescription: String?) {
        guard sessionID == id else { return }
        if let spoken {
            transcript = initialText.isEmpty ? spoken : "\(initialText) \(spoken)"
            if isFinal { stop() }
        }
        if let errorDescription, isRecording {
            errorMessage = errorDescription
            stop()
        }
    }

    private func resetForNewSession(initialText: String) -> UUID {
        stop()
        let id = UUID()
        sessionID = id
        errorMessage = nil
        transcript = nil
        self.initialText = initialText.trimmingCharacters(in: .whitespacesAndNewlines)
        return id
    }

    private func waitUntilSceneActive(sessionID id: UUID) async {
        while !isSceneActive, sessionID == id, !Task.isCancelled {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if isSceneActive || sessionID != id || Task.isCancelled {
                        continuation.resume()
                    } else {
                        sceneActiveContinuations[id] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.resumeSceneActiveContinuation(for: id)
                }
            }
        }
    }

    private func resumeSceneActiveContinuation(for id: UUID) {
        sceneActiveContinuations.removeValue(forKey: id)?.resume()
    }

    private func resumeAllSceneActiveContinuations() {
        let pending = sceneActiveContinuations
        sceneActiveContinuations.removeAll()
        for continuation in pending.values {
            continuation.resume()
        }
    }

    private func installAudioObservers(for id: UUID) {
        removeAudioObservers()
        let interruptionObserver = notificationCenter.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let rawValue = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue,
                  AVAudioSession.InterruptionType(rawValue: rawValue) == .began else {
                return
            }
            Self.runOnMainActor {
                self?.handleAudioInterruptionBegan(for: id)
            }
        }
        let resetObserver = notificationCenter.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Self.runOnMainActor {
                self?.handleMediaServicesReset(for: id)
            }
        }
        audioObservers = [interruptionObserver, resetObserver]
    }

    private func removeAudioObservers() {
        for observer in audioObservers {
            notificationCenter.removeObserver(observer)
        }
        audioObservers.removeAll()
    }

    private nonisolated static func runOnMainActor(_ action: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(action)
        } else {
            Task { @MainActor in action() }
        }
    }

    private func requestSpeechAuthorization() async -> Bool {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        return status == .authorized
    }

    private func requestMicrophoneAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
        }
    }
}
