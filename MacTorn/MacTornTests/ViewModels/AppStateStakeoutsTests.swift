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
        XCTAssertEqual(alert.identifier, "stakeout.4242.landed")
    }

    func testTravelingToHospitalToOkayResetsLandingLatchAndEmitsReleaseAlert() async throws {
        appState.stakeouts.targets = [
            StakeoutTarget(id: 4242, name: "Duke", alertOnOkay: true, alertOnLanded: true, alertOnOnline: false)
        ]

        try mockSession.setSuccessResponse(json: profileJSON(state: "Traveling", description: "Traveling to Torn"))
        await appState.checkStakeoutTarget(4242)
        XCTAssertTrue(notifier.sent.isEmpty)

        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Hospital", until: Int(clock.now.timeIntervalSince1970) + 60))
        await appState.checkStakeoutTarget(4242)
        XCTAssertTrue(notifier.sent.isEmpty, "entering Hospital after Traveling must reset the landing latch without alerting")

        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Okay"))
        await appState.checkStakeoutTarget(4242)

        XCTAssertEqual(notifier.sent.count, 1, "Hospital -> Okay after Traveling must emit Okay/release, not Landed")
        let releaseAlert = try XCTUnwrap(notifier.sent.first)
        XCTAssertEqual(releaseAlert.type, .stakeout)
        XCTAssertEqual(releaseAlert.title, "Stakeout: Duke is Okay")
        XCTAssertEqual(releaseAlert.body, "Left hospital · Click to attack")
        XCTAssertEqual(releaseAlert.url, TornLink.attack(4242))
        XCTAssertEqual(releaseAlert.identifier, "stakeout.4242.okay")

        // A later direct Traveling -> Okay still fires Landed.
        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Traveling", description: "Traveling to Torn"))
        await appState.checkStakeoutTarget(4242)
        XCTAssertEqual(notifier.sent.count, 1)

        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Okay"))
        await appState.checkStakeoutTarget(4242)

        XCTAssertEqual(notifier.sent.count, 2)
        let landedAlert = try XCTUnwrap(notifier.sent.last)
        XCTAssertEqual(landedAlert.title, "Stakeout: Duke landed")
        XCTAssertEqual(landedAlert.identifier, "stakeout.4242.landed")
    }

    func testTravelingToJailToOkayResetsLandingLatchAndEmitsReleaseAlert() async throws {
        appState.stakeouts.targets = [
            StakeoutTarget(id: 4242, name: "Duke", alertOnOkay: true, alertOnLanded: true, alertOnOnline: false)
        ]

        try mockSession.setSuccessResponse(json: profileJSON(state: "Abroad", description: "In Switzerland"))
        await appState.checkStakeoutTarget(4242)
        XCTAssertTrue(notifier.sent.isEmpty)

        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Jail", until: Int(clock.now.timeIntervalSince1970) + 60))
        await appState.checkStakeoutTarget(4242)
        XCTAssertTrue(notifier.sent.isEmpty, "entering Jail after Abroad must reset the landing latch without alerting")

        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Okay"))
        await appState.checkStakeoutTarget(4242)

        XCTAssertEqual(notifier.sent.count, 1, "Jail -> Okay after Abroad must emit Okay/release, not Landed")
        let alert = try XCTUnwrap(notifier.sent.first)
        XCTAssertEqual(alert.type, .stakeout)
        XCTAssertEqual(alert.title, "Stakeout: Duke is Okay")
        XCTAssertEqual(alert.body, "Left jail · Click to attack")
        XCTAssertEqual(alert.url, TornLink.attack(4242))
        XCTAssertEqual(alert.identifier, "stakeout.4242.okay")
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

    func testResumeStakeoutsUnpausesRestartsTimerAndTriggersRefresh() async throws {
        appState.stakeouts.targets = [StakeoutTarget(id: 4242, name: "Duke")]
        appState.stakeouts.setPaused(true)
        XCTAssertTrue(appState.stakeouts.config.isPaused)
        XCTAssertFalse(appState.stakeoutTimer.isRunning)

        try mockSession.setSuccessResponse(json: profileJSON(state: "Okay", lastActionStatus: "Online"))
        appState.resumeStakeouts()
        await settle()

        XCTAssertFalse(appState.stakeouts.config.isPaused)
        XCTAssertTrue(appState.stakeoutTimer.isRunning)
        XCTAssertEqual(stakeoutRequests.count, 1)
        XCTAssertEqual(appState.stakeouts.targets.first?.statusState, "Okay")
        XCTAssertNotNil(appState.stakeouts.targets.first?.lastChecked)
    }

    func testEnableStakeoutAlertsTurnsOnMasterAndStakeoutPreferences() {
        appState.alertPreferences.masterEnabled = false
        appState.alertPreferences.stakeoutEnabled = false

        appState.enableStakeoutAlerts()

        XCTAssertTrue(appState.alertPreferences.masterEnabled)
        XCTAssertTrue(appState.alertPreferences.stakeoutEnabled)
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

    func testStartStakeoutPollingRespectsHalfIntervalFreshnessGuard() {
        appState.stakeouts.targets = [StakeoutTarget(id: 4242, name: "Duke")]
        appState.stakeouts.config.pollingIntervalSeconds = 120

        var refreshCount = 0
        appState.polling.onRefreshStakeouts = { refreshCount += 1 }

        appState.startStakeoutPolling()
        XCTAssertEqual(refreshCount, 1)
        XCTAssertTrue(appState.stakeoutTimer.isRunning)

        // Fresh fetch (< 60s ago): must skip immediate refresh.
        appState.lastStakeoutFetchAt = clock.now
        clock.advance(59)
        appState.startStakeoutPolling()
        XCTAssertEqual(refreshCount, 1, "fresh stakeout poll within half-interval must not re-trigger")

        // Stale fetch (>= 60s ago): must refresh and reinstall timer.
        clock.advance(1)
        appState.startStakeoutPolling()
        XCTAssertEqual(refreshCount, 2, "stale stakeout poll past half-interval must refresh")
    }

    func testPollingSessionCoordinatorStopsForeignStockCallbackOncePerStopAndReset() {
        var foreignStockStopCount = 0
        appState.polling.onStopForeignStockPolling = { _ in
            foreignStockStopCount += 1
        }

        appState.polling.stopPolling()
        XCTAssertEqual(foreignStockStopCount, 1)

        appState.polling.resetForAccountChange()
        XCTAssertEqual(foreignStockStopCount, 2)
    }

    // MARK: - Poll Batching & Idle Write-Count Regressions

    func testFifteenTargetStakeoutPollWritesZeroWhenIdleAndOnceOnSimultaneousTransitions() async throws {
        let recording = UserDefaults.createRecordingDefaults()
        let batchedApp = AppState(
            session: mockSession,
            connectivity: ControllableConnectivity(),
            defaults: recording,
            time: clock,
            notifier: notifier
        )
        batchedApp.apiKey = "stakeout-batch-\(UUID().uuidString)"
        batchedApp.stakeouts.targets = (1...StakeoutConfig.maxTargets).map { idx in
            StakeoutTarget(
                id: 1000 + idx,
                name: "Target\(idx)",
                alertOnOkay: true,
                alertOnLanded: true,
                alertOnOnline: true
            )
        }
        batchedApp.stakeouts.config = StakeoutConfig()

        // Initial seed poll: all 15 targets start in Hospital / Offline -> at most 1 batched latches write.
        try mockSession.setSuccessResponse(json: profileJSON(state: "Hospital", lastActionStatus: "Offline"))
        recording.resetWriteCounts()
        await batchedApp.fetchStakeoutUpdates()

        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 1,
                       "seeding 15 targets in one poll must flush latches at most once")
        XCTAssertTrue(notifier.sent.isEmpty, "initial seed must stay silent")

        // Idle steady-state poll: no target state changes -> 0 latches writes.
        clock.advance(30)
        recording.resetWriteCounts()
        await batchedApp.fetchStakeoutUpdates()

        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 0,
                       "idle 15-target stakeout poll must perform zero latches writes")
        XCTAssertTrue(notifier.sent.isEmpty)

        // Simultaneous transitions across all 15 targets (Hospital -> Okay, Offline -> Online) -> 1 latches write.
        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Okay", lastActionStatus: "Online"))
        recording.resetWriteCounts()
        await batchedApp.fetchStakeoutUpdates()

        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 1,
                       "simultaneous transitions across 15 targets must flush latches at most once")
        XCTAssertEqual(notifier.sent.count, StakeoutConfig.maxTargets * 2,
                       "each of the 15 targets should emit both Okay and Online alerts")

        // Steady-state poll after transitions -> 0 latches writes.
        clock.advance(30)
        recording.resetWriteCounts()
        await batchedApp.fetchStakeoutUpdates()

        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 0,
                       "post-transition idle poll must perform zero latches writes")

        batchedApp.stopPolling()
        batchedApp.stopStakeoutPolling()
    }
}
