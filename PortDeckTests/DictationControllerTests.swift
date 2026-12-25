import AVFoundation
import Foundation
import XCTest
@testable import PortDeck

@MainActor
final class DictationControllerTests: XCTestCase {
    func testAudioInterruptionBeganStopsRecordingReleasesAudioAndBlocksLateTranscriptUpdates() async {
        let center = TrackingNotificationCenter()
        let harness = CaptureHarness()
        let controller = DictationController(notificationCenter: center, backend: harness.backend)

        await controller.start(initialText: "Draft")

        XCTAssertTrue(controller.isRecording)
        XCTAssertEqual(harness.startCount, 1)
        XCTAssertEqual(harness.stopCount, 0)
        XCTAssertEqual(center.activeObserverCount, 2)

        harness.emit(spoken: "before interruption")
        XCTAssertEqual(controller.transcript, "Draft before interruption")

        center.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )

        XCTAssertFalse(controller.isRecording)
        XCTAssertFalse(controller.isStarting)
        XCTAssertEqual(harness.stopCount, 1)
        XCTAssertEqual(center.activeObserverCount, 0)

        harness.emit(spoken: "late callback")
        XCTAssertEqual(controller.transcript, "Draft before interruption")
    }

    func testAudioInterruptionEndedDoesNotStopActiveRecording() async {
        let center = TrackingNotificationCenter()
        let harness = CaptureHarness()
        let controller = DictationController(notificationCenter: center, backend: harness.backend)

        await controller.start(initialText: "")

        center.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue]
        )

        XCTAssertTrue(controller.isRecording)
        XCTAssertEqual(harness.stopCount, 0)
        XCTAssertEqual(center.activeObserverCount, 2)

        harness.emit(spoken: "still listening")
        XCTAssertEqual(controller.transcript, "still listening")

        controller.stop()
        XCTAssertEqual(harness.stopCount, 1)
        XCTAssertEqual(center.activeObserverCount, 0)
    }

    func testMediaServicesResetStopsRecordingReleasesAudioAndBlocksLateTranscriptUpdates() async {
        let center = TrackingNotificationCenter()
        let harness = CaptureHarness()
        let controller = DictationController(notificationCenter: center, backend: harness.backend)

        await controller.start(initialText: "")
        harness.emit(spoken: "initial words")
        XCTAssertTrue(controller.isRecording)
        XCTAssertEqual(controller.transcript, "initial words")
        XCTAssertEqual(center.activeObserverCount, 2)

        center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: AVAudioSession.sharedInstance())

        XCTAssertFalse(controller.isRecording)
        XCTAssertFalse(controller.isStarting)
        XCTAssertEqual(harness.stopCount, 1)
        XCTAssertEqual(center.activeObserverCount, 0)

        harness.emit(spoken: "late after reset")
        XCTAssertEqual(controller.transcript, "initial words")
    }

    func testDeinitRemovesAudioObserversWithoutRetainCycle() async {
        let center = TrackingNotificationCenter()
        let harness = CaptureHarness()
        weak var weakController: DictationController?

        do {
            let controller = DictationController(notificationCenter: center, backend: harness.backend)
            weakController = controller
            await controller.start(initialText: "")
            XCTAssertEqual(center.activeObserverCount, 2)
        }

        XCTAssertNil(weakController)
        XCTAssertEqual(harness.stopCount, 1)
        XCTAssertEqual(center.activeObserverCount, 0)

        center.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: AVAudioSession.sharedInstance())
    }

    func testBackgroundThreadAudioInterruptionStopsRecordingAndReleasesAudio() async {
        let center = TrackingNotificationCenter()
        let harness = CaptureHarness()
        let controller = DictationController(notificationCenter: center, backend: harness.backend)

        await controller.start(initialText: "")
        let stopped = expectation(description: "Background audio interruption stops recording and removes observers")
        center.onObserversDrained = { stopped.fulfill() }

        await Task.detached {
            center.post(
                name: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
            )
        }.value

        await fulfillment(of: [stopped], timeout: 2.0)

        XCTAssertFalse(controller.isRecording)
        XCTAssertEqual(harness.stopCount, 1)
        XCTAssertEqual(center.activeObserverCount, 0)

        harness.emit(spoken: "late from bg")
        XCTAssertNil(controller.transcript)
    }

    func testPendingStartWaitsForSceneActiveBeforeStartingAudioCapture() async {
        let center = TrackingNotificationCenter()
        let harness = CaptureHarness()
        let controller = DictationController(notificationCenter: center, backend: harness.backend)
        let waitingForScene = expectation(description: "Startup waits for scene to become active")
        controller.onWaitingForSceneActive = { waitingForScene.fulfill() }
        controller.setSceneActive(false)

        let startTask = Task { await controller.start(initialText: "") }
        await fulfillment(of: [waitingForScene], timeout: 2.0)

        XCTAssertTrue(controller.isStarting)
        XCTAssertFalse(controller.isRecording)
        XCTAssertEqual(harness.startCount, 0)

        controller.setSceneActive(true)
        await startTask.value

        XCTAssertTrue(controller.isRecording)
        XCTAssertEqual(harness.startCount, 1)
        XCTAssertEqual(center.activeObserverCount, 2)

        controller.stop()
        XCTAssertEqual(harness.stopCount, 1)
        XCTAssertEqual(center.activeObserverCount, 0)
    }

    func testSynchronousFinalRecognitionEventDuringStartStopsCaptureAndReleasesAudio() async {
        let center = TrackingNotificationCenter()
        let harness = CaptureHarness()
        harness.onStart = { onEvent in
            onEvent(DictationController.RecognitionEvent(spoken: "done", isFinal: true, errorDescription: nil))
        }
        let controller = DictationController(notificationCenter: center, backend: harness.backend)

        await controller.start(initialText: "Prefix")

        XCTAssertFalse(controller.isRecording)
        XCTAssertFalse(controller.isStarting)
        XCTAssertEqual(controller.transcript, "Prefix done")
        XCTAssertEqual(harness.stopCount, 1)
        XCTAssertEqual(center.activeObserverCount, 0)
    }

    func testSynchronousErrorEventDuringStartSetsErrorAndReleasesAudio() async {
        let center = TrackingNotificationCenter()
        let harness = CaptureHarness()
        harness.onStart = { onEvent in
            onEvent(DictationController.RecognitionEvent(spoken: nil, isFinal: false, errorDescription: "boom"))
        }
        let controller = DictationController(notificationCenter: center, backend: harness.backend)

        await controller.start(initialText: "")

        XCTAssertFalse(controller.isRecording)
        XCTAssertEqual(controller.errorMessage, "boom")
        XCTAssertEqual(harness.stopCount, 1)
        XCTAssertEqual(center.activeObserverCount, 0)
    }

    func testSynchronousInterruptionDuringStartStopsReturnedCaptureImmediately() async {
        let center = TrackingNotificationCenter()
        let harness = CaptureHarness()
        harness.onStart = { _ in
            center.post(
                name: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
            )
        }
        let controller = DictationController(notificationCenter: center, backend: harness.backend)

        await controller.start(initialText: "")

        XCTAssertFalse(controller.isRecording)
        XCTAssertFalse(controller.isStarting)
        XCTAssertEqual(harness.stopCount, 1)
        XCTAssertEqual(center.activeObserverCount, 0)
    }

    func testInterruptionFollowedByStartErrorDoesNotPublishErrorMessage() async {
        let center = TrackingNotificationCenter()
        let harness = CaptureHarness()
        harness.onStart = { _ in
            center.post(
                name: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
            )
            throw NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "start failed"])
        }
        let controller = DictationController(notificationCenter: center, backend: harness.backend)

        await controller.start(initialText: "")

        XCTAssertFalse(controller.isRecording)
        XCTAssertNil(controller.errorMessage)
        XCTAssertEqual(center.activeObserverCount, 0)
    }

    func testBackgroundThreadInterruptionFollowedByStartErrorDoesNotPublishErrorMessage() async {
        let center = TrackingNotificationCenter()
        let harness = CaptureHarness()
        harness.onStart = { _ in
            postOffMain {
                center.post(
                    name: AVAudioSession.interruptionNotification,
                    object: AVAudioSession.sharedInstance(),
                    userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
                )
            }
            throw NSError(domain: "Test", code: 1, userInfo: [NSLocalizedDescriptionKey: "start failed"])
        }
        let controller = DictationController(notificationCenter: center, backend: harness.backend)

        await controller.start(initialText: "")

        XCTAssertFalse(controller.isRecording)
        XCTAssertNil(controller.errorMessage)
        XCTAssertEqual(center.activeObserverCount, 0)
    }

    func testRecognitionEventAfterOffMainInterruptionBeforeQueuedStopIsIgnored() async {
        let center = TrackingNotificationCenter()
        let harness = CaptureHarness()
        let controller = DictationController(notificationCenter: center, backend: harness.backend)

        await controller.start(initialText: "")
        let stopped = expectation(description: "Queued stop runs on main actor after off-main interruption")
        center.onObserversDrained = { stopped.fulfill() }

        postOffMain {
            center.post(
                name: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
            )
        }

        // Main thread has not yielded yet, so the queued main-actor stop has not executed.
        harness.emit(spoken: "ignored after interruption", errorDescription: "ignored error")
        XCTAssertNil(controller.transcript)
        XCTAssertNil(controller.errorMessage)

        await fulfillment(of: [stopped], timeout: 2.0)

        XCTAssertFalse(controller.isRecording)
        XCTAssertEqual(harness.stopCount, 1)
        XCTAssertEqual(center.activeObserverCount, 0)
        XCTAssertNil(controller.transcript)
        XCTAssertNil(controller.errorMessage)
    }

    func testOffMainOlderPartialDoesNotOverwriteNewerOnMainPartial() async {
        let center = TrackingNotificationCenter()
        let harness = CaptureHarness()
        let controller = DictationController(notificationCenter: center, backend: harness.backend)

        await controller.start(initialText: "")
        let onEvent = harness.lastEventHandler
        XCTAssertNotNil(onEvent)

        // Deliver an older partial off-main (queuing a main-actor drain), then a newer partial on-main before the drain runs.
        postOffMain {
            onEvent?(DictationController.RecognitionEvent(spoken: "older", isFinal: false, errorDescription: nil))
        }
        harness.emit(spoken: "older and newer")

        let queuedDrainCompleted = expectation(description: "Queued main-actor recognition drain completes")
        controller.onRecognitionDrainCompleted = { queuedDrainCompleted.fulfill() }
        await fulfillment(of: [queuedDrainCompleted], timeout: 2.0)

        XCTAssertEqual(controller.transcript, "older and newer")

        controller.stop()
        XCTAssertEqual(harness.stopCount, 1)
        XCTAssertEqual(center.activeObserverCount, 0)
    }
}

private func postOffMain(_ block: @escaping @Sendable () -> Void) {
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        precondition(!Thread.isMainThread)
        block()
        done.signal()
    }
    done.wait()
}

@MainActor
private final class CaptureHarness {
    private(set) var startCount = 0
    private(set) var stopCount = 0
    var onStart: (@MainActor (@escaping @Sendable (DictationController.RecognitionEvent) -> Void) throws -> Void)?
    private var lastOnEvent: (@Sendable (DictationController.RecognitionEvent) -> Void)?
    var lastEventHandler: (@Sendable (DictationController.RecognitionEvent) -> Void)? { lastOnEvent }

    var backend: DictationController.Backend {
        DictationController.Backend(
            requestSpeechAuthorization: { true },
            requestMicrophoneAuthorization: { true },
            isRecognizerAvailable: { true },
            supportsOnDeviceRecognition: { true },
            startCapture: { [weak self] onEvent in
                guard let self else {
                    return DictationController.ActiveCapture(stop: {})
                }
                self.startCount += 1
                self.lastOnEvent = onEvent
                try self.onStart?(onEvent)
                return DictationController.ActiveCapture { [weak self] in
                    self?.stopCount += 1
                }
            }
        )
    }

    func emit(spoken: String? = nil, isFinal: Bool = false, errorDescription: String? = nil) {
        lastOnEvent?(DictationController.RecognitionEvent(
            spoken: spoken,
            isFinal: isFinal,
            errorDescription: errorDescription
        ))
    }
}

private final class TrackingNotificationCenter: NotificationCenter, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: Set<ObjectIdentifier> = []
    private var drainedHandler: (@Sendable () -> Void)?

    var onObserversDrained: (@Sendable () -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return drainedHandler
        }
        set {
            lock.lock()
            drainedHandler = newValue
            lock.unlock()
        }
    }

    var activeObserverCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return tokens.count
    }

    override func addObserver(
        forName name: NSNotification.Name?,
        object obj: Any?,
        queue: OperationQueue?,
        using block: @escaping @Sendable (Notification) -> Void
    ) -> any NSObjectProtocol {
        let token = super.addObserver(forName: name, object: obj, queue: queue, using: block)
        lock.lock()
        tokens.insert(ObjectIdentifier(token))
        lock.unlock()
        return token
    }

    override func removeObserver(_ observer: Any) {
        var drainedCallback: (@Sendable () -> Void)?
        if let object = observer as AnyObject? {
            lock.lock()
            let removed = tokens.remove(ObjectIdentifier(object)) != nil
            if removed, tokens.isEmpty {
                drainedCallback = drainedHandler
                drainedHandler = nil
            }
            lock.unlock()
        }
        super.removeObserver(observer)
        drainedCallback?()
    }
}
