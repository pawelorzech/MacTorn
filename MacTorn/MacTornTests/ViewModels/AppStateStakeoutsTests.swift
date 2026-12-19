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
        appState.alertPreferences.masterEnabled = true
        appState.alertPreferences.stakeoutEnabled = false

        try mockSession.setSuccessResponse(json: profileJSON(state: "Hospital"))
        await appState.checkStakeoutTarget(4242)

        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Okay"))
        await appState.checkStakeoutTarget(4242)

        XCTAssertTrue(notifier.sent.isEmpty, "disabling alertPreferences.stakeoutEnabled must suppress banners")

        // Re-arm with stakeoutEnabled on, but masterEnabled off.
        appState.alertPreferences.stakeoutEnabled = true
        appState.alertPreferences.masterEnabled = false

        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Hospital"))
        await appState.checkStakeoutTarget(4242)

        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Okay"))
        await appState.checkStakeoutTarget(4242)

        XCTAssertTrue(notifier.sent.isEmpty, "disabling alertPreferences.masterEnabled must suppress banners")

        // Enabling both allows the next Hospital -> Okay transition to fire.
        appState.alertPreferences.masterEnabled = true

        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Hospital"))
        await appState.checkStakeoutTarget(4242)

        clock.advance(30)
        try mockSession.setSuccessResponse(json: profileJSON(state: "Okay"))
        await appState.checkStakeoutTarget(4242)

        XCTAssertEqual(notifier.sent.count, 1)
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

    func testNameOnlyProfilePayloadPreservesHospitalStatusAndFiresNoAlert() async throws {
        appState.stakeouts.targets = [
            StakeoutTarget(
                id: 4242,
                name: "Duke",
                statusState: "Hospital",
                statusUntil: 1_700_000_999,
                lastActionStatus: "Online",
                alertOnOkay: true
            )
        ]
        try mockSession.setSuccessResponse(json: ["profile": ["id": 4242, "name": "Duke"]])

        await appState.checkStakeoutTarget(4242)

        let target = try XCTUnwrap(appState.stakeouts.targets.first)
        XCTAssertNotNil(target.error, "name-only payload without status state must be treated as malformed")
        XCTAssertEqual(target.name, "Duke")
        XCTAssertEqual(target.statusState, "Hospital")
        XCTAssertEqual(target.statusUntil, 1_700_000_999)
        XCTAssertEqual(target.lastActionStatus, "Online")
        XCTAssertTrue(notifier.sent.isEmpty)
    }

    func testStateOnlyProfilePayloadPreservesPriorOnlineStatus() async throws {
        appState.stakeouts.targets = [
            StakeoutTarget(
                id: 4242,
                name: "Duke",
                statusState: "Hospital",
                statusUntil: 1_700_000_999,
                lastActionStatus: "Online",
                alertOnOkay: true
            )
        ]
        try mockSession.setSuccessResponse(json: [
            "profile": [
                "status": [
                    "state": "Okay",
                    "description": "Okay",
                    "until": 0
                ]
            ]
        ])

        await appState.checkStakeoutTarget(4242)

        let target = try XCTUnwrap(appState.stakeouts.targets.first)
        XCTAssertNil(target.error)
        XCTAssertEqual(target.name, "Duke")
        XCTAssertEqual(target.statusState, "Okay")
        XCTAssertNil(target.statusUntil)
        XCTAssertEqual(target.lastActionStatus, "Online")
    }

    // MARK: - Paused Add, Unpause Immediate Refresh & Undo-Restore

    func testAddingTargetWhilePausedSendsZeroRequestsPersistsAndRefreshesOnUnpause() async throws {
        try mockSession.setSuccessResponse(json: profileJSON(id: 4242, name: "Duke", state: "Hospital"))
        appState.stakeouts.setPaused(true)

        let result = appState.addStakeout(playerID: 4242, name: "Duke")
        XCTAssertEqual(result, .added(4242))
        await settle()

        XCTAssertTrue(stakeoutRequests.isEmpty, "adding a target while paused must not send a profile request")
        XCTAssertFalse(appState.stakeoutTimer.isRunning)

        let reloaded = StakeoutService(defaults: testDefaults)
        reloaded.load()
        XCTAssertEqual(reloaded.targets.map(\.id), [4242], "target added while paused must still be persisted")

        // Unpausing immediately checks the target without waiting a full polling interval.
        appState.stakeouts.setPaused(false)
        await settle()

        XCTAssertTrue(appState.stakeoutTimer.isRunning)
        XCTAssertEqual(stakeoutRequests.count, 1)
        XCTAssertEqual(appState.stakeouts.targets.first?.statusState, "Hospital")
    }

    func testRestoreStakeoutImmediatelyRechecksWhenUnpausedAndSkipsWhenPaused() async throws {
        let staleTarget = StakeoutTarget(id: 4242, name: "Duke", statusState: "Hospital")
        try mockSession.setSuccessResponse(json: profileJSON(id: 4242, name: "Duke", state: "Okay"))

        XCTAssertTrue(appState.restoreStakeout(staleTarget, at: 0))
        await settle()

        XCTAssertEqual(stakeoutRequests.count, 1, "undo-restore must immediately re-check the restored target")
        XCTAssertEqual(appState.stakeouts.targets.first?.statusState, "Okay")

        appState.stakeouts.remove(playerID: 4242)
        appState.stakeouts.setPaused(true)
        let beforePausedRestore = stakeoutRequests.count

        XCTAssertTrue(appState.restoreStakeout(staleTarget, at: 0))
        await settle()

        XCTAssertEqual(stakeoutRequests.count, beforePausedRestore, "undo-restore while paused must not send requests")
    }

    // MARK: - In-Flight Cancellation & Race Ordering

    private func makeGatedAppState(
        session: GatedStakeoutSession,
        defaults: UserDefaults
    ) -> AppState {
        let state = AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            time: clock,
            notifier: notifier
        )
        state.apiKey = "stakeout-gated-\(UUID().uuidString)"
        state.stakeouts.targets = []
        state.stakeouts.config = StakeoutConfig()
        return state
    }

    private func assertInFlightBatchCancelled(
        stopAction: @MainActor (AppState, [Int]) -> Void,
        expectTargetsPreserved: Bool = true
    ) async throws {
        let ids = [101, 102, 103, 104, 105]
        let okayData = try JSONSerialization.data(withJSONObject: profileJSON(state: "Okay"))
        let gatedSession = GatedStakeoutSession(defaultData: okayData, defaultGated: true)
        let defaults = UserDefaults.createMockDefaults()
        let state = makeGatedAppState(session: gatedSession, defaults: defaults)
        defer {
            gatedSession.releaseAll()
            state.stopPolling()
            state.stopStakeoutPolling()
        }

        state.stakeouts.targets = ids.map { id in
            StakeoutTarget(id: id, name: "Player \(id)", statusState: "Hospital", alertOnOkay: true)
        }
        // Seed each target's Okay latch as inactive so any post-stop apply would fire a notification.
        state.notificationCoordinator.batched {
            for id in ids {
                _ = state.notificationCoordinator.shouldFireOnEdge(
                    AlertKey.stakeoutOkay(id),
                    active: false,
                    seedOnFirstSight: true
                )
            }
        }

        state.refreshStakeouts()
        let reachedLimit = await gatedSession.waitForPendingGates(count: 3)
        XCTAssertTrue(reachedLimit, "expected BoundedTaskQueue to fill its 3 in-flight worker slots")

        stopAction(state, ids)
        defaults.removeObject(forKey: "stakeoutTargets")
        defaults.removeObject(forKey: "stakeoutConfig")

        gatedSession.releaseAll()
        await settle()

        XCTAssertEqual(
            gatedSession.stakeoutRequestCount,
            3,
            "queued targets beyond the 3 already in flight must not be requested after stopping"
        )
        XCTAssertTrue(notifier.sent.isEmpty, "cancelled in-flight responses must not fire notifications")
        XCTAssertNil(defaults.data(forKey: "stakeoutTargets"), "cancelled batch must not save targets")
        XCTAssertNil(defaults.data(forKey: "stakeoutConfig"), "cancelled batch must not save config")
        if expectTargetsPreserved {
            XCTAssertTrue(
                state.stakeouts.targets.allSatisfy { $0.statusState == "Hospital" },
                "cancelled in-flight responses must not mutate target status"
            )
        } else {
            XCTAssertTrue(state.stakeouts.targets.isEmpty)
        }
    }

    func testPauseCancelsInFlightStakeoutBatchWithoutFurtherRequestsMutationAlertsOrSave() async throws {
        try await assertInFlightBatchCancelled { state, _ in
            state.stakeouts.setPaused(true)
        }
    }

    func testRemoveAllCancelsInFlightStakeoutBatchWithoutFurtherRequestsMutationAlertsOrSave() async throws {
        try await assertInFlightBatchCancelled(stopAction: { state, ids in
            for id in ids {
                state.stakeouts.remove(playerID: id)
            }
        }, expectTargetsPreserved: false)
    }

    func testPermanentKeyHaltCancelsInFlightStakeoutBatchWithoutFurtherRequestsMutationAlertsOrSave() async throws {
        try await assertInFlightBatchCancelled { state, _ in
            state.handlePermanentKeyError(.permanentKey(code: 2, message: "Incorrect key"))
        }
    }

    func testAccountSwitchCancelsInFlightStakeoutBatchWithoutFurtherRequestsMutationAlertsOrSave() async throws {
        try await assertInFlightBatchCancelled { state, _ in
            state.apiKey = "switched-account-\(UUID().uuidString)"
        }
    }

    func testOlderAddFetchResolvingAfterNewerRefreshDoesNotRegressStatusOrRearmAlert() async throws {
        let hospitalData = try JSONSerialization.data(
            withJSONObject: profileJSON(id: 4242, name: "Duke", state: "Hospital")
        )
        let okayData = try JSONSerialization.data(
            withJSONObject: profileJSON(id: 4242, name: "Duke", state: "Okay")
        )
        let gatedSession = GatedStakeoutSession(
            defaultData: okayData,
            defaultGated: false,
            queuedSteps: [
                .init(gated: true, data: hospitalData),
                .init(gated: false, data: okayData),
            ]
        )
        let defaults = UserDefaults.createMockDefaults()
        let state = makeGatedAppState(session: gatedSession, defaults: defaults)
        defer {
            gatedSession.releaseAll()
            state.stopPolling()
            state.stopStakeoutPolling()
        }

        XCTAssertEqual(state.addStakeout(playerID: 4242, name: "Duke"), .added(4242))
        let addInFlight = await gatedSession.waitForPendingGates(count: 1)
        XCTAssertTrue(addInFlight, "add-triggered fetch should be suspended at the gate")

        // A newer batch refresh resolves first with Okay.
        state.refreshStakeouts()
        let refreshSent = await gatedSession.waitForStakeoutRequests(count: 2)
        XCTAssertTrue(refreshSent)
        await settle()

        XCTAssertEqual(state.stakeouts.targets.first?.statusState, "Okay")
        XCTAssertTrue(notifier.sent.isEmpty)

        defaults.removeObject(forKey: "stakeoutTargets")
        defaults.removeObject(forKey: "stakeoutConfig")

        // Now release the older add-triggered Hospital response.
        gatedSession.releaseAll()
        await settle()

        XCTAssertEqual(
            state.stakeouts.targets.first?.statusState,
            "Okay",
            "stale add-triggered response must not regress status back to Hospital"
        )
        XCTAssertTrue(notifier.sent.isEmpty)
        XCTAssertNil(defaults.data(forKey: "stakeoutTargets"), "stale add-fetch must not save")

        // A subsequent Okay check must still not alert (proving the edge latch was not re-armed).
        clock.advance(30)
        await state.checkStakeoutTarget(4242)
        XCTAssertTrue(notifier.sent.isEmpty, "stale Hospital response must not have re-armed the Okay edge latch")
    }
}

/// Deterministic gated `NetworkSession` for verifying in-flight cancellation and response ordering.
private final class GatedStakeoutSession: NetworkSession, @unchecked Sendable {
    struct Step: Sendable {
        let gated: Bool
        let data: Data
    }

    private let lock = NSLock()
    private var requestedURLs: [URL] = []
    private var pending: [(CheckedContinuation<(Data, URLResponse), Error>, Data, URLResponse)] = []
    private var queuedSteps: [Step]
    private let defaultGated: Bool
    private let defaultData: Data

    init(
        defaultData: Data,
        defaultGated: Bool = true,
        queuedSteps: [Step] = []
    ) {
        self.defaultData = defaultData
        self.defaultGated = defaultGated
        self.queuedSteps = queuedSteps
    }

    var stakeoutRequestCount: Int {
        lock.withLock {
            requestedURLs.filter { $0.path.contains("/v2/user/") && $0.path.hasSuffix("/profile") }.count
        }
    }

    var pendingGateCount: Int {
        lock.withLock { pending.count }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let step: Step = lock.withLock {
            if let url = request.url {
                requestedURLs.append(url)
            }
            if !queuedSteps.isEmpty {
                return queuedSteps.removeFirst()
            }
            return Step(gated: defaultGated, data: defaultData)
        }
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://api.torn.com")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: nil
        )!
        guard step.gated else {
            return (step.data, response)
        }
        return try await withCheckedThrowingContinuation { continuation in
            lock.withLock {
                pending.append((continuation, step.data, response))
            }
        }
    }

    func releaseAll() {
        let ready = lock.withLock { () -> [(CheckedContinuation<(Data, URLResponse), Error>, Data, URLResponse)] in
            let copy = pending
            pending.removeAll()
            return copy
        }
        for (continuation, data, response) in ready {
            continuation.resume(returning: (data, response))
        }
    }

    func waitForPendingGates(count: Int, timeoutNanoseconds: UInt64 = 2_000_000_000) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while pendingGateCount < count {
            if DispatchTime.now().uptimeNanoseconds >= deadline {
                return false
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return true
    }

    func waitForStakeoutRequests(count: Int, timeoutNanoseconds: UInt64 = 2_000_000_000) async -> Bool {
        let deadline = DispatchTime.now().uptimeNanoseconds + timeoutNanoseconds
        while stakeoutRequestCount < count {
            if DispatchTime.now().uptimeNanoseconds >= deadline {
                return false
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return true
    }
}
