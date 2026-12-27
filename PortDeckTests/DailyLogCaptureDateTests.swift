import XCTest
@testable import PortDeck

@MainActor
final class DailyLogCaptureDateTests: XCTestCase {
    private let calendar = Calendar.current

    func testUntouchedDateFollowsTodayOnActivation() throws {
        let (state, suite, defaults) = try makeState()
        defer { defaults.removePersistentDomain(forName: suite) }
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: Date()))

        state.followTodayForDailyLogCapture(now: tomorrow)

        XCTAssertEqual(state.dailyLogCaptureDate, tomorrow)
        XCTAssertFalse(state.dailyLogCaptureDateIsUserChosen)
    }

    func testUserChosenDateSurvivesDayChange() throws {
        let (state, suite, defaults) = try makeState()
        defer { defaults.removePersistentDomain(forName: suite) }
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: Date()))
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: Date()))
        state.chooseDailyLogCaptureDate(yesterday)

        state.followTodayForDailyLogCapture(now: tomorrow)

        XCTAssertEqual(state.dailyLogCaptureDate, yesterday)
        XCTAssertTrue(state.dailyLogCaptureDateIsUserChosen)
    }

    func testSuccessfulSendReturnsDateToFollowingToday() throws {
        let (state, suite, defaults) = try makeState()
        defer { defaults.removePersistentDomain(forName: suite) }
        let yesterday = try XCTUnwrap(calendar.date(byAdding: .day, value: -1, to: Date()))
        let tomorrow = try XCTUnwrap(calendar.date(byAdding: .day, value: 1, to: Date()))
        state.chooseDailyLogCaptureDate(yesterday)

        state.dailyLogEntrySent(now: tomorrow)

        XCTAssertEqual(state.dailyLogCaptureDate, tomorrow)
        XCTAssertFalse(state.dailyLogCaptureDateIsUserChosen)
        let nextDay = try XCTUnwrap(calendar.date(byAdding: .day, value: 2, to: Date()))
        state.followTodayForDailyLogCapture(now: nextDay)
        XCTAssertEqual(state.dailyLogCaptureDate, nextDay)
    }

    func testOpeningDailyLogFromReminderClearsUserChosenDate() throws {
        let (state, suite, defaults) = try makeState()
        defer { defaults.removePersistentDomain(forName: suite) }
        let noon = try XCTUnwrap(calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date()))
        state.chooseDailyLogCaptureDate(.distantPast)

        state.openDailyLogCapture(now: noon)

        XCTAssertFalse(state.dailyLogCaptureDateIsUserChosen)
        XCTAssertEqual(state.dailyLogCaptureDate, noon)
    }

    func testFollowingTodayIsNoOpWhenAlreadyOnThatDay() throws {
        let (state, suite, defaults) = try makeState()
        defer { defaults.removePersistentDomain(forName: suite) }
        let noon = try XCTUnwrap(calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date()))
        state.dailyLogEntrySent(now: noon)

        state.followTodayForDailyLogCapture(now: noon.addingTimeInterval(60))

        XCTAssertEqual(state.dailyLogCaptureDate, noon)
    }

    private func makeState() throws -> (AppState, String, UserDefaults) {
        let suite = "DailyLogCaptureDateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let state = AppState(dailyLogReminders: NoopReminders(), defaults: defaults)
        return (state, suite, defaults)
    }
}

@MainActor
private final class NoopReminders: DailyLogReminderScheduling {
    func authorizationStatus() async -> DailyLogReminderAuthorization { .allowed }
    func scheduleDailyReminder(at time: Date) async throws {}
    func removeDailyReminder() {}
}
