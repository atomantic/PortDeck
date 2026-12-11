import AVFoundation
import Foundation
import Observation
import Speech

@MainActor
@Observable
final class DictationController {
    private let audioEngine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: .current)
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var initialText = ""
    private var hasInputTap = false
    private var sessionID: UUID?
    private var audioSessionActive = false
    var isStarting: Bool { sessionID != nil && !isRecording }

    private(set) var transcript: String?
    var isRecording = false
    var errorMessage: String?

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

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement)
            try session.setActive(true)
            audioSessionActive = true

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = true
            self.request = request

            let input = audioEngine.inputNode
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
            audioEngine.prepare()
            try audioEngine.start()
            isRecording = true

            task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor in
                    guard let self, self.sessionID == id else { return }
                    if let result {
                        let spoken = result.bestTranscription.formattedString
                        self.transcript = self.initialText.isEmpty ? spoken : "\(self.initialText) \(spoken)"
                        if result.isFinal { self.stop() }
                    }
                    if let error, self.isRecording {
                        self.errorMessage = error.localizedDescription
                        self.stop()
                    }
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
        if audioEngine.isRunning { audioEngine.stop() }
        if hasInputTap {
            audioEngine.inputNode.removeTap(onBus: 0)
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
