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
        XCTAssertEqual(appState.stakeouts.targets.first?.status.state, "Okay")
        XCTAssertEqual(appState.stakeouts.targets.first?.status.lastActionStatus, "Online")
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
        XCTAssertEqual(appState.stakeouts.targets.first?.status.state, "Okay")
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
            StakeoutTarget(id: 4242, name: "Duke", status: TornPlayerStatus(state: "Hospital", until: 1_700_000_999))
        ]
        mockSession.setHTTPError(statusCode: 503)

        await appState.checkStakeoutTarget(4242)

        let target = try XCTUnwrap(appState.stakeouts.targets.first)
        XCTAssertNotNil(target.error)
        XCTAssertEqual(target.name, "Duke")
        XCTAssertEqual(target.status.state, "Hospital")
        XCTAssertEqual(target.status.until, 1_700_000_999)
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
        let targetCount = 15
        batchedApp.apiKey = "stakeout-batch-\(UUID().uuidString)"
        batchedApp.stakeouts.targets = (1...targetCount).map { idx in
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
        XCTAssertEqual(notifier.sent.count, targetCount * 2,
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

    func testHundredTwentyIdleStakeoutTicksPerformZeroWritesWhileUpdatingLastChecked() async throws {
        let recording = UserDefaults.createRecordingDefaults()
        let batchedApp = AppState(
            session: mockSession,
            connectivity: ControllableConnectivity(),
            defaults: recording,
            time: clock,
            notifier: notifier
        )
        batchedApp.apiKey = "stakeout-idle-120-\(UUID().uuidString)"
        batchedApp.stakeouts.targets = [
            StakeoutTarget(id: 4242, name: "Duke"),
            StakeoutTarget(id: 4243, name: "Leslie")
        ]
        batchedApp.stakeouts.config = StakeoutConfig()

        try mockSession.setSuccessResponse(json: profileJSON(state: "Okay", lastActionStatus: "Online"))
        recording.resetWriteCounts()

        // Initial check writes stakeoutTargets once and never writes unchanged stakeoutConfig.
        await batchedApp.fetchStakeoutUpdates()
        XCTAssertEqual(recording.writeCount(forKey: "stakeoutTargets"), 1)
        XCTAssertEqual(recording.writeCount(forKey: "stakeoutConfig"), 0)
        XCTAssertEqual(batchedApp.stakeouts.targets.first?.lastChecked, clock.now)

        // 120 simulated idle ticks (1 hour at 30s cadence): 0 writes while lastChecked stays live.
        recording.resetWriteCounts()
        for _ in 0..<120 {
            clock.advance(30)
            await batchedApp.fetchStakeoutUpdates()
        }

        XCTAssertEqual(recording.writeCount(forKey: "stakeoutTargets"), 0,
                       "120 unchanged stakeout polls must perform zero stakeoutTargets writes")
        XCTAssertEqual(recording.writeCount(forKey: "stakeoutConfig"), 0,
                       "background stakeout polls must perform zero stakeoutConfig writes")
        XCTAssertEqual(batchedApp.stakeouts.targets.first?.lastChecked, clock.now,
                       "lastChecked must keep updating in memory for UI freshness")

        // A live status transition persists targets once without touching config.
        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Hospital", until: Int(clock.now.timeIntervalSince1970) + 300))
        await batchedApp.fetchStakeoutUpdates()
        XCTAssertEqual(recording.writeCount(forKey: "stakeoutTargets"), 1)
        XCTAssertEqual(recording.writeCount(forKey: "stakeoutConfig"), 0)

        // User config edits persist stakeoutConfig without touching stakeoutTargets.
        recording.resetWriteCounts()
        batchedApp.stakeouts.setPaused(true)
        XCTAssertEqual(recording.writeCount(forKey: "stakeoutConfig"), 1)
        XCTAssertEqual(recording.writeCount(forKey: "stakeoutTargets"), 0)

        // Repeating the same config value skips redundant writes.
        batchedApp.stakeouts.setPaused(true)
        XCTAssertEqual(recording.writeCount(forKey: "stakeoutConfig"), 1)

        batchedApp.stopPolling()
        batchedApp.stopStakeoutPolling()
    }

    // MARK: - Torn Target List Import & YATA Two-Way Sync

    func testImportTornTargets_buildsPreviewAppliesAndPollsNewlyAddedIDs() async throws {
        appState.stakeouts.targets = [
            StakeoutTarget(id: 4, name: "Duke", alertOnOkay: false, alertOnLanded: true, alertOnOnline: false)
        ]

        try mockSession.setSuccessResponse(json: [
            "list": [
                ["id": 4, "name": "Duke"],
                ["id": 21, "name": "Tiny"],
                ["id": 15, "name": "Leslie"]
            ]
        ])

        await appState.importTornTargets()

        let preview = try XCTUnwrap(appState.stakeouts.pendingImportPreview)
        XCTAssertEqual(preview.source, .torn)
        XCTAssertEqual(preview.added.map(\.id), [21, 15])
        XCTAssertTrue(preview.updated.isEmpty)
        XCTAssertEqual(preview.skippedCount, 0)
        XCTAssertEqual(preview.resultingTotalCount, 3)

        // Applying must add new targets, preserve Duke's alert flags, and poll newly added IDs.
        try mockSession.setSuccessResponse(json: profileJSON(id: 21, name: "Tiny", state: "Okay", lastActionStatus: "Online"))
        let applied = try XCTUnwrap(appState.applyPendingStakeoutImport())
        XCTAssertEqual(applied.addedIDs, [21, 15])
        XCTAssertNil(appState.stakeouts.pendingImportPreview)
        XCTAssertEqual(appState.stakeouts.targets.count, 3)
        XCTAssertEqual(appState.stakeouts.targets.first(where: { $0.id == 4 })?.alertOnLanded, true)
        XCTAssertEqual(appState.stakeouts.targets.first(where: { $0.id == 21 })?.source, .torn)

        await settle()
        XCTAssertEqual(stakeoutRequests.count, 2, "applying import must poll each newly added target")
    }

    func testImportTornTargets_skipsCleanlyThroughGateWhenKeyLacksListCapability() async {
        appState.requester.testKeyInfo = TornKeyInfo(
            access: .init(level: 3, type: "Custom", faction: false),
            user: .init(id: 777, factionId: nil),
            selections: .init(user: ["basic", "profile"], faction: [], market: [], property: [], torn: [],
                              racing: [], forum: [], key: ["info"], company: [])
        )

        await appState.importTornTargets()

        XCTAssertTrue(mockSession.seenURLs.isEmpty, "gate must skip user.targets without sending a network request")
        XCTAssertNil(appState.stakeouts.pendingImportPreview)
        XCTAssertNotNil(appState.stakeouts.syncErrorMessage)
    }

    func testYATAImportAndExport_requireConsentAndSyncTargetsAndNotes() async throws {
        appState.stakeouts.targets = [
            StakeoutTarget(
                id: 4,
                name: "Duke",
                alertOnOkay: false,
                alertOnLanded: true,
                alertOnOnline: true,
                note: "Original note"
            )
        ]

        // Without explicit consent, YATA import/export must not send any network request.
        XCTAssertFalse(appState.stakeouts.yataSyncConsentGranted)
        await appState.importYATATargets()
        XCTAssertTrue(mockSession.seenURLs.isEmpty)
        XCTAssertNotNil(appState.stakeouts.syncErrorMessage)

        await appState.exportYATATargets()
        XCTAssertTrue(mockSession.seenURLs.isEmpty)

        // Grant consent, then import from YATA.
        appState.stakeouts.grantYATASyncConsent()
        XCTAssertTrue(appState.stakeouts.yataSyncConsentGranted)

        try mockSession.setSuccessResponse(json: [
            "targets": [
                "4": ["name": "Duke", "note": "Updated from YATA"],
                "41820": ["name": "Mercenary", "note": "Easy chain hit"]
            ]
        ])

        await appState.importYATATargets()

        let preview = try XCTUnwrap(appState.stakeouts.pendingImportPreview)
        XCTAssertEqual(preview.source, .yata)
        XCTAssertEqual(preview.added.map(\.id), [41820])
        XCTAssertEqual(preview.updated.map(\.id), [4])
        XCTAssertEqual(mockSession.seenURLs.last?.host, "yata.yt")
        XCTAssertEqual(mockSession.seenURLs.last?.path, "/api/v1/targets/export/")

        let applied = try XCTUnwrap(appState.applyPendingStakeoutImport())
        XCTAssertEqual(applied.addedIDs, [41820])
        XCTAssertEqual(applied.updatedCount, 1)
        let duke = try XCTUnwrap(appState.stakeouts.targets.first { $0.id == 4 })
        XCTAssertEqual(duke.note, "Updated from YATA")
        XCTAssertEqual(duke.alertOnOkay, false)
        XCTAssertEqual(duke.alertOnLanded, true)
        XCTAssertEqual(duke.alertOnOnline, true)

        // Export targets back to YATA.
        try mockSession.setSuccessResponse(json: ["message": "Targets updated"])
        await appState.exportYATATargets()

        let exportRequest = try XCTUnwrap(mockSession.seenRequests.last)
        XCTAssertEqual(exportRequest.httpMethod, "POST")
        XCTAssertEqual(exportRequest.url?.absoluteString, "https://yata.yt/api/v1/targets/import/")
        let body = try XCTUnwrap(exportRequest.httpBody)
        let bodyJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(bodyJSON["key"] as? String, appState.apiKey)
        let exportedTargets = try XCTUnwrap(bodyJSON["targets"] as? [String: [String: Any]])
        XCTAssertEqual(exportedTargets["4"]?["note"] as? String, "Updated from YATA")
        XCTAssertEqual(exportedTargets["41820"]?["note"] as? String, "Easy chain hit")
        XCTAssertEqual(appState.stakeouts.syncStatusMessage, "Exported 2 targets to YATA.")
    }
}

// MARK: - Before-and-After 1-Hour Background Persistence Benchmark

private final class BenchmarkRoutingSession: NetworkSession, @unchecked Sendable {
    private let stakeoutData: Data
    private let forumThreadData: Data
    private let forumCategoryData: Data
    private let marketData: Data

    init(
        stakeoutJSON: [String: Any],
        forumThreadJSON: [String: Any],
        forumCategoryJSON: [String: Any],
        marketJSON: [String: Any]
    ) throws {
        self.stakeoutData = try JSONSerialization.data(withJSONObject: stakeoutJSON)
        self.forumThreadData = try JSONSerialization.data(withJSONObject: forumThreadJSON)
        self.forumCategoryData = try JSONSerialization.data(withJSONObject: forumCategoryJSON)
        self.marketData = try JSONSerialization.data(withJSONObject: marketJSON)
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://api.torn.com")!
        let payload: Data
        if url.path.hasSuffix("/profile") {
            payload = stakeoutData
        } else if url.path.hasSuffix("/threads") {
            payload = forumCategoryData
        } else if url.path.hasSuffix("/thread") {
            payload = forumThreadData
        } else {
            payload = marketData
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )!
        return (payload, response)
    }
}

@MainActor
final class BackgroundPollPersistenceBenchmarkTests: XCTestCase {
    /// Compares the legacy 332-writes/hour unconditional persistence baseline against
    /// dirty-tracked steady-state polling across one simulated hour at default cadences:
    /// - Stakeouts: 120 ticks/hour (30s)
    /// - Forum Watch (threads + category): 20 ticks/hour (180s)
    /// - Watchlist price alerts: 12 ticks/hour (300s)
    func testSimulatedHourDefaultPollingDropsFrom332WritesToZeroSteadyState() async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clock = MutableTimeSource(start)
        let session = try BenchmarkRoutingSession(
            stakeoutJSON: [
                "profile": [
                    "id": 4242,
                    "name": "Duke",
                    "status": ["state": "Okay", "description": "Okay", "until": 0],
                    "last_action": ["status": "Online"]
                ]
            ],
            forumThreadJSON: ["thread": ["title": "War Strategy", "posts": 42]],
            forumCategoryJSON: ["threads": [["id": 101, "title": "Thread 101"], ["id": 102, "title": "Thread 102"]]],
            marketJSON: ["itemmarket": ["cache_timestamp": Int(start.timeIntervalSince1970), "cache_delay": 3_600, "listings": [["price": 1_500, "amount": 2]]]]
        )

        let steadyDefaults = UserDefaults.createRecordingDefaults()
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: steadyDefaults,
            time: clock,
            notifier: RecordingNotifier()
        )
        defer {
            app.stopPolling()
            app.stopStakeoutPolling()
            app.stopForumPolling()
        }
        app.apiKey = "bench-\(UUID().uuidString)"
        app.stakeouts.targets = [StakeoutTarget(id: 4242, name: "Duke")]
        app.stakeouts.config = StakeoutConfig()
        app.forumWatch.threads = [WatchedThread(id: 555, title: "War Strategy", lastKnownPostCount: 42)]
        app.forumWatch.config = ForumWatchConfig(factionForumAutoMonitor: true, factionForumCategoryId: 4)
        app.watchlist.items = [
            WatchlistItem(
                id: 206,
                name: "Xanax",
                lowestPrice: 1_500,
                lowestPriceQuantity: 2,
                secondLowestPrice: 1_550,
                lastUpdated: start,
                error: nil,
                priceThreshold: 1_000,
                lastAlertedPrice: nil,
                lastFetchedAt: start,
                dataTimestamp: start,
                cacheDelay: 3_600,
                refreshNotBefore: start.addingTimeInterval(3_600)
            )
        ]

        // Seed initial check for stakeouts and forum watch.
        await app.fetchStakeoutUpdates()
        await app.fetchForumUpdates()

        // 1. Legacy baseline: 120*2 stakeout + 20*4 forum + 12*1 watchlist = 332 fresh-encoder writes.
        let legacyDefaults = UserDefaults.createRecordingDefaults()
        let perfClock = ContinuousClock()
        let legacyDuration = perfClock.measure {
            for _ in 0..<120 {
                legacyDefaults.setEncoded(app.stakeouts.targets, forKey: "stakeoutTargets")
                legacyDefaults.setEncoded(app.stakeouts.config, forKey: "stakeoutConfig")
            }
            for _ in 0..<20 {
                // applyCategory defer + fetchForumUpdates end-of-tick
                legacyDefaults.setEncoded(app.forumWatch.threads, forKey: "forumWatchedThreads")
                legacyDefaults.setEncoded(app.forumWatch.config, forKey: "forumWatchConfig")
                legacyDefaults.setEncoded(app.forumWatch.threads, forKey: "forumWatchedThreads")
                legacyDefaults.setEncoded(app.forumWatch.config, forKey: "forumWatchConfig")
            }
            for _ in 0..<12 {
                legacyDefaults.setEncoded(app.watchlist.items, forKey: "watchlist")
            }
        }
        XCTAssertEqual(legacyDefaults.totalWriteCount, 332,
                       "baseline must reproduce the 332 writes/hour steady-state audit count")

        // 2. Dirty-tracked steady state across one simulated hour.
        steadyDefaults.resetWriteCounts()
        let steadyStart = perfClock.now
        for tick in 0..<120 {
            if tick > 0 { clock.advance(30) }
            await app.fetchStakeoutUpdates()
            if tick % 6 == 0 {
                await app.fetchForumUpdates()
            }
            if tick % 10 == 0 {
                await app.fetchPrices(for: app.watchlist.items.filter { $0.priceThreshold != nil })
            }
        }
        let steadyDuration = steadyStart.duration(to: perfClock.now)

        let persistedKeys = [
            "stakeoutTargets",
            "stakeoutConfig",
            "forumWatchedThreads",
            "forumWatchConfig",
            "watchlist"
        ]
        let steadyWrites = persistedKeys.reduce(0) { $0 + steadyDefaults.writeCount(forKey: $1) }
        XCTAssertEqual(steadyDefaults.writeCount(forKey: "stakeoutTargets"), 0)
        XCTAssertEqual(steadyDefaults.writeCount(forKey: "stakeoutConfig"), 0)
        XCTAssertEqual(steadyDefaults.writeCount(forKey: "forumWatchedThreads"), 0)
        XCTAssertEqual(steadyDefaults.writeCount(forKey: "forumWatchConfig"), 0)
        XCTAssertEqual(steadyDefaults.writeCount(forKey: "watchlist"), 0)
        XCTAssertEqual(steadyWrites, 0,
                       "steady-state 1-hour polling dropped from \(legacyDefaults.totalWriteCount) writes (\(legacyDuration)) to \(steadyWrites) writes (\(steadyDuration))")
    }
}
