import AVFoundation
import Foundation
import Observation
import Speech

@MainActor
@Observable
final class DictationController {
    struct RecognitionEvent: Sendable {
        let spoken: String?
        let isFinal: Bool
        let errorDescription: String?
    }

    struct ActiveCapture: Sendable {
        let stop: @MainActor @Sendable () -> Void
    }

    @MainActor
    private final class LiveCapture {
        var audioSessionActive = false
        var engine: AVAudioEngine?
        var hasInputTap = false
        var request: SFSpeechAudioBufferRecognitionRequest?
        var task: SFSpeechRecognitionTask?

        func stop() {
            if let activeEngine = engine {
                if activeEngine.isRunning { activeEngine.stop() }
                if hasInputTap {
                    activeEngine.inputNode.removeTap(onBus: 0)
                    hasInputTap = false
                }
                engine = nil
            }
            request?.endAudio()
            task?.cancel()
            request = nil
            task = nil
            if audioSessionActive {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                audioSessionActive = false
            }
        }
    }

    private final class RecognitionEventQueue: @unchecked Sendable {
        private let lock = NSLock()
        private var isReady = false
        private var isDrainScheduled = false
        private var events: [RecognitionEvent] = []

        func enqueue(_ event: RecognitionEvent) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            events.append(event)
            guard isReady else { return false }
            if !isDrainScheduled {
                isDrainScheduled = true
                return true
            }
            return Thread.isMainThread
        }

        func markReady() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            isReady = true
            guard !events.isEmpty, !isDrainScheduled else { return false }
            isDrainScheduled = true
            return true
        }

        func popNext() -> RecognitionEvent? {
            lock.lock()
            defer { lock.unlock() }
            if events.isEmpty {
                isDrainScheduled = false
                return nil
            }
            return events.removeFirst()
        }
    }

    private final class SessionInvalidationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var invalidated = false

        var isInvalidated: Bool {
            lock.lock()
            defer { lock.unlock() }
            return invalidated
        }

        func invalidate() {
            lock.lock()
            invalidated = true
            lock.unlock()
        }
    }

    struct Backend {
        let requestSpeechAuthorization: @Sendable () async -> Bool
        let requestMicrophoneAuthorization: @Sendable () async -> Bool
        let isRecognizerAvailable: @MainActor () -> Bool
        let supportsOnDeviceRecognition: @MainActor () -> Bool
        let startCapture: @MainActor (_ onEvent: @escaping @Sendable (RecognitionEvent) -> Void) throws -> ActiveCapture

        static func live() -> Backend {
            let recognizer = SFSpeechRecognizer(locale: .current)
            return Backend(
                requestSpeechAuthorization: {
                    let status = await withCheckedContinuation { continuation in
                        SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
                    }
                    return status == .authorized
                },
                requestMicrophoneAuthorization: {
                    await withCheckedContinuation { continuation in
                        AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) }
                    }
                },
                isRecognizerAvailable: {
                    recognizer?.isAvailable ?? false
                },
                supportsOnDeviceRecognition: {
                    recognizer?.supportsOnDeviceRecognition ?? false
                },
                startCapture: { onEvent in
                    guard let recognizer else {
                        throw NSError(
                            domain: "DictationController",
                            code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "Speech recognition is not available right now."]
                        )
                    }
                    let session = AVAudioSession.sharedInstance()
                    let capture = LiveCapture()

                    do {
                        try session.setCategory(.record, mode: .measurement)
                        try session.setActive(true)
                        capture.audioSessionActive = true

                        let recognitionRequest = SFSpeechAudioBufferRecognitionRequest()
                        recognitionRequest.shouldReportPartialResults = true
                        recognitionRequest.requiresOnDeviceRecognition = true
                        capture.request = recognitionRequest

                        let audioEngine = AVAudioEngine()
                        capture.engine = audioEngine
                        let input = audioEngine.inputNode
                        let format = input.outputFormat(forBus: 0)
                        guard format.sampleRate > 0, format.channelCount > 0 else {
                            throw NSError(
                                domain: "DictationController",
                                code: 1,
                                userInfo: [NSLocalizedDescriptionKey: "No microphone input is available."]
                            )
                        }
                        input.installTap(onBus: 0, bufferSize: 1_024, format: format) { [weak recognitionRequest] buffer, _ in
                            recognitionRequest?.append(buffer)
                        }
                        capture.hasInputTap = true
                        audioEngine.prepare()
                        try audioEngine.start()

                        capture.task = recognizer.recognitionTask(with: recognitionRequest) { result, error in
                            onEvent(RecognitionEvent(
                                spoken: result?.bestTranscription.formattedString,
                                isFinal: result?.isFinal ?? false,
                                errorDescription: error?.localizedDescription
                            ))
                        }

                        return ActiveCapture(stop: { capture.stop() })
                    } catch {
                        capture.stop()
                        throw error
                    }
                }
            )
        }
    }

    private final class AudioObserverBag: @unchecked Sendable {
        private let lock = NSLock()
        private let notificationCenter: NotificationCenter
        private var observers: [NSObjectProtocol] = []

        init(notificationCenter: NotificationCenter) {
            self.notificationCenter = notificationCenter
        }

        deinit {
            removeAll()
        }

        func replace(with newObservers: [NSObjectProtocol]) {
            let old: [NSObjectProtocol]
            lock.lock()
            old = observers
            observers = newObservers
            lock.unlock()
            for observer in old {
                notificationCenter.removeObserver(observer)
            }
        }

        func removeAll() {
            replace(with: [])
        }
    }

    @ObservationIgnored private let notificationCenter: NotificationCenter
    @ObservationIgnored private let backend: Backend
    @ObservationIgnored private let audioObservers: AudioObserverBag
    @ObservationIgnored private var sceneActiveContinuations: [UUID: CheckedContinuation<Void, Never>] = [:]
    @ObservationIgnored private var activeCapture: ActiveCapture?
    @ObservationIgnored var onWaitingForSceneActive: (@MainActor () -> Void)?
    @ObservationIgnored var onRecognitionDrainCompleted: (@MainActor () -> Void)?
    private var initialText = ""
    private var sessionID: UUID?
    @ObservationIgnored private var isSceneActive = true
    var isStarting: Bool { sessionID != nil && !isRecording }

    private(set) var transcript: String?
    var isRecording = false
    var errorMessage: String?

    init(notificationCenter: NotificationCenter = .default, backend: Backend? = nil) {
        self.notificationCenter = notificationCenter
        self.backend = backend ?? .live()
        self.audioObservers = AudioObserverBag(notificationCenter: notificationCenter)
    }

    deinit {
        audioObservers.removeAll()
        if let capture = activeCapture {
            Self.runOnMainActor {
                capture.stop()
            }
        }
    }

    func toggle(initialText: String) async {
        if isRecording { stop() }
        else { await start(initialText: initialText) }
    }

    func start(initialText: String) async {
        stop()
        let id = UUID()
        sessionID = id
        defer { if sessionID == id && !isRecording { sessionID = nil } }
        errorMessage = nil
        transcript = nil
        self.initialText = initialText.trimmingCharacters(in: .whitespacesAndNewlines)

        let speechAllowed = await backend.requestSpeechAuthorization()
        guard sessionID == id, !Task.isCancelled else { return }
        guard speechAllowed else {
            errorMessage = "Speech Recognition permission is required for dictation."
            return
        }
        let microphoneAllowed = await backend.requestMicrophoneAuthorization()
        guard sessionID == id, !Task.isCancelled else { return }
        guard microphoneAllowed else {
            errorMessage = "Microphone permission is required for dictation."
            return
        }
        await waitUntilSceneActive(sessionID: id)
        guard isSceneActive, sessionID == id, !Task.isCancelled else { return }

        guard backend.isRecognizerAvailable() else {
            errorMessage = "Speech recognition is not available right now."
            return
        }
        guard backend.supportsOnDeviceRecognition() else {
            errorMessage = "On-device dictation is not available for the current language. You can still type this capture."
            return
        }

        let invalidationFlag = SessionInvalidationFlag()
        installAudioObservers(for: id, invalidationFlag: invalidationFlag)
        let eventQueue = RecognitionEventQueue()
        do {
            let capture = try backend.startCapture { [weak self] event in
                guard eventQueue.enqueue(event) else { return }
                Self.runOnMainActor {
                    self?.drainRecognitionQueue(eventQueue, sessionID: id, invalidationFlag: invalidationFlag)
                }
            }
            guard sessionID == id, !Task.isCancelled, !invalidationFlag.isInvalidated else {
                capture.stop()
                stopIfCurrentSession(id)
                return
            }
            activeCapture = capture
            isRecording = true
            if eventQueue.markReady() {
                drainRecognitionQueue(eventQueue, sessionID: id, invalidationFlag: invalidationFlag)
            }
        } catch {
            guard sessionID == id else { return }
            if !Task.isCancelled && !invalidationFlag.isInvalidated {
                errorMessage = error.localizedDescription
            }
            stop()
        }
    }

    func stop() {
        // Invalidate both suspended permission prompts and late recognition callbacks.
        sessionID = nil
        resumeAllSceneActiveContinuations()
        let capture = activeCapture
        activeCapture = nil
        capture?.stop()
        isRecording = false
        removeAudioObservers()
    }

    func setSceneActive(_ active: Bool) {
        isSceneActive = active
        if active {
            resumeAllSceneActiveContinuations()
        }
    }

    private func drainRecognitionQueue(
        _ queue: RecognitionEventQueue,
        sessionID id: UUID,
        invalidationFlag: SessionInvalidationFlag
    ) {
        while let event = queue.popNext() {
            handleRecognitionEvent(event, sessionID: id, invalidationFlag: invalidationFlag)
        }
        onRecognitionDrainCompleted?()
    }

    private func handleRecognitionEvent(
        _ event: RecognitionEvent,
        sessionID id: UUID,
        invalidationFlag: SessionInvalidationFlag
    ) {
        guard sessionID == id, !invalidationFlag.isInvalidated else { return }
        if let spoken = event.spoken {
            transcript = initialText.isEmpty ? spoken : "\(initialText) \(spoken)"
            if event.isFinal { stop() }
        }
        if let errorDescription = event.errorDescription, isRecording {
            errorMessage = errorDescription
            stop()
        }
    }

    private func stopIfCurrentSession(_ id: UUID) {
        guard sessionID == id else { return }
        stop()
    }

    private func waitUntilSceneActive(sessionID id: UUID) async {
        while !isSceneActive, sessionID == id, !Task.isCancelled {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if isSceneActive || sessionID != id || Task.isCancelled {
                        continuation.resume()
                    } else {
                        sceneActiveContinuations[id] = continuation
                        onWaitingForSceneActive?()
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

    private func installAudioObservers(for id: UUID, invalidationFlag: SessionInvalidationFlag) {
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
            invalidationFlag.invalidate()
            Self.runOnMainActor {
                self?.stopIfCurrentSession(id)
            }
        }
        let resetObserver = notificationCenter.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            invalidationFlag.invalidate()
            Self.runOnMainActor {
                self?.stopIfCurrentSession(id)
            }
        }
        audioObservers.replace(with: [interruptionObserver, resetObserver])
    }

    private func removeAudioObservers() {
        audioObservers.removeAll()
    }

    private nonisolated static func runOnMainActor(_ action: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated(action)
        } else {
            Task { @MainActor in action() }
        }
    }
}
