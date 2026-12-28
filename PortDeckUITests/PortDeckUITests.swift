import XCTest

final class PortDeckUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testNewCompanionShellLaunches() {
        let app = XCUIApplication()
        app.launchArguments = ["-UseInMemoryStore"]
        app.launch()

        XCTAssertTrue(app.tabBars.buttons["Fleet"].exists)
        XCTAssertTrue(app.tabBars.buttons["Capture"].exists)
        XCTAssertTrue(app.tabBars.buttons["Tasks"].exists)
        XCTAssertTrue(app.tabBars.buttons["Actions"].exists)
        XCTAssertTrue(app.tabBars.buttons["Settings"].exists)
        XCTAssertTrue(app.navigationBars["PortOS Fleet"].exists)
        XCTAssertTrue(app.buttons["Add an instance"].exists)
        XCTAssertTrue(app.buttons["Explore Demo"].exists)
    }

    func testTailcatSetupRejectsAnInvalidSecretLocally() {
        let app = XCUIApplication()
        app.launchArguments = ["-UseInMemoryStore"]
        app.launch()
        app.buttons["Add an instance"].tap()
        app.buttons["add-tailcat-instance"].tap()
        XCTAssertTrue(app.navigationBars["Tailcat Instance"].waitForExistence(timeout: 3))
        let address = app.secureTextFields["tailcat-address"]
        address.tap()
        address.typeText("tcINVALID-test-only")
        let password = app.secureTextFields["PortOS instance password"]
        password.tap()
        password.typeText("test-only-password\n")
        let verify = app.buttons["Verify private connection"]
        if !verify.isHittable { app.swipeUp() }
        verify.tap()
        let error = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Use the full, PSK-protected Tailcat address")).firstMatch
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Tailcat private connection validation"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        XCTAssertFalse(app.buttons["Add to fleet"].exists)
    }

    func testOfflineDemoCanBeEnteredAndExited() {
        let app = XCUIApplication()
        app.launchArguments = ["-UseInMemoryStore"]
        app.launch()

        let exploreDemo = app.buttons["Explore Demo"]
        XCTAssertTrue(exploreDemo.waitForExistence(timeout: 3))
        exploreDemo.tap()

        XCTAssertTrue(app.staticTexts["Offline Demo"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Atlas Studio"].waitForExistence(timeout: 3))
        app.buttons["Done"].tap()

        XCTAssertTrue(app.buttons["Add an instance"].waitForExistence(timeout: 3))
    }

    func testOfflineDemoCanBeEnteredFromSettingsWithoutLogin() {
        let app = XCUIApplication()
        app.launchArguments = ["-UseInMemoryStore"]
        app.launch()
        app.tabBars.element(boundBy: 0).buttons["Settings"].tap()

        let exploreDemo = app.buttons["Explore offline demo"]
        // Settings has variable-height sections. A single flick need not reach
        // the demo row; stop scrolling as soon as the actual button is tappable.
        for _ in 0..<4 where !exploreDemo.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(exploreDemo.waitForExistence(timeout: 3))
        XCTAssertTrue(exploreDemo.isHittable)
        exploreDemo.tap()

        XCTAssertTrue(app.staticTexts["Offline Demo"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Atlas Studio"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["Done"].exists)

        app.tabBars.element(boundBy: 0).buttons["Settings"].tap()
        XCTAssertTrue(app.staticTexts["Unavailable in offline demo"].waitForExistence(timeout: 3))
    }

    func testCaptureExplainsMissingInstance() {
        let app = XCUIApplication()
        app.launchArguments = ["-UseInMemoryStore"]
        app.launch()
        app.tabBars.buttons["Capture"].tap()

        XCTAssertTrue(app.navigationBars["Capture"].exists)
        XCTAssertTrue(app.staticTexts["Add an instance first"].exists)
    }

    func testTasksExplainsMissingInstance() {
        let app = XCUIApplication()
        app.launchArguments = ["-UseInMemoryStore"]
        app.launch()
        app.tabBars.buttons["Tasks"].tap()

        XCTAssertTrue(app.navigationBars["Tasks"].exists)
        XCTAssertTrue(app.staticTexts["Add an instance first"].exists)
    }

    func testAcceptedTaskClearsUntouchedDraftAndShowsOriginalProfile() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo-data"]
        app.launch()
        app.tabBars.buttons["Tasks"].tap()

        let queue = app.buttons["Queue task"]
        XCTAssertTrue(queue.waitForExistence(timeout: 5))
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == true"), object: queue
        )
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 5), .completed)
        if !queue.isHittable { app.swipeUp() }
        queue.tap()

        let receipt = app.buttons["queuedTaskReceipt"]
        XCTAssertTrue(receipt.waitForExistence(timeout: 5))
        XCTAssertTrue(receipt.label.hasPrefix("Queued task "))
        XCTAssertTrue(receipt.label.contains("on Atlas Studio"))
        XCTAssertEqual(app.textViews["Task description"].value as? String, "")
        XCTAssertFalse(queue.isEnabled)
        receipt.tap()
        XCTAssertTrue(app.navigationBars["Task Details"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["demo-task-001"].waitForExistence(timeout: 5))
        let refresh = app.buttons["refreshQueuedTask"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 5))
        refresh.tap()
        XCTAssertTrue(app.staticTexts["The rollout checklist is ready for review."].waitForExistence(timeout: 5))
    }

    @MainActor
    func testEmptyActionsReloadAndClearSearchAtLargeText() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-demo-data", "-demo-actions-reload",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
        app.launch()
        app.tabBars.buttons["Actions"].tap()

        let reload = app.buttons["actions-reload"]
        let clear = app.buttons["actions-clear-search"]
        XCTAssertTrue(reload.waitForExistence(timeout: 8))
        XCTAssertEqual(reload.label, "Reload")
        XCTAssertFalse(clear.exists)
        try app.performAccessibilityAudit(for: .sufficientElementDescription)
        reload.tap()

        let recent = app.staticTexts["Recent Brain entries"].firstMatch
        XCTAssertTrue(recent.waitForExistence(timeout: 8))
        let search = app.searchFields.firstMatch
        if !search.exists { app.swipeDown() }
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        // Submit to dismiss the system prediction bar before auditing the app's controls.
        search.typeText("zzznomatches\n")
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        XCTAssertEqual(clear.label, "Clear search")
        XCTAssertFalse(reload.exists)
        if !clear.isHittable { app.swipeUp() }
        try app.performAccessibilityAudit(for: .sufficientElementDescription)
        clear.tap()

        // The next manifest response would be empty. The existing rows must return locally.
        XCTAssertTrue(recent.waitForExistence(timeout: 5))
        XCTAssertFalse(clear.exists)
        XCTAssertFalse(reload.exists)
    }

    func testReaderActionRendersEntriesOnOpenAndPagesOnDemand() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo-data"]
        app.launch()
        app.tabBars.buttons["Actions"].tap()

        let recentEntries = app.staticTexts["Recent Brain entries"].firstMatch
        XCTAssertTrue(recentEntries.waitForExistence(timeout: 5))
        recentEntries.tap()

        // The page fetches on open — no form to fill, and the entries render, not just the summary.
        XCTAssertTrue(app.staticTexts["Federation rollout: mirror the field kit before the demo, not after."]
            .waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Last 5 captures."].waitForExistence(timeout: 2))
        XCTAssertTrue(app.staticTexts["Jul 16, 2026"].firstMatch.exists)

        // Scrolling past the last entry widens the window.
        let sixthEntry = app.staticTexts["Draft a one-page brief on what the companion should never do offline."]
        XCTAssertFalse(sixthEntry.exists)
        for _ in 0..<4 where !sixthEntry.exists {
            app.swipeUp()
        }
        XCTAssertTrue(sixthEntry.waitForExistence(timeout: 8))
    }

    func testPullToRefreshKeepsNeedsReviewSheetOpen() {
        let app = XCUIApplication()
        app.launchArguments = ["-demo-data", "-demo-refresh-changes"]
        app.launch()
        app.tabBars.buttons["Capture"].tap()
        app.buttons["brain-needs-review"].tap()
        let item = app.buttons["brain-review-item-A7100000-0000-4000-8000-000000000067"]
        XCTAssertTrue(item.waitForExistence(timeout: 8))
        let pulled = app.buttons["brain-review-item-A7100000-0000-4000-8000-000000000069"]
        XCTAssertFalse(pulled.exists)
        let list = app.collectionViews.firstMatch
        XCTAssertTrue(list.exists)
        list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            .press(forDuration: 0.1, thenDragTo: list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85)))
        XCTAssertTrue(app.navigationBars["Needs review"].waitForExistence(timeout: 5))
        XCTAssertTrue(pulled.waitForExistence(timeout: 5))
    }

    @MainActor
    func testReturningFromActionDoesNotRequestTheManifestAgain() throws {
        let app = XCUIApplication()
        // Every manifest request alternates between an empty and a full list. The first request is
        // empty, so a reload tap loads the full list. A redundant request on return would be empty.
        app.launchArguments = ["-demo-data", "-demo-actions-reload"]
        app.launch()
        app.tabBars.buttons["Actions"].tap()

        let reload = app.buttons["actions-reload"]
        XCTAssertTrue(reload.waitForExistence(timeout: 8))
        reload.tap()

        let recentEntries = app.staticTexts["Recent Brain entries"].firstMatch
        XCTAssertTrue(recentEntries.waitForExistence(timeout: 8))
        recentEntries.tap()
        XCTAssertTrue(app.staticTexts["Last 5 captures."].waitForExistence(timeout: 5))

        app.navigationBars.buttons.firstMatch.tap()
        // Give a redundant request time to return an empty list before checking that the cached list survived.
        Thread.sleep(forTimeInterval: 2)
        // A returning visit must keep the loaded list: no spinner, no empty response replacing it.
        XCTAssertTrue(app.staticTexts["Recent Brain entries"].firstMatch.waitForExistence(timeout: 2))
        XCTAssertFalse(app.staticTexts["Loading live actions…"].exists)
        XCTAssertFalse(app.buttons["actions-reload"].exists)
    }

    func testDailyLogReminderSettingIsAvailable() {
        let app = XCUIApplication()
        app.launchArguments = ["-UseInMemoryStore"]
        app.launch()
        app.tabBars.buttons["Settings"].tap()

        XCTAssertTrue(app.switches["Daily Log reminder"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.staticTexts["Daily Log"].exists)
    }

    func testFleetRemovalCancelAndConfirmedSuccess() {
        let app = launchRemovalFixture()
        openRemovalConfirmation(app)
        if app.buttons["Cancel"].exists {
            app.buttons["Cancel"].tap()
        } else {
            // iOS 26 presents an anchored popover; tapping outside cancels it.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.75)).tap()
        }
        XCTAssertFalse(app.buttons["Remove from this app"].exists)
        XCTAssertTrue(app.navigationBars["Atlas Studio"].exists)

        openRemovalConfirmation(app, openDetail: false)
        app.buttons["Remove from this app"].tap()
        XCTAssertTrue(app.navigationBars["PortOS Fleet"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Atlas Studio"].exists)
    }

    func testFleetRemovalFailureStaysVisibleAndRetryFinishes() {
        let app = launchRemovalFixture(failFirstRemoval: true)
        openRemovalConfirmation(app)
        app.buttons["Remove from this app"].tap()
        XCTAssertTrue(app.navigationBars["Atlas Studio"].exists)
        let removalError = app.staticTexts.containing(NSPredicate(
            format: "label CONTAINS %@", "Cloud removal is temporarily unavailable."
        )).firstMatch
        XCTAssertTrue(removalError.waitForExistence(timeout: 5))
        XCTAssertTrue(removalError.isHittable)

        openRemovalConfirmation(app, openDetail: false)
        app.buttons["Remove from this app"].tap()
        XCTAssertTrue(app.navigationBars["PortOS Fleet"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Atlas Studio"].exists)
    }

    private func launchRemovalFixture(failFirstRemoval: Bool = false) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-fleet-removal-test"]
        if failFirstRemoval { app.launchArguments.append("-fail-first-removal") }
        app.launch()
        return app
    }

    private func openRemovalConfirmation(_ app: XCUIApplication, openDetail: Bool = true) {
        if openDetail {
            let instance = app.staticTexts["Atlas Studio"].firstMatch
            XCTAssertTrue(instance.waitForExistence(timeout: 5))
            instance.tap()
            XCTAssertTrue(app.navigationBars["Atlas Studio"].waitForExistence(timeout: 5))
        }
        let remove = app.buttons["Remove instance"]
        // A lazy stack can expose the button before it has a usable frame.
        // Asking XCTest for a hit point at that stage fails the entire test.
        func visible() -> Bool {
            remove.exists && !remove.frame.isEmpty && app.frame.intersects(remove.frame) && remove.isHittable
        }
        for _ in 0..<6 where !visible() { app.swipeUp() }
        guard visible() else { return XCTFail("Remove instance did not become visible") }
        remove.tap()
        XCTAssertTrue(app.buttons["Remove from this app"].waitForExistence(timeout: 3))
    }

    func testLaunchPerformance() {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            let app = XCUIApplication()
            app.launchArguments = ["-UseInMemoryStore"]
            app.launch()
        }
    }
}
