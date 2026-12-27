import XCTest
@testable import PortDeck

final class SharedDraftQueueTests: XCTestCase {
    func testPostponedDraftYieldsToNextWaitingDraft() throws {
        let first = try SharedDraft(text: "first", now: Date(timeIntervalSince1970: 1_000))
        let second = try SharedDraft(text: "second", now: Date(timeIntervalSince1970: 2_000))
        let pending = [first, second]

        XCTAssertEqual(SharedDraftQueue.next(in: pending, excluding: []), first)
        XCTAssertEqual(SharedDraftQueue.next(in: pending, excluding: [first.id]), second)
        XCTAssertNil(SharedDraftQueue.next(in: pending, excluding: [first.id, second.id]))
    }

    func testOldestUnshownDraftIsChosenRegardlessOfInputOrder() throws {
        let older = try SharedDraft(text: "older", now: Date(timeIntervalSince1970: 1_000))
        let newer = try SharedDraft(text: "newer", now: Date(timeIntervalSince1970: 2_000))
        XCTAssertEqual(SharedDraftQueue.next(in: [newer, older], excluding: []), older)
    }

    func testActivationKeepsDraftStillOnScreenAsShown() throws {
        let onScreen = try SharedDraft(text: "on screen", now: Date(timeIntervalSince1970: 1_000))
        let waiting = try SharedDraft(text: "waiting", now: Date(timeIntervalSince1970: 2_000))
        let pending = [onScreen, waiting]

        let seeded = SharedDraftQueue.seed(presenting: onScreen)
        XCTAssertEqual(SharedDraftQueue.next(in: pending, excluding: seeded), waiting)
        XCTAssertTrue(SharedDraftQueue.seed(presenting: nil).isEmpty)
    }
}
