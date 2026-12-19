import XCTest
@testable import MacTorn

@MainActor
final class AppStateStakeoutsTests: XCTestCase {
    private var mockSession: MockNetworkSession!
    private var notifier: RecordingNotifier!
    private var clock: MutableTimeSource!
    private var testDefaults: UserDefaults!
    private var appState: AppState!

    override func setUp() async throws {
        try await super.setUp()
        testDefaults = .createMockDefaults()
        mockSession = MockNetworkSession()
        notifier = RecordingNotifier()
        clock = MutableTimeSource()
        appState = AppState(
            session: mockSession,
            connectivity: ControllableConnectivity(),
            defaults: testDefaults,
            time: clock,
            notifier: notifier
        )
        appState.apiKey = "stakeout-test-\(UUID().uuidString)"
        appState.stakeouts.targets = []
        appState.stakeouts.config = StakeoutConfig()
    }

    override func tearDown() async throws {
        appState.stopPolling()
        appState.stopStakeoutPolling()
        appState = nil
        mockSession = nil
        notifier = nil
        clock = nil
        try await super.tearDown()
    }

    private func profileJSON(
        id: Int = 4242,
        name: String = "Duke",
        state: String,
        description: String? = nil,
        until: Int = 0,
        lastActionStatus: String = "Offline"
    ) -> [String: Any] {
        [
            "profile": [
                "id": id,
                "name": name,
                "status": [
                    "state": state,
                    "description": description ?? state,
                    "until": until
                ],
                "last_action": [
                    "status": lastActionStatus
                ]
            ]
        ]
    }

    private var stakeoutRequests: [URL] {
        mockSession.requestedURLs.filter { $0.path.contains("/v2/user/") && $0.path.hasSuffix("/profile") }
    }

    // MARK: - Transition Alerts & Edge Latches

    func testFirstSightAlreadyOkayAndOnlineSeedsSilentlyWithoutAlerting() async throws {
        appState.stakeouts.targets = [
            StakeoutTarget(id: 4242, name: "Duke", alertOnOkay: true, alertOnLanded: true, alertOnOnline: true)
        ]
        try mockSession.setSuccessResponse(json: profileJSON(state: "Okay", lastActionStatus: "Online"))

        await appState.checkStakeoutTarget(4242)

        XCTAssertTrue(notifier.sent.isEmpty, "first observation must seed silently instead of firing")
        XCTAssertEqual(appState.stakeouts.targets.first?.statusState, "Okay")
        XCTAssertEqual(appState.stakeouts.targets.first?.lastActionStatus, "Online")
    }

    func testHospitalToOkayEmitsSingleStakeoutAlertWithAttackURLAndDeduplicates() async throws {
        appState.stakeouts.targets = [
            StakeoutTarget(id: 4242, name: "Duke", alertOnOkay: true, alertOnLanded: true, alertOnOnline: false)
        ]

        try mockSession.setSuccessResponse(json: profileJSON(state: "Hospital", until: Int(clock.now.timeIntervalSince1970) + 60))
        await appState.checkStakeoutTarget(4242)
        XCTAssertTrue(notifier.sent.isEmpty)

        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Okay"))
        await appState.checkStakeoutTarget(4242)

        XCTAssertEqual(notifier.sent.count, 1, "Hospital -> Okay must fire Okay, not Landed")
        let alert = try XCTUnwrap(notifier.sent.first)
        XCTAssertEqual(alert.type, .stakeout)
        XCTAssertEqual(alert.title, "Stakeout: Duke is Okay")
        XCTAssertEqual(alert.body, "Left hospital · Click to attack")
        XCTAssertEqual(alert.url, TornLink.attack(4242))

        // Steady-state poll must not re-alert.
        clock.advance(30)
        await appState.checkStakeoutTarget(4242)
        XCTAssertEqual(notifier.sent.count, 1)
    }

    func testTravelingToOkayCoalescesIntoLandedBanner() async throws {
        appState.stakeouts.targets = [
            StakeoutTarget(id: 4242, name: "Duke", alertOnOkay: true, alertOnLanded: true, alertOnOnline: false)
        ]

        try mockSession.setSuccessResponse(json: profileJSON(state: "Traveling", description: "Traveling to Torn"))
        await appState.checkStakeoutTarget(4242)
        XCTAssertTrue(notifier.sent.isEmpty)

        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Okay"))
        await appState.checkStakeoutTarget(4242)

        XCTAssertEqual(notifier.sent.count, 1, "simultaneous Landed + Okay should coalesce into one banner")
        let alert = try XCTUnwrap(notifier.sent.first)
        XCTAssertEqual(alert.type, .stakeout)
        XCTAssertEqual(alert.title, "Stakeout: Duke landed")
        XCTAssertEqual(alert.url, TornLink.attack(4242))
    }

    func testOfflineToOnlineEmitsOnlineAlertWhenEnabled() async throws {
        appState.stakeouts.targets = [
            StakeoutTarget(id: 4242, name: "Duke", alertOnOkay: false, alertOnLanded: false, alertOnOnline: true)
        ]

        try mockSession.setSuccessResponse(json: profileJSON(state: "Hospital", lastActionStatus: "Offline"))
        await appState.checkStakeoutTarget(4242)
        XCTAssertTrue(notifier.sent.isEmpty)

        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Hospital", lastActionStatus: "Online"))
        await appState.checkStakeoutTarget(4242)

        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent.first?.title, "Stakeout: Duke is Online")
        XCTAssertEqual(notifier.sent.first?.type, .stakeout)
    }

    func testStaleObservationAfterLongDowntimeSeedsSilentlyWithoutAlertStorm() async throws {
        appState.stakeouts.targets = [
            StakeoutTarget(id: 4242, name: "Duke", alertOnOkay: true)
        ]

        try mockSession.setSuccessResponse(json: profileJSON(state: "Hospital"))
        await appState.checkStakeoutTarget(4242)
        XCTAssertTrue(notifier.sent.isEmpty)

        // Advance past the 1-hour staleness floor, simulating a long quit/sleep.
        clock.advance(appState.notificationCoordinator.stalenessWindow + 60)

        try mockSession.setSuccessResponse(json: profileJSON(state: "Okay"))
        await appState.checkStakeoutTarget(4242)

        XCTAssertTrue(notifier.sent.isEmpty, "stale post-restart observation must re-seed silently")
    }

    func testStakeoutAlertPreferencesAndMasterToggleGateNotifications() async throws {
        appState.stakeouts.targets = [
            StakeoutTarget(id: 4242, name: "Duke", alertOnOkay: true)
        ]
        appState.alertPreferences.stakeoutEnabled = false

        try mockSession.setSuccessResponse(json: profileJSON(state: "Hospital"))
        await appState.checkStakeoutTarget(4242)

        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Okay"))
        await appState.checkStakeoutTarget(4242)

        XCTAssertTrue(notifier.sent.isEmpty, "disabling alertPreferences.stakeoutEnabled must suppress banners")
    }

    // MARK: - Polling Lifecycle, Pause, Key Halt & Error Preservation

    func testEmptyListAndPauseStopStakeoutTimer() {
        appState.startStakeoutPolling()
        XCTAssertFalse(appState.stakeoutTimer.isRunning, "empty stakeout list must not start timer")

        appState.stakeouts.targets = [StakeoutTarget(id: 4242, name: "Duke")]
        appState.syncStakeoutPolling()
        XCTAssertTrue(appState.stakeoutTimer.isRunning)

        appState.stakeouts.setPaused(true)
        XCTAssertFalse(appState.stakeoutTimer.isRunning, "pausing stakeouts must stop the timer")

        appState.stakeouts.setPaused(false)
        XCTAssertTrue(appState.stakeoutTimer.isRunning, "resuming stakeouts must restart the timer")
    }

    func testPermanentKeyErrorStopsStakeoutTimerAndBlocksRequests() async throws {
        appState.stakeouts.targets = [StakeoutTarget(id: 4242, name: "Duke")]
        try mockSession.setSuccessResponse(json: profileJSON(state: "Okay"))

        appState.syncStakeoutPolling()
        XCTAssertTrue(appState.stakeoutTimer.isRunning)

        appState.handlePermanentKeyError(.permanentKey(code: 2, message: "Incorrect key"))
        XCTAssertFalse(appState.stakeoutTimer.isRunning)

        appState.startStakeoutPolling()
        appState.refreshStakeouts()
        await settle()

        XCTAssertFalse(appState.stakeoutTimer.isRunning)
        XCTAssertTrue(stakeoutRequests.isEmpty)
    }

    func testHTTPFailurePreservesLastKnownTargetStatus() async throws {
        appState.stakeouts.targets = [
            StakeoutTarget(id: 4242, name: "Duke", statusState: "Hospital", statusUntil: 1_700_000_999)
        ]
        mockSession.setHTTPError(statusCode: 503)

        await appState.checkStakeoutTarget(4242)

        let target = try XCTUnwrap(appState.stakeouts.targets.first)
        XCTAssertNotNil(target.error)
        XCTAssertEqual(target.name, "Duke")
        XCTAssertEqual(target.statusState, "Hospital")
        XCTAssertEqual(target.statusUntil, 1_700_000_999)
    }
}
