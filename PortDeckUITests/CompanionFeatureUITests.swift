import XCTest

final class CompanionFeatureUITests: XCTestCase {
    private let app = XCUIApplication()

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
        app.launchArguments = ["-demo-data"]
        app.launch()
    }

    private func tap(_ element: XCUIElement) {
        XCTAssertTrue(element.waitForExistence(timeout: 8))
        if !element.isHittable { app.swipeUp() }
        element.tap()
    }

    private func openTool(_ title: String) {
        tap(app.staticTexts["Atlas Studio"].firstMatch)
        tap(app.buttons[title])
    }

    func testReviewSnoozeRoundTrip() {
        openTool("Review Hub")
        tap(app.buttons["snoozeReviewRow.threads:ship-note"])
        tap(app.buttons["In one hour"])
        tap(app.buttons["Snoozed"])
        tap(app.buttons["unsnoozeReviewRow.threads:ship-note"])
        tap(app.buttons["Today"])
        XCTAssertTrue(app.buttons["snoozeReviewRow.threads:ship-note"].waitForExistence(timeout: 5))
    }

    func testMediaJobOpensItsTerminalResult() {
        openTool("Media jobs")
        tap(app.buttons["mediaJobs.row.demo-video"])
        XCTAssertTrue(app.staticTexts["Render complete"].waitForExistence(timeout: 5))
    }

    func testCompletePracticeAndRefreshProgress() {
        openTool("POST practice")
        tap(app.buttons["postPractice.start"])
        for answer in ["12", "6", "8", "9", "10"] {
            for digit in answer { tap(app.buttons["postPractice.digit.\(digit)"]) }
            tap(app.buttons["postPractice.checkAnswer"])
        }
        XCTAssertTrue(app.staticTexts["postPractice.summary"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["postPractice.summary"].label, "5 of 5 correct")
        tap(app.buttons["postPractice.save"])
        let count = app.staticTexts["postPractice.progressCount"]
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        XCTAssertEqual(count.label, "8 practice entries")
    }

    func testBrowseDailyLogAndReviewBrain() {
        tap(app.tabBars.buttons["Capture"])
        tap(app.buttons["Daily Log"])
        tap(app.buttons["daily-log-history"])
        tap(app.buttons["daily-log-day-2026-07-16"])
        XCTAssertTrue(app.staticTexts["daily-log-content"].waitForExistence(timeout: 5))
        tap(app.buttons["Done"])
        tap(app.buttons["Brain"])
        tap(app.buttons["brain-needs-review"])
        tap(app.buttons["brain-review-item-A7100000-0000-4000-8000-000000000067"])
        XCTAssertTrue(app.navigationBars["Review capture"].waitForExistence(timeout: 5))
        // Form creates the final filing control only once its section scrolls into view.
        let confirm = app.buttons["brain-review-confirm"]
        for _ in 0..<3 where !confirm.exists { app.swipeUp() }
        tap(confirm)
        tap(app.buttons["File capture"])
        XCTAssertTrue(app.navigationBars["Needs review"].waitForExistence(timeout: 5))
    }
}
