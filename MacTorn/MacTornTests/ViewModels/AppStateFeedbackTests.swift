import XCTest
@testable import MacTorn

@MainActor
final class AppStateFeedbackTests: XCTestCase {

    var mockSession: MockNetworkSession!
    var appState: AppState!
    var testDefaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        testDefaults = .createMockDefaults()
        mockSession = MockNetworkSession()
        testDefaults.removeObject(forKey: "appFeedbackState")
        appState = AppState(session: mockSession, defaults: testDefaults)
    }

    override func tearDown() async throws {
        appState.polling.stopPolling()
        appState = nil
        mockSession = nil
        testDefaults.removeObject(forKey: "appFeedbackState")
        try await super.tearDown()
    }

    // MARK: - Threshold Logic

    func testBeforeOneHour_promptDoesNotShow() {
        // firstLaunchDate is just now, so less than 1 hour has elapsed
        appState.feedback.checkFeedbackPrompt()
        XCTAssertFalse(appState.feedback.showFeedbackPrompt)
    }

    func testAfterOneHour_promptShows() {
        appState.feedback.feedbackState?.firstLaunchDate = Date().addingTimeInterval(-3601)
        appState.feedback.saveFeedbackState()

        appState.feedback.checkFeedbackPrompt()
        XCTAssertTrue(appState.feedback.showFeedbackPrompt)
    }

    func testAfterDismissOnce_needsOneWeek() {
        // Set first launch to 2 hours ago, dismiss once
        appState.feedback.feedbackState?.firstLaunchDate = Date().addingTimeInterval(-2 * 3600)
        appState.feedback.feedbackState?.dismissCount = 1
        appState.feedback.feedbackState?.lastDismissedDate = Date().addingTimeInterval(-600) // 10 min ago (past cooldown)
        appState.feedback.saveFeedbackState()

        appState.feedback.checkFeedbackPrompt()
        // 2 hours < 1 week, so should not show
        XCTAssertFalse(appState.feedback.showFeedbackPrompt)
    }

    func testAfterDismissOnce_afterOneWeek_promptShows() {
        appState.feedback.feedbackState?.firstLaunchDate = Date().addingTimeInterval(-8 * 86400) // 8 days ago
        appState.feedback.feedbackState?.dismissCount = 1
        appState.feedback.feedbackState?.lastDismissedDate = Date().addingTimeInterval(-600)
        appState.feedback.saveFeedbackState()

        appState.feedback.checkFeedbackPrompt()
        XCTAssertTrue(appState.feedback.showFeedbackPrompt)
    }

    func testAfterDismissTwice_needsOneMonth() {
        appState.feedback.feedbackState?.firstLaunchDate = Date().addingTimeInterval(-14 * 86400) // 14 days ago
        appState.feedback.feedbackState?.dismissCount = 2
        appState.feedback.feedbackState?.lastDismissedDate = Date().addingTimeInterval(-600)
        appState.feedback.saveFeedbackState()

        appState.feedback.checkFeedbackPrompt()
        // 14 days < 30 days, so should not show
        XCTAssertFalse(appState.feedback.showFeedbackPrompt)
    }

    func testAfterDismissTwice_afterOneMonth_promptShows() {
        appState.feedback.feedbackState?.firstLaunchDate = Date().addingTimeInterval(-31 * 86400) // 31 days ago
        appState.feedback.feedbackState?.dismissCount = 2
        appState.feedback.feedbackState?.lastDismissedDate = Date().addingTimeInterval(-600)
        appState.feedback.saveFeedbackState()

        appState.feedback.checkFeedbackPrompt()
        XCTAssertTrue(appState.feedback.showFeedbackPrompt)
    }

    func testAfterDismissThreeTimes_neverShows() {
        appState.feedback.feedbackState?.firstLaunchDate = Date().addingTimeInterval(-365 * 86400) // 1 year ago
        appState.feedback.feedbackState?.dismissCount = 3
        appState.feedback.saveFeedbackState()

        appState.feedback.checkFeedbackPrompt()
        XCTAssertFalse(appState.feedback.showFeedbackPrompt)
    }

    // MARK: - Responses

    func testResponse_setsHasRespondedAndHidesPrompt() {
        appState.feedback.showFeedbackPrompt = true
        appState.feedback.feedbackResponded()

        XCTAssertTrue(appState.feedback.feedbackState!.hasResponded)
        XCTAssertFalse(appState.feedback.showFeedbackPrompt)
    }

    // MARK: - Dismiss

    func testDismiss_incrementsDismissCount() {
        XCTAssertEqual(appState.feedback.feedbackState!.dismissCount, 0)

        appState.feedback.feedbackDismissed()

        XCTAssertEqual(appState.feedback.feedbackState!.dismissCount, 1)
        XCTAssertFalse(appState.feedback.showFeedbackPrompt)
        XCTAssertNotNil(appState.feedback.feedbackState!.lastDismissedDate)
    }

    // MARK: - After Responded

    func testAfterResponded_neverShowsAgain() {
        appState.feedback.feedbackState?.hasResponded = true
        appState.feedback.feedbackState?.firstLaunchDate = Date().addingTimeInterval(-365 * 86400)
        appState.feedback.saveFeedbackState()

        appState.feedback.checkFeedbackPrompt()
        XCTAssertFalse(appState.feedback.showFeedbackPrompt)
    }

    // MARK: - Persistence

    func testStatePersistsAcrossAppStateInstances() {
        // Set a specific first launch date and dismiss once
        appState.feedback.feedbackState?.firstLaunchDate = Date().addingTimeInterval(-86400)
        appState.feedback.feedbackState?.dismissCount = 1
        appState.feedback.saveFeedbackState()

        // Create a new AppState instance (simulates app restart)
        let newAppState = AppState(session: mockSession, defaults: testDefaults)

        XCTAssertNotNil(newAppState.feedback.feedbackState)
        XCTAssertEqual(newAppState.feedback.feedbackState!.dismissCount, 1)
        // firstLaunchDate should be approximately 1 day ago
        let elapsed = Date().timeIntervalSince(newAppState.feedback.feedbackState!.firstLaunchDate)
        XCTAssertTrue(elapsed > 86300 && elapsed < 86500)

        newAppState.polling.stopPolling()
    }

    // MARK: - Cooldown

    func testFiveMinuteCooldown_preventsImmediateReshow() {
        // Set eligible threshold (1 hour elapsed, dismissCount 0)
        appState.feedback.feedbackState?.firstLaunchDate = Date().addingTimeInterval(-3601)
        // But dismissed just 2 minutes ago
        appState.feedback.feedbackState?.lastDismissedDate = Date().addingTimeInterval(-120)
        // dismissCount is still 0 since we're simulating the state manually
        appState.feedback.saveFeedbackState()

        appState.feedback.checkFeedbackPrompt()
        XCTAssertFalse(appState.feedback.showFeedbackPrompt)
    }

    func testAfterCooldown_promptCanShow() {
        appState.feedback.feedbackState?.firstLaunchDate = Date().addingTimeInterval(-3601)
        // Dismissed 6 minutes ago (past the 5-minute cooldown)
        appState.feedback.feedbackState?.lastDismissedDate = Date().addingTimeInterval(-360)
        appState.feedback.saveFeedbackState()

        appState.feedback.checkFeedbackPrompt()
        XCTAssertTrue(appState.feedback.showFeedbackPrompt)
    }
}
