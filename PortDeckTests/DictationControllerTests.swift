import AVFoundation
import Foundation
import XCTest
@testable import PortDeck

@MainActor
final class DictationControllerTests: XCTestCase {
    func testAudioInterruptionBeganStopsRecordingAndBlocksLateTranscriptUpdates() {
        let center = TrackingNotificationCenter()
        let controller = DictationController(notificationCenter: center)
        let sessionID = controller.activateRecordingSession(initialText: "Draft")

        controller.handleRecognitionUpdate(sessionID: sessionID, spoken: "before interruption", isFinal: false, errorDescription: nil)
        XCTAssertTrue(controller.isRecording)
        XCTAssertEqual(controller.transcript, "Draft before interruption")
        XCTAssertEqual(center.activeObserverCount, 2)

        center.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )

        XCTAssertFalse(controller.isRecording)
        XCTAssertFalse(controller.isStarting)
        XCTAssertEqual(center.activeObserverCount, 0)

        controller.handleRecognitionUpdate(sessionID: sessionID, spoken: "late callback", isFinal: false, errorDescription: nil)
        XCTAssertEqual(controller.transcript, "Draft before interruption")
    }

    func testAudioInterruptionEndedDoesNotStopActiveRecording() {
        let center = TrackingNotificationCenter()
        let controller = DictationController(notificationCenter: center)
        let sessionID = controller.activateRecordingSession()

        center.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue]
        )

        XCTAssertTrue(controller.isRecording)
        XCTAssertEqual(center.activeObserverCount, 2)

        controller.handleRecognitionUpdate(sessionID: sessionID, spoken: "still listening", isFinal: false, errorDescription: nil)
        XCTAssertEqual(controller.transcript, "still listening")

        controller.stop()
        XCTAssertEqual(center.activeObserverCount, 0)
    }

    func testMediaServicesResetStopsRecordingReplacesAudioEngineAndBlocksLateTranscriptUpdates() {
        let center = TrackingNotificationCenter()
        let controller = DictationController(notificationCenter: center)
        let originalEngineID = ObjectIdentifier(controller.audioEngine)
        let sessionID = controller.activateRecordingSession()

        controller.handleRecognitionUpdate(sessionID: sessionID, spoken: "initial words", isFinal: false, errorDescription: nil)
        XCTAssertTrue(controller.isRecording)
        XCTAssertEqual(controller.transcript, "initial words")
        XCTAssertEqual(center.activeObserverCount, 2)

        center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: AVAudioSession.sharedInstance())

        XCTAssertFalse(controller.isRecording)
        XCTAssertFalse(controller.isStarting)
        XCTAssertEqual(center.activeObserverCount, 0)
        XCTAssertNotEqual(ObjectIdentifier(controller.audioEngine), originalEngineID)

        controller.handleRecognitionUpdate(sessionID: sessionID, spoken: "late after reset", isFinal: false, errorDescription: nil)
        XCTAssertEqual(controller.transcript, "initial words")
    }

    func testStaleSessionInterruptionAndResetDoNotStopReplacementRecording() {
        let center = TrackingNotificationCenter()
        let controller = DictationController(notificationCenter: center)
        let oldSessionID = controller.activateRecordingSession()
        let replacementSessionID = controller.activateRecordingSession()
        let replacementEngineID = ObjectIdentifier(controller.audioEngine)

        controller.handleAudioInterruptionBegan(for: oldSessionID)
        controller.handleMediaServicesReset(for: oldSessionID)

        XCTAssertTrue(controller.isRecording)
        XCTAssertEqual(center.activeObserverCount, 2)
        XCTAssertEqual(ObjectIdentifier(controller.audioEngine), replacementEngineID)

        controller.handleRecognitionUpdate(sessionID: replacementSessionID, spoken: "replacement", isFinal: false, errorDescription: nil)
        XCTAssertEqual(controller.transcript, "replacement")

        controller.stop()
        XCTAssertEqual(center.activeObserverCount, 0)
    }

    func testDeinitRemovesAudioObserversWithoutRetainCycle() {
        let center = TrackingNotificationCenter()
        weak var weakController: DictationController?

        do {
            let controller = DictationController(notificationCenter: center)
            weakController = controller
            controller.activateRecordingSession()
            XCTAssertEqual(center.activeObserverCount, 2)
        }

        XCTAssertNil(weakController)
        XCTAssertEqual(center.activeObserverCount, 0)

        center.post(
            name: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        )
        center.post(name: AVAudioSession.mediaServicesWereResetNotification, object: AVAudioSession.sharedInstance())
    }

    func testBackgroundThreadAudioInterruptionStopsRecording() async {
        let center = TrackingNotificationCenter()
        let controller = DictationController(notificationCenter: center)
        let sessionID = controller.activateRecordingSession()

        await Task.detached {
            center.post(
                name: AVAudioSession.interruptionNotification,
                object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
            )
        }.value

        // Allow the MainActor hop scheduled from the background thread to run.
        for _ in 0..<20 where controller.isRecording {
            await Task.yield()
        }

        XCTAssertFalse(controller.isRecording)
        XCTAssertEqual(center.activeObserverCount, 0)

        controller.handleRecognitionUpdate(sessionID: sessionID, spoken: "late from bg", isFinal: false, errorDescription: nil)
        XCTAssertNil(controller.transcript)
    }
}

private final class TrackingNotificationCenter: NotificationCenter, @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: Set<ObjectIdentifier> = []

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
        if let object = observer as AnyObject? {
            lock.lock()
            tokens.remove(ObjectIdentifier(object))
            lock.unlock()
        }
        super.removeObserver(observer)
    }
}
